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
}

/// What the player opens: resolved by the plugin from the backend before the player is shown.
struct PlaybackItem {
    let url: URL
    /// Where playback starts, in seconds.
    let resumeSec: Double
    let skipTimes: [SkipRange]
    /// Where the subtitles come from; nil when they are inside the media (downloads).
    let subtitlesNote: String?

    /// A downloaded episode from `/api/watch` (Downloaded: true), resumed from `/api/history/progress`.
    /// Nil when the backend found no local file.
    static func downloaded(watch: [String: Any], progress: [String: Any]?, episodeNumber: Double) -> PlaybackItem? {
        guard let sources = watch["sources"] as? [[String: Any]],
              let path = sources.compactMap({ $0["url"] as? String }).first(where: { $0.hasPrefix("/video?") }),
              let url = URL(string: path, relativeTo: BackendClient.base)?.absoluteURL else { return nil }
        let skips = (watch["skipTimes"] as? [[String: Any]] ?? []).compactMap { entry -> SkipRange? in
            let interval = entry["interval"] as? [String: Any]
            guard let start = number(interval?["start_time"]), let end = number(interval?["end_time"]) else { return nil }
            return SkipRange(type: entry["skip_type"] as? String ?? "", start: start, end: end)
        }
        return PlaybackItem(url: url, resumeSec: resumePoint(progress, episodeNumber: episodeNumber), skipTimes: skips,
                            subtitlesNote: nil)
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

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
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
/// on pause and once on close. Main thread only.
final class PlayerController: NSObject, AVPlayerViewControllerDelegate {
    let player: AVPlayer
    private let item: PlaybackItem
    private let history: HistoryInfo
    private let speed: Float
    private var viewController: PlayerViewController?
    private weak var presenter: UIViewController?
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    var started = false // internal for AppTests
    private var pipActive = false
    private var lastSave = Date()
    private var playingSince: Date?
    private var unsavedPlaySecs = 0.0
    private var lastSavedTime: Double?
    #if DEBUG
    private lazy var positionLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    #endif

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
        // AppUITests/PlayerUITests.swift reads the position and the start point from these
        let startLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        startLabel.text = String(format: "%.1f", item.resumeSec)
        for (label, identifier) in [(positionLabel, "player-time"), (startLabel, "player-start")] {
            label.accessibilityIdentifier = identifier
            label.textColor = .clear
            controller.contentOverlayView?.addSubview(label)
        }
        #endif
        viewController = controller

        if let current = player.currentItem {
            observations.append(current.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                DispatchQueue.main.async { self?.statusChanged(observed.status) }
            })
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async { self?.playbackChanged(observed.timeControlStatus) }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600),
                                                      queue: .main) { [weak self] time in self?.tick(time.seconds) }
        presenter.present(controller, animated: true)
        NSLog("[player] opened")
    }

    /// Saves the position once, stops playback and dismisses the player. Safe to call again.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        save("close")
        observations.removeAll()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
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
        case .failed:
            NSLog("[player] the item failed")
            fail("This episode can't be played.")
        default:
            break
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
        if !isClosed, started, Date().timeIntervalSince(lastSave) >= 15 { save("tick") }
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

    /// Shows the reason on top of the player, then closes it.
    private func fail(_ message: String) {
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
