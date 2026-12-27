import AVKit
import UIKit

/// The app's own backend (www/nodejs/main.js) on the Simulator's or the device's loopback.
enum BackendClient {
    static let base = URL(string: "http://127.0.0.1:9545")!

    struct HTTPError: LocalizedError {
        let status: Int
        var errorDescription: String? { "The backend answered HTTP \(status)" }
    }

    static func post(path: String, json: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: path, relativeTo: base)!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    static func get(path: String, query: [String: String]) async throws -> [String: Any] {
        var components = URLComponents(url: URL(string: path, relativeTo: base)!, resolvingAgainstBaseURL: true)!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return try await send(URLRequest(url: components.url!, timeoutInterval: 15))
    }

    private static func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw HTTPError(status: status) }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}

/// An intro or outro, from the backend's `skipTimes` (AniSkip's shape).
struct SkipRange: Equatable {
    let type: String
    let start: Double
    let end: Double

    /// AniSkip's op and mixed-op; everything else (ed, recap) is skipped as an outro, as on Android
    var isIntro: Bool { type.lowercased().contains("op") || type.lowercased().contains("intro") }
}

/// What the player opens: resolved by the plugin from the backend before the player is shown.
struct PlaybackItem {
    let url: URL
    /// Where playback starts, in seconds.
    let resumeSec: Double
    let skipTimes: [SkipRange]
    /// Where a stream's subtitles come from; nil for downloads, whose own subtitle files are `sidecars`.
    let subtitlesNote: String?
    /// A downloaded episode's subtitle files, one per language; the player draws the picked one itself.
    var sidecars: [SidecarSubtitle] = []

    /// A downloaded episode from `/api/watch` (Downloaded: true), resumed from `/api/history/progress`.
    /// Nil when the backend found no local file.
    static func downloaded(watch: [String: Any], progress: [String: Any]?, episodeNumber: Double) -> PlaybackItem? {
        guard let sources = watch["sources"] as? [[String: Any]],
              let path = sources.compactMap({ $0["url"] as? String }).first(where: { $0.hasPrefix("/video?") }),
              let url = URL(string: path, relativeTo: BackendClient.base)?.absoluteURL else { return nil }
        return PlaybackItem(url: url, resumeSec: resumePoint(progress, episodeNumber: episodeNumber),
                            skipTimes: skipRanges(watch), subtitlesNote: nil)
    }

    /// A streamed episode: `url` is a server's stream on the backend's proxy (`proxyURL`).
    static func stream(url: URL, watch: [String: Any], progress: [String: Any]?, episodeNumber: Double) -> PlaybackItem {
        PlaybackItem(url: url, resumeSec: resumePoint(progress, episodeNumber: episodeNumber), skipTimes: skipRanges(watch),
                     subtitlesNote: "side-loaded by the m3u8 proxy")
    }

    static func skipRanges(_ watch: [String: Any]) -> [SkipRange] {
        (watch["skipTimes"] as? [[String: Any]] ?? []).compactMap { entry -> SkipRange? in
            let interval = entry["interval"] as? [String: Any]
            guard let start = number(interval?["start_time"]), let end = number(interval?["end_time"]) else { return nil }
            return SkipRange(type: entry["skip_type"] as? String ?? "", start: start, end: end)
        }
    }

