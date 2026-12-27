import Capacitor
import XCTest

final class CloudflareBypassPluginTests: XCTestCase {
    private let plugin = CloudflareBypassPlugin()

    // Recorded from the backend: /api/watch with Downloaded: true, then /api/history/progress
    private let watchResponse = #"""
    {"sources":[{"url":"/video?path=%2Fprivate%2Fvar%2Fmobile%2FDocuments%2FAnime%2FShow%2FShow%20EP%201.mp4",
    "quality":"HD","server":"Local","provider":"Local"}],"subtitles":[],
    "skipTimes":[{"skip_type":"op","interval":{"start_time":10.5,"end_time":95}}]}
    """#
    private let progressResponse = #"""
    {"hasProgress":true,"lastProgress":{"number":2,"season":1,"currentTime":300,"duration":1440,"isCompleted":false,"subdub":"sub"},
    "suggestedNumber":2,"episodesStatus":[
    {"id":1,"number":1,"season":1,"isCompleted":false,"currentTime":125.4,"duration":1440,"subdub":"sub","lastWatched":"2026-12-20T10:00:00.000Z"},
    {"id":2,"number":2,"season":1,"isCompleted":false,"currentTime":300,"duration":1440,"subdub":"sub","lastWatched":"2026-12-21T10:00:00.000Z"}],
    "chaptersStatus":[],"lastSubDub":"sub"}
    """#

    func testPlaybackItemFromDownloadedWatchResponse() throws {
        let watch = try object(watchResponse)
        let progress = try object(progressResponse)
        let item = try XCTUnwrap(PlaybackItem.downloaded(watch: watch, progress: progress, episodeNumber: 1))
        XCTAssertEqual(item.url.scheme, "http")
        XCTAssertEqual(item.url.host, "127.0.0.1")
        XCTAssertEqual(item.url.port, 9545)
        XCTAssertEqual(item.url.path, "/video")
        XCTAssertEqual(URLComponents(url: item.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       "/private/var/mobile/Documents/Anime/Show/Show EP 1.mp4")
        // Episode 1's own record, not the newer one of episode 2; 5 s before it, as on Android
        XCTAssertEqual(item.resumeSec, 120.4, accuracy: 0.001)
        XCTAssertEqual(item.skipTimes, [SkipRange(type: "op", start: 10.5, end: 95)])

        XCTAssertEqual(PlaybackItem.downloaded(watch: watch, progress: nil, episodeNumber: 1)?.resumeSec, 0)
        XCTAssertEqual(PlaybackItem.downloaded(watch: watch, progress: progress, episodeNumber: 3)?.resumeSec, 0)
        // Finished, or within 15 s of the end: from the start
        let finished = try object(#"{"episodesStatus":[{"number":1,"isCompleted":true,"currentTime":600,"duration":1440}]}"#)
        XCTAssertEqual(PlaybackItem.downloaded(watch: watch, progress: finished, episodeNumber: 1)?.resumeSec, 0)
        let nearEnd = try object(#"{"episodesStatus":[{"number":1,"isCompleted":false,"currentTime":1430,"duration":1440}]}"#)
        XCTAssertEqual(PlaybackItem.downloaded(watch: watch, progress: nearEnd, episodeNumber: 1)?.resumeSec, 0)
        // No local file: no item, so the player shows a message instead of a black screen
        XCTAssertNil(PlaybackItem.downloaded(watch: try object(#"{"sources":[]}"#), progress: progress, episodeNumber: 1))
    }

    func testNoOpMethodsResolve() {
        XCTAssertEqual(outcome(plugin.updateDownloadNotification, ["caption": "x", "currentSegments": 1, "totalSegments": 2]), "resolved")
        XCTAssertEqual(outcome(plugin.setDownloadNotificationEnabled, ["enabled": true]), "resolved")
        XCTAssertEqual(outcome(plugin.requestBatteryOptimizationExclusion), "resolved")
    }

    func testApkMethodsReject() {
        XCTAssertEqual(outcome(plugin.updateApkDownloadProgress, ["percent": 10]), "rejected: unsupported")
        XCTAssertEqual(outcome(plugin.showApkDownloadedNotification, ["path": "/x.apk"]), "rejected: unsupported")
        XCTAssertEqual(outcome(plugin.installApk, ["path": "/x.apk"]), "rejected: unsupported")
    }

    func testBypassNeedsAWebPageAndNativeRequestsReject() {
        XCTAssertEqual(outcome(plugin.bypass, [:]), "rejected: URL is required")
        XCTAssertEqual(outcome(plugin.bypass, ["url": "file:///etc/hosts"]), "rejected: Only http and https pages can be checked")
        XCTAssertEqual(outcome(plugin.nativeRequest, ["requestId": "1", "url": "https://example.com"]), "rejected: unsupported")
        XCTAssertEqual(outcome(plugin.cancelNativeRequests, ["requestIds": ["1"]]), "rejected: unsupported")
    }

    func testOpenSystemBrowserRefusesOtherSchemes() {
        XCTAssertEqual(outcome(plugin.openSystemBrowser, [:]), "rejected: URL is required")
        XCTAssertEqual(outcome(plugin.openSystemBrowser, ["url": "file:///etc/hosts"]), "rejected: Only http and https links open")
    }

    // A method the GUI calls but the plugin lacks would leave its promise unanswered.
    func testAllTwelveMethodsAreRegistered() {
        let names = ["playVideo", "bypass", "openSystemBrowser", "openFile", "nativeRequest", "cancelNativeRequests",
                     "updateDownloadNotification", "setDownloadNotificationEnabled", "requestBatteryOptimizationExclusion",
                     "updateApkDownloadProgress", "showApkDownloadedNotification", "installApk"]
        XCTAssertEqual(plugin.jsName, "CloudflareBypass")
        XCTAssertEqual(Set(plugin.pluginMethods.compactMap { $0.name }), Set(names))
        for name in names {
            XCTAssertTrue(plugin.responds(to: Selector(name + ":")), "\(name) has no @objc method")
        }
    }

    func testClosingTwiceSavesHistoryOnce() {
        let item = PlaybackItem(url: URL(string: "http://127.0.0.1:9545/video?path=x.mp4")!, resumeSec: 0, skipTimes: [],
                                subtitlesNote: nil)
        let history = HistoryInfo(mediaId: "show", type: "Anime", title: "Show", number: 1, image: "", provider: "local", malid: "")
        let controller = PlayerController(item: item, history: history, speed: 1)
        var saved: [[String: Any]] = []
        controller.saveHistory = { saved.append($0) }
        controller.position = { (current: 12, duration: 30) }
        controller.close()
        controller.close()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?["mediaId"] as? String, "show")
        XCTAssertEqual(saved.first?["number"] as? Double, 1)
        XCTAssertEqual(saved.first?["currentTime"] as? Double, 12)
        XCTAssertEqual(saved.first?["duration"] as? Double, 30)
        XCTAssertNil(saved.first?["malid"])
    }

    // AVKit pauses the player when its Close button or the PiP close is tapped, just before the player closes
    func testPauseThenCloseSavesOnceUnlessThePositionMoved() {
        let item = PlaybackItem(url: URL(string: "http://127.0.0.1:9545/video?path=x.mp4")!, resumeSec: 0, skipTimes: [],
                                subtitlesNote: nil)
        let history = HistoryInfo(mediaId: "show", type: "Anime", title: "Show", number: 1, image: "", provider: "local", malid: "")
        for (closeAt, saves) in [(12.2, 1), (20.0, 2)] {
            let controller = PlayerController(item: item, history: history, speed: 1)
            var saved: [Double] = []
            controller.saveHistory = { saved.append($0["currentTime"] as? Double ?? -1) }
            controller.started = true
            controller.position = { (current: 12, duration: 30) }
            controller.playbackChanged(.paused)
            controller.position = { (current: closeAt, duration: 30) }
            controller.close()
            XCTAssertEqual(saved.count, saves, "closing at \(closeAt) s after a pause at 12 s")
        }
    }

    func testStreamGoesThroughTheProxyWithItsSubtitles() throws {
        let subtitles: [[String: Any]] = [["url": "https://cdn.test/en.vtt", "lang": "English"], ["lang": "no url"]]
        let url = try XCTUnwrap(PlaybackItem.proxyURL(
            stream: "https://cdn.test/a/master.m3u8?token=1+2", isM3U8: false,
            headers: ["Referer": "https://site.test/"], subtitles: subtitles, languages: ["English"]))
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(url.port, 9545)
        XCTAssertEqual(url.path, "/api/stream/m3u8")
        // "+" is encoded: Express would read it as a space
        XCTAssertTrue(url.absoluteString.contains("token%3D1%2B2"))
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        XCTAssertEqual(value("url"), "https://cdn.test/a/master.m3u8?token=1+2")
        XCTAssertEqual(value("referer"), "https://site.test/")
        let subs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((value("subs") ?? "").utf8)) as? [[String: String]])
        XCTAssertEqual(subs.map { $0["url"] }, ["https://cdn.test/en.vtt"])
        XCTAssertEqual(value("subLangs"), #"["English"]"#)

        // Not HLS: the segment proxy, no subtitles; Android's default referer
        let mp4 = try XCTUnwrap(PlaybackItem.proxyURL(stream: "https://cdn.test/v.mp4", isM3U8: false, headers: [:],
                                                      subtitles: subtitles, languages: []))
        XCTAssertEqual(mp4.path, "/api/stream/segment")
        XCTAssertFalse(mp4.absoluteString.contains("subs="))
        XCTAssertTrue(mp4.absoluteString.contains("referer=https%3A%2F%2Fmegaplay.buzz%2F"))
        // The flag counts when the URL does not say m3u8
        XCTAssertEqual(PlaybackItem.proxyURL(stream: "https://cdn.test/play", isM3U8: true, headers: [:], subtitles: [],
                                             languages: [])?.path, "/api/stream/m3u8")
        // The backend's own URLs as they are; other loopback ports (the CI's HLS) through the proxy
        XCTAssertEqual(PlaybackItem.proxyURL(stream: "/video?path=x", isM3U8: false, headers: [:], subtitles: [],
                                             languages: [])?.absoluteString, "http://127.0.0.1:9545/video?path=x")
        XCTAssertEqual(PlaybackItem.proxyURL(stream: "http://127.0.0.1:18546/ci.m3u8", isM3U8: true, headers: [:],
                                             subtitles: [], languages: [])?.path, "/api/stream/m3u8")
        XCTAssertNil(PlaybackItem.proxyURL(stream: "file:///etc/hosts", isM3U8: false, headers: [:], subtitles: [], languages: []))
    }

    // playVideo's options for a streamed episode exactly as InfoView.jsx and nativePlayer.js send them
    // (episodesList as a JSON string), recorded from the CI title's SOFT SUB button
    func testStreamedEpisodeOptionsFromTheGUI() throws {
        let recorded = #"""
        {"type":"Anime","animeId":"ci-local","episodeId":"ci-stream-2","episodeNumber":2,"downloaded":false,
         "subdub":"softsub","provider":"@CITest/citest","animeTitle":"CI Test","malid":"","image":"",
         "episodesList":"[{\"id\":\"ci-local-1\",\"number\":1,\"title\":\"Episode 1\",\"langs\":[\"sub\"]},{\"id\":\"ci-stream-2\",\"number\":2,\"title\":\"Episode 2\",\"langs\":[\"softsub\"]},{\"id\":\"ci-fail-3\",\"number\":3,\"title\":\"Episode 3\",\"langs\":[\"softdub\"]}]",
         "autoSkipIntro":false,"autoPlayNextEpisode":true,"playerSpeed":1.25,"preferredSubtitleLanguages":["Spanish","English"]}
        """#
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(recorded.utf8)) as? [String: Any])
        let options = PlayOptions(json)
        let episode = options.episode
        XCTAssertEqual(episode.animeId, "ci-local")
        XCTAssertEqual(episode.episodeId, "ci-stream-2")
        XCTAssertEqual(episode.number, 2)
        XCTAssertFalse(episode.downloaded)
        XCTAssertEqual(episode.languages, ["Spanish", "English"])
        XCTAssertEqual(episode.watchBody["ep"] as? String, "ci-stream-2")
        XCTAssertEqual(episode.watchBody["provider"] as? String, "@CITest/citest")
        XCTAssertEqual(episode.watchBody["subdub"] as? String, "softsub")
        XCTAssertEqual(episode.watchBody["Downloaded"] as? Bool, false)
        XCTAssertEqual(episode.history.title, "CI Test")
        XCTAssertEqual(episode.history.number, 2)
        XCTAssertEqual(options.speed, 1.25)
        XCTAssertFalse(options.autoSkipIntro)
        XCTAssertTrue(options.autoPlayNext)
        XCTAssertEqual(options.episodes.count, 3)
        XCTAssertEqual(episode.next(in: options.episodes)?.episodeId, "ci-fail-3")
        // Options left out get the GUI's defaults
        let bare = PlayOptions(["episodeId": "e", "episodesList": "not json"])
        XCTAssertEqual(bare.episode.type, "Anime")
        XCTAssertEqual(bare.episode.subdub, "sub")
        XCTAssertEqual(bare.episode.languages, ["English"])
        XCTAssertTrue(bare.episodes.isEmpty)
        XCTAssertEqual(bare.speed, 1)
        XCTAssertTrue(bare.autoPlayNext)
    }

    func testNextEpisodeComesFromTheEpisodeList() throws {
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"""
        [{"id":"ep-3","number":3},{"id":"ep-1","number":1},{"id":2,"number":"2"}]
        """#.utf8)) as? [[String: Any]])
        let episode = EpisodeRequest(type: "Anime", animeId: "show", episodeId: "ep-1", number: 1, downloaded: false,
                                     subdub: "sub", provider: "anime", title: "Show", image: "", malid: "",
                                     languages: ["English"])
        let second = try XCTUnwrap(episode.next(in: list))
        XCTAssertEqual(second.episodeId, "2")
        XCTAssertEqual(second.number, 2)
        XCTAssertEqual(second.history.number, 2)
        XCTAssertEqual(second.next(in: list)?.episodeId, "ep-3")
        XCTAssertNil(second.next(in: list)?.next(in: list))
        XCTAssertNil(episode.next(in: []))
        // A media type in place of the provider is left out, as on Android
        XCTAssertNil(episode.watchBody["provider"])
        XCTAssertEqual(episode.watchBody["ep"] as? String, "ep-1")
        XCTAssertEqual(episode.watchBody["Downloaded"] as? Bool, false)
        let skips: [[String: Any]] = [["skip_type": "mixed-op", "interval": ["start_time": 0, "end_time": 5]],
                                      ["skip_type": "ed", "interval": ["start_time": 1300, "end_time": 1390]]]
        XCTAssertEqual(PlaybackItem.skipRanges(["skipTimes": skips]).map(\.isIntro), [true, false])
    }

    // Next Episode saves this episode's position before the next one starts
    func testNextEpisodeSavesTheCurrentOneFirst() {
        let item = PlaybackItem(url: URL(string: "http://127.0.0.1:9545/api/stream/m3u8?url=a")!, resumeSec: 0, skipTimes: [],
                                subtitlesNote: "side-loaded by the m3u8 proxy")
        let history = HistoryInfo(mediaId: "show", type: "Anime", title: "Show", number: 1, image: "", provider: "p", malid: "")
        let controller = PlayerController(item: item, history: history, speed: 1)
        var saved: [Double] = []
        controller.saveHistory = { saved.append($0["number"] as? Double ?? -1) }
        controller.position = { (current: 600, duration: 1440) }
        let next = HistoryInfo(mediaId: "show", type: "Anime", title: "Show", number: 2, image: "", provider: "p", malid: "")
        controller.load(item.replacing(url: URL(string: "http://127.0.0.1:9545/api/stream/m3u8?url=b")!, resumeSec: 0),
                        history: next)
        XCTAssertEqual(saved, [1])
        XCTAssertFalse(controller.started)
        controller.position = { (current: 30, duration: 1440) }
        controller.close()
        XCTAssertEqual(saved, [1, 2])
    }

    // The cookie string /api/cf-bypass/save takes (main.js): the cookies the page's host gets, HttpOnly ones too
    func testCookieStringFormat() {
        func cookie(_ name: String, _ domain: String, httpOnly: Bool = false) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: name + "-value", .domain: domain, .path: "/"]
            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            return HTTPCookie(properties: properties)!
        }
        let cookies = [cookie("cf_clearance", "example.com", httpOnly: true), cookie("__cf_bm", ".example.com"),
                       cookie("other", "other.com"), cookie("cdn", "cdn.example.com"), cookie("look", ".notexample.com")]
        XCTAssertEqual(VerificationViewController.cookieString(cookies, host: "example.com"),
                       "cf_clearance=cf_clearance-value; __cf_bm=__cf_bm-value")
        // A subdomain gets its parent's .example.com cookies, not example.com's own
        XCTAssertEqual(VerificationViewController.cookieString(cookies, host: "www.example.com"), "__cf_bm=__cf_bm-value")
        XCTAssertEqual(VerificationViewController.cookieString(cookies, host: "example.org"), "")
    }

    // One sheet at a time: a second call for a domain waits on its sheet and gets the same answer;
    // another domain waits its turn
    func testOneVerificationSheetPerDomain() {
        var queue = VerificationQueue<String>()
        XCTAssertTrue(queue.add("a1", for: "a.com"))
        XCTAssertFalse(queue.add("a2", for: "a.com"))
        XCTAssertFalse(queue.add("b1", for: "b.com"))
        let first = queue.finish()
        XCTAssertEqual(first.done, ["a1", "a2"])
        XCTAssertEqual(first.next, "b1")
        let second = queue.finish()
        XCTAssertEqual(second.done, ["b1"])
        XCTAssertNil(second.next)
        XCTAssertTrue(queue.finish().done.isEmpty)
        XCTAssertTrue(queue.add("a3", for: "a.com"))
    }

    private func object(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    /// Runs a plugin method and reports how it answered: "resolved", "rejected: <message>" or "unanswered".
    private func outcome(_ method: (CAPPluginCall) -> Void, _ options: [String: Any] = [:]) -> String {
        var result = "unanswered"
        let call: CAPPluginCall = CAPPluginCall(callbackId: "test", methodName: "test", options: options,
                                                success: { _, _ in result = "resolved" },
                                                error: { error in result = "rejected: \(error?.message ?? "")" })
        method(call)
        return result
    }
}
