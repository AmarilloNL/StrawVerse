import Capacitor
import UIKit

/// The plugin the GUI calls as `CloudflareBypass`, named after the Android one so the GUI needs no iOS branch
/// (gui/src/utils/nativePlayer.js, nativeBridge.js). Every method answers: the Android-only ones resolve as
/// no-ops or reject with "unsupported", which the GUI's callers catch.
@objc(CloudflareBypassPlugin)
public class CloudflareBypassPlugin: CAPPlugin, CAPBridgedPlugin, UIDocumentInteractionControllerDelegate {
    public let identifier = "CloudflareBypassPlugin"
    public let jsName = "CloudflareBypass"
    public let pluginMethods: [CAPPluginMethod] = [
        "playVideo", "bypass", "openSystemBrowser", "openFile", "nativeRequest", "cancelNativeRequests",
        "updateDownloadNotification", "setDownloadNotificationEnabled", "requestBatteryOptimizationExclusion",
        "updateApkDownloadProgress", "showApkDownloadedNotification", "installApk",
    ].map { CAPPluginMethod(name: $0, returnType: CAPPluginReturnPromise) }

    // Main thread only
    private var player: PlayerController?
    private var playRequest = 0
    private var document: UIDocumentInteractionController?

    /// Opens an episode in the native player, with the options PlayerActivity takes. Downloaded episodes only
    /// for now: the backend resolves them to its `/video` route and returns the saved position.
    @objc func playVideo(_ call: CAPPluginCall) {
        let mediaType = call.getString("type") ?? "Anime"
        let animeId = call.getString("animeId") ?? ""
        let number = call.getDouble("episodeNumber") ?? 0
        let subdub = call.getString("subdub") ?? "sub"
        let speed = Float(call.getDouble("playerSpeed") ?? 1)
        let history = HistoryInfo(mediaId: animeId, type: mediaType, title: call.getString("animeTitle") ?? "",
                                  number: number, image: call.getString("image") ?? "",
                                  provider: call.getString("provider") ?? "", malid: call.getString("malid") ?? "")
        guard call.getBool("downloaded") ?? false else {
            DispatchQueue.main.async { self.showMessage("Only downloaded episodes play on iOS for now.") }
            call.reject("unsupported")
            return
        }
        Task { @MainActor in
            playRequest += 1
            let request = playRequest
            player?.close()
            do {
                let watch = try await BackendClient.post(path: "/api/watch", json: [
                    "type": mediaType, "ep": animeId, "epNum": number, "Downloaded": true, "subdub": subdub,
                ])
                let progress = try? await BackendClient.get(path: "/api/history/progress",
                                                            query: ["mediaId": animeId, "type": mediaType])
                // A second Play while this one resolved: that one opens
                guard request == playRequest else { return call.reject("Replaced by a newer Play") }
                guard let item = PlaybackItem.downloaded(watch: watch, progress: progress, episodeNumber: number) else {
                    NSLog("[player] no local file for this episode")
                    showMessage("No video sources found for this episode.")
                    return call.reject("No video sources found")
                }
                guard let presenter = topViewController() else { return call.reject("No view to show the player on") }
                let controller = PlayerController(item: item, history: history, speed: speed)
                controller.onClose = { [weak self, weak controller] in
                    if let self, self.player === controller { self.player = nil }
                }
                player = controller
                // A player that is still closing must be gone before the next one is presented
                if let transition = presenter.transitionCoordinator {
                    transition.animate(alongsideTransition: nil) { _ in controller.present(from: presenter) }
                } else {
                    controller.present(from: presenter)
                }
                call.resolve()
            } catch {
                NSLog("[player] the backend did not answer: %@", String(describing: type(of: error)))
                guard request == playRequest else { return call.reject("Replaced by a newer Play") }
                showMessage("The episode could not be loaded.")
                call.reject(error.localizedDescription)
            }
        }
    }

    /// The Cloudflare check sheet is not on iOS yet; the iOS backend never asks for it.
    @objc func bypass(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    @objc func openSystemBrowser(_ call: CAPPluginCall) {
        guard let text = call.getString("url") else { return call.reject("URL is required") }
        // Links can come from provider text (App.jsx); nothing but web pages leaves the app
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            return call.reject("Only http and https links open")
        }
        DispatchQueue.main.async {
            UIApplication.shared.open(url) { opened in
                opened ? call.resolve() : call.reject("Failed to open system browser")
            }
        }
    }

    /// A file under Documents opens in a preview with Open In; a folder opens in Files.
    @objc func openFile(_ call: CAPPluginCall) {
        guard let path = call.getString("path"), !path.isEmpty else { return call.reject("File path is required") }
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .resolvingSymlinksInPath().standardizedFileURL else { return call.reject("No Documents folder") }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard target.path == documents.path || target.path.hasPrefix(documents.path + "/") else {
            return call.reject("Only files in the app's Documents folder open")
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isFolder) else {
            return call.reject("File does not exist")
        }
        DispatchQueue.main.async { [self] in
            if isFolder.boolValue {
                openInFiles(target) { opened in
                    if opened { return call.resolve() }
                    self.openInFiles(documents) { opened in opened ? call.resolve() : call.reject("Files did not open") }
                }
                return
            }
            let controller = UIDocumentInteractionController(url: target)
            controller.delegate = self
            document = controller
            if controller.presentPreview(animated: true) { return call.resolve() }
            guard let view = bridge?.viewController?.view else { return call.reject("No view to show the file on") }
            let anchor = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            controller.presentOptionsMenu(from: anchor, in: view, animated: true)
                ? call.resolve() : call.reject("No app can open this file")
        }
    }

    /// The iOS backend sends its requests itself (main.js clears global.sendNativeRequest).
    @objc func nativeRequest(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    @objc func cancelNativeRequests(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    // Android's download notification and battery settings have no iOS counterpart.
    @objc func updateDownloadNotification(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc func setDownloadNotificationEnabled(_ call: CAPPluginCall) {
        call.resolve()
    }

    @objc func requestBatteryOptimizationExclusion(_ call: CAPPluginCall) {
        call.resolve()
    }

    // APK updates: the iOS backend answers the update routes with "not available" (main.js).
    @objc func updateApkDownloadProgress(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    @objc func showApkDownloadedNotification(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    @objc func installApk(_ call: CAPPluginCall) {
        call.reject("unsupported")
    }

    public func documentInteractionControllerViewControllerForPreview(_ controller: UIDocumentInteractionController)
        -> UIViewController {
        topViewController() ?? UIViewController()
    }

    public func documentInteractionControllerDidEndPreview(_ controller: UIDocumentInteractionController) {
        document = nil
    }

    private func openInFiles(_ folder: URL, then: @escaping (Bool) -> Void) {
        let path = folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        guard let url = URL(string: "shareddocuments://" + path) else { return then(false) }
        UIApplication.shared.open(url, completionHandler: then)
    }

    /// The view on top, skipping one that is being dismissed.
    private func topViewController() -> UIViewController? {
        var top = bridge?.viewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private func showMessage(_ message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        topViewController()?.present(alert, animated: true)
    }
}