    /// A server's stream through the backend's proxy, which adds the referer and, for HLS, the subtitles as
    /// renditions (PlayerActivity.toProxyUrl). The backend's own URLs are used as they are.
    static func proxyURL(stream: String, isM3U8: Bool, headers: [String: Any], subtitles: [[String: Any]],
                         languages: [String]) -> URL? {
        if stream.hasPrefix("/") { return URL(string: stream, relativeTo: BackendClient.base)?.absoluteURL }
        guard let url = URL(string: stream), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        if ["127.0.0.1", "localhost"].contains(url.host ?? ""), url.port == BackendClient.base.port { return url }
        let referer = ["Referer", "referer", "Origin", "origin"].lazy
            .compactMap { headers[$0] as? String }.first { !$0.isEmpty } ?? "https://megaplay.buzz/"
        let hls = isM3U8 || stream.contains(".m3u8")
        var query = "url=\(queryValue(stream))&referer=\(queryValue(referer))"
        let subs = subtitles.compactMap { sub -> [String: String]? in
            guard let url = sub["url"] as? String else { return nil }
            return ["url": url, "lang": sub["lang"] as? String ?? "", "label": sub["label"] as? String ?? "",
                    "kind": sub["kind"] as? String ?? ""]
        }
        if hls, !subs.isEmpty, let subsJSON = try? JSONSerialization.data(withJSONObject: subs),
           let languagesJSON = try? JSONSerialization.data(withJSONObject: languages) {
            query += "&subs=\(queryValue(String(decoding: subsJSON, as: UTF8.self)))"
                + "&subLangs=\(queryValue(String(decoding: languagesJSON, as: UTF8.self)))"
        }
        return URL(string: "\(BackendClient.base.absoluteString)/api/stream/\(hls ? "m3u8" : "segment")?\(query)")
    }

    /// Express reads "+" in a query as a space, so only unreserved characters stay as they are.
    static func queryValue(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }

    /// The same item from another server, from `resumeSec`.
    func replacing(url: URL, resumeSec: Double) -> PlaybackItem {
        PlaybackItem(url: url, resumeSec: resumeSec, skipTimes: skipTimes, subtitlesNote: subtitlesNote, sidecars: sidecars)
    }

    /// 5 s before this episode's saved second, as PlayerActivity does; 0 when it was finished,
    /// is within 15 s of the end, or has no record.
    static func resumePoint(_ progress: [String: Any]?, episodeNumber: Double) -> Double {
        let records = (progress?["episodesStatus"] as? [[String: Any]] ?? [])
            .filter { abs((number($0["number"]) ?? -1) - episodeNumber) < 0.01 }
        // The newest record of this episode; lastProgress is only the newest episode overall
        let fallback = (progress?["lastProgress"] as? [String: Any])
            .flatMap { abs((number($0["number"]) ?? -1) - episodeNumber) < 0.01 ? $0 : nil }
        guard let record = records.max(by: { ($0["lastWatched"] as? String ?? "") < ($1["lastWatched"] as? String ?? "") })
            ?? fallback else { return 0 }
        let current = number(record["currentTime"]) ?? 0
        let duration = number(record["duration"]) ?? 0
        if record["isCompleted"] as? Bool == true || (duration > 0 && current >= duration - 15) || current >= 10800 {
            return 0
        }
        return max(0, current - 5)
    }

    static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}

/// One Play's options, as PlayerActivity takes them; Next Episode copies it with the next episode.
struct EpisodeRequest {
    let type: String
    let animeId: String
    var episodeId: String
    var number: Double
    let downloaded: Bool
    let subdub: String
    let provider: String
    let title: String
    let image: String
    let malid: String
    /// Settings' preferred subtitle languages, in order ("English")
    let languages: [String]

    var history: HistoryInfo {
        HistoryInfo(mediaId: animeId, type: type, title: title, number: number, image: image, provider: provider, malid: malid)
    }

    /// The `/api/watch` body (PlayerActivity.fetchSourcesNatively).
    var watchBody: [String: Any] {
        if downloaded { return ["type": type, "ep": animeId, "epNum": number, "Downloaded": true, "subdub": subdub] }
        var body: [String: Any] = ["type": type, "ep": episodeId, "Downloaded": false, "subdub": subdub]
        if let provider = providerOption { body["provider"] = provider }
        return body
    }

    /// The provider, unless the GUI sent a media type in its place
    var providerOption: String? {
        provider.isEmpty || ["anime", "movies"].contains(provider.lowercased()) ? nil : provider
    }

    /// The episode after this one in the GUI's episode list (sorted by number), matched by id or number;
    /// nil when there is none.
    func next(in episodes: [[String: Any]]) -> EpisodeRequest? {
        let sorted = episodes.sorted { (PlaybackItem.number($0["number"]) ?? 0) < (PlaybackItem.number($1["number"]) ?? 0) }
        guard let index = sorted.firstIndex(where: {
            (!episodeId.isEmpty && Self.text($0["id"]) == episodeId)
                || abs((PlaybackItem.number($0["number"]) ?? -1) - number) < 0.01
        }), index + 1 < sorted.count, let id = Self.text(sorted[index + 1]["id"]) else { return nil }
        var next = self
        next.episodeId = id
        next.number = PlaybackItem.number(sorted[index + 1]["number"]) ?? number + 1
        return next
    }

    private static func text(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        return (value as? NSNumber)?.stringValue
    }
}

/// What a history save carries besides the position (PlayerActivity.reportProgress).
struct HistoryInfo {
    let mediaId: String
    let type: String
    let title: String
    let number: Double
    let image: String
    let provider: String
    let malid: String
}

/// AVPlayerViewController reports nothing when its close button or a swipe dismisses it.
final class PlayerViewController: AVPlayerViewController {
    var onDismiss: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onDismiss?() }
    }
}

/// Plays one item full screen with Picture in Picture, and saves watch history every 15 s,
/// on pause and once on close. Skip Intro, Skip Outro and Next Episode are buttons over the video
/// (AVPlayerViewController's contextualActions are tvOS only). Main thread only.
final class PlayerController: NSObject, AVPlayerViewControllerDelegate {
    let player: AVPlayer
    private(set) var item: PlaybackItem
    private var history: HistoryInfo
    private let speed: Float
    private var viewController: PlayerViewController?
    private weak var presenter: UIViewController?
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    private var itemObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    var started = false // internal for AppTests
    private var pipActive = false
    private var presented = false
    private var pendingFailure: String?
    private var failing = false
    private var lastSave = Date()
    private var playingSince: Date?
    private var unsavedPlaySecs = 0.0
    private var lastSavedTime: Double?
    private var shownActions: [String] = []
    private let actionsView: UIStackView = {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()
    #if DEBUG
    private lazy var positionLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private lazy var startLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private lazy var subtitlesLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    #endif

    var autoSkipIntro = false
    var autoPlayNext = false
    /// Plays the next episode; nil hides Next Episode.
    var onNext: (() -> Void)?
    /// Tries the next server when the item fails; nil shows the failure and closes.
    var onItemFailed: (() -> Void)?

    private(set) var isClosed = false
    /// Called once, after the player has closed.
    var onClose: (() -> Void)?
    /// Sends a history body to the backend; tests replace it.
    var saveHistory: ([String: Any]) -> Void = { body in
        Task {
            do {
                _ = try await BackendClient.post(path: "/api/history/update", json: body)
            } catch {
                NSLog("[player] history save failed")
            }
        }
    }
    /// The position and length in seconds; tests replace it.
    lazy var position: () -> (current: Double, duration: Double) = { [weak self] in
        guard let player = self?.player else { return (0, 0) }
        return (player.currentTime().seconds, player.currentItem?.duration.seconds ?? 0)
    }

    init(item: PlaybackItem, history: HistoryInfo, speed: Float) {
        self.item = item
        self.history = history
        self.speed = speed > 0 ? speed : 1
        player = AVPlayer(url: item.url)
        super.init()
    }

    func present(from presenter: UIViewController) {
        guard !isClosed, viewController == nil else { return }
        self.presenter = presenter
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            NSLog("[player] audio session not set: %ld", (error as NSError).code)
        }
        let controller = PlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.allowsPictureInPicturePlayback = true
        controller.modalPresentationStyle = .fullScreen
        controller.view.accessibilityIdentifier = "native-player"
        controller.onDismiss = { [weak self] in
            guard let self, !self.pipActive else { return }
            self.close()
        }
        #if DEBUG
        // AppUITests/PlayerUITests.swift reads the position, the start point and the subtitle tracks from these
        startLabel.text = String(format: "%.1f", item.resumeSec)
        for (label, identifier) in [(positionLabel, "player-time"), (startLabel, "player-start"),
                                    (subtitlesLabel, "player-subs")] {
            label.accessibilityIdentifier = identifier
            label.textColor = .clear
            controller.contentOverlayView?.addSubview(label)
        }
        #endif
        // Above the playback controls and clear of the scrubber; it stays when the controls hide
        controller.view.addSubview(actionsView)
        NSLayoutConstraint.activate([
            actionsView.trailingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            actionsView.bottomAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.bottomAnchor, constant: -90),
        ])
        viewController = controller

        observeItem()
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async { self?.playbackChanged(observed.timeControlStatus) }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600),
                                                      queue: .main) { [weak self] time in self?.tick(time.seconds) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                                             queue: .main) { [weak self] note in
            guard let self, (note.object as? AVPlayerItem) === self.player.currentItem, self.autoPlayNext else { return }
            self.onNext?()
        }
        // An alert presented while the player is still animating in would be dropped
        presenter.present(controller, animated: true) { [weak self] in
            guard let self else { return }
            self.presented = true
            if let message = self.pendingFailure {
                self.pendingFailure = nil
                self.fail(message)
            }
        }
        NSLog("[player] opened")
    }

    /// Plays another item in the same player: another server of this episode (`history` nil), or the next
    /// episode, whose history starts once this one's position is saved.
    func load(_ newItem: PlaybackItem, history newHistory: HistoryInfo? = nil) {
        guard !isClosed else { return }
        if let newHistory {
            save("next")
            history = newHistory
            lastSavedTime = nil
        }
        started = false // before the old item stops, so its pause saves nothing
        item = newItem
        player.replaceCurrentItem(with: AVPlayerItem(url: newItem.url))
        observeItem()
        showActions([])
        #if DEBUG
        startLabel.text = String(format: "%.1f", newItem.resumeSec)
        subtitlesLabel.text = ""
        #endif
        NSLog("[player] loaded another %@", newHistory == nil ? "server" : "episode")
    }

    /// Where a retry on another server starts: the position reached, or the resume point if it never played.
    var retryPoint: Double {
        let current = position().current
        return current.isFinite ? max(current, item.resumeSec) : item.resumeSec
    }

    private func observeItem() {
        itemObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            DispatchQueue.main.async { self?.statusChanged(observed.status) }
        }
    }

    /// Saves the position once, stops playback and dismisses the player. Safe to call again.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        save("close")
        observations.removeAll()
        itemObservation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player.pause()
        if pipActive { viewController?.player = nil }
        if let controller = viewController, controller.presentingViewController != nil, !controller.isBeingDismissed {
            controller.dismiss(animated: true)
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        NSLog("[player] closed")
        onClose?()
        onClose = nil
    }

    private func statusChanged(_ status: AVPlayerItem.Status) {
        guard !isClosed else { return }
        switch status {
        case .readyToPlay where !started:
            started = true
            NSLog("[player] ready, starting at %.0f s", item.resumeSec)
            let start = CMTime(seconds: item.resumeSec, preferredTimescale: 600)
            player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                DispatchQueue.main.async { self?.play() }
            }
            if item.subtitlesNote != nil { selectSubtitles() }
        case .failed:
            NSLog("[player] the item failed")
            if let onItemFailed { onItemFailed() } else { fail("This episode can't be played.") }
        default:
            break
        }
    }

    /// Side-loaded subtitles: the rendition the proxy made the default (the preferred language) is shown.
    private func selectSubtitles() {
        guard let current = player.currentItem else { return }
        Task { @MainActor [weak self] in
            guard let group = try? await current.asset.loadMediaSelectionGroup(for: .legible),
                  let self, current === self.player.currentItem else { return }
            if let option = group.defaultOption { current.select(option, in: group) }
            #if DEBUG
            self.subtitlesLabel.text = group.options.map(\.displayName).joined(separator: "|")
            #endif
            NSLog("[player] subtitle tracks: %ld", group.options.count)
        }
    }

    private func play() {
        guard !isClosed else { return }
        if #available(iOS 16.0, *) { player.defaultRate = speed }
        player.playImmediately(atRate: speed)
    }

    func playbackChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !isClosed, started else { return }
        if status == .playing {
            if playingSince == nil { playingSince = Date() }
        } else if status == .paused {
            save("pause")
        }
    }

    private func tick(_ seconds: Double) {
        #if DEBUG
        positionLabel.text = String(format: "%.1f", seconds)
        #endif
        guard !isClosed, started else { return }
        updateActions(seconds)
        // The time observer also fires as playback pauses; that save is the pause's (playbackChanged)
        if player.rate != 0, Date().timeIntervalSince(lastSave) >= 15 { save("tick") }
    }

    /// Skip Intro / Skip Outro inside a skip range (PlayerActivity.checkSkipIntervals), Next Episode in the
    /// last 2 minutes. With autoSkipIntro an intro is skipped at once.
    private func updateActions(_ seconds: Double) {
        guard seconds.isFinite else { return }
        var actions: [(String, () -> Void)] = []
        if let range = item.skipTimes.first(where: { seconds >= $0.start - 0.2 && seconds < $0.end - 0.5 }) {
            if range.isIntro && autoSkipIntro {
                seek(to: range.end)
                return
            }
            actions.append((range.isIntro ? "Skip Intro" : "Skip Outro", { [weak self] in self?.seek(to: range.end) }))
        }
        let duration = position().duration
        if onNext != nil, duration.isFinite, duration > 0, seconds >= duration - 120 {
            actions.append(("Next Episode", { [weak self] in self?.onNext?() }))
        }
        showActions(actions)
    }

    private func showActions(_ actions: [(String, () -> Void)]) {
        let titles = actions.map { $0.0 }
        guard titles != shownActions else { return }
        shownActions = titles
        actionsView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for action in actions {
            var look = UIButton.Configuration.filled()
            look.title = action.0
            look.cornerStyle = .capsule
            look.baseBackgroundColor = UIColor.black.withAlphaComponent(0.65)
            look.baseForegroundColor = .white
            actionsView.addArrangedSubview(UIButton(configuration: look, primaryAction: UIAction { _ in action.1() }))
        }
    }

    private func seek(to seconds: Double) {
        NSLog("[player] skipped to %.0f s", seconds)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func save(_ reason: String) {
        let now = Date()
        if let since = playingSince {
            let elapsed = now.timeIntervalSince(since)
            if elapsed > 0 && elapsed < 3600 { unsavedPlaySecs += elapsed }
            playingSince = !isClosed && player.timeControlStatus == .playing ? now : nil
        }
        lastSave = now
        let (current, duration) = position()
        guard current.isFinite, duration.isFinite, duration > 0, !history.mediaId.isEmpty else { return }
        // AVKit pauses just before its Close button or the PiP close closes the player: that pause already saved
        if unsavedPlaySecs == 0, let last = lastSavedTime, abs(current - last) < 0.5 {
            #if DEBUG
            NSLog("[player] save skipped: %@", reason)
            #endif
            return
        }
        var body: [String: Any] = [
            "mediaId": history.mediaId,
            "type": history.type,
            "title": history.title,
            "number": history.number,
            "currentTime": current,
            "duration": duration,
            "timeSpent": unsavedPlaySecs,
            "image": history.image,
            "provider": history.provider,
        ]
        if !history.malid.isEmpty { body["malid"] = history.malid }
        unsavedPlaySecs = 0
        lastSavedTime = current
        #if DEBUG
        NSLog("[player] saved: %@", reason) // the CI player step counts these
        #endif
        saveHistory(body)
    }

    /// Shows the reason on top of the player, then closes it. Waits until the player has finished
    /// appearing, as UIKit drops an alert presented during that animation.
    func fail(_ message: String) {
        guard !isClosed, !failing else { return }
        if viewController != nil, !presented {
            pendingFailure = message
            return
        }
        failing = true
        player.pause()
        let host: UIViewController? = viewController?.presentingViewController != nil ? viewController : presenter
        guard let host else {
            close()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in self?.close() })
        host.present(alert, animated: true)
    }

    // MARK: Picture in Picture: the system dismisses the player when it starts and asks for it back when it stops.

    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pipActive = true
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              failedToStartPictureInPictureWithError error: Error) {
        pipActive = false
        if playerViewController.presentingViewController == nil { close() }
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard !isClosed, let presenter, playerViewController.presentingViewController == nil else {
            completionHandler(!isClosed)
            return
        }
        presenter.present(playerViewController, animated: false) { completionHandler(true) }
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        pipActive = false
        // Closed from the PiP window rather than brought back
        if playerViewController.presentingViewController == nil { close() }
    }
}
