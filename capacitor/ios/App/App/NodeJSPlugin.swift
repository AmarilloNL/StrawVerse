import Capacitor
import Foundation

/// The `CapacitorNodeJS` plugin www/loader.js talks to: starts the bundled backend
/// (public/nodejs/main.bundle.js) and sends `boot-error` when Node can't start or exits.
@objc(CapacitorNodeJSPlugin)
public class CapacitorNodeJSPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "CapacitorNodeJSPlugin"
    public let jsName = "CapacitorNodeJS"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "whenReady", returnType: CAPPluginReturnPromise)
    ]

    override public func load() {
        guard let script = Bundle.main.path(forResource: "main.bundle", ofType: "js", inDirectory: "public/nodejs") else {
            emit("boot-error", ["message": "main.bundle.js is missing from the app"])
            return
        }
        let dataDir: URL
        do {
            dataDir = try FileManager.default
                .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("StrawVerse", isDirectory: true)
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } catch {
            emit("boot-error", ["message": "Can't create the data folder: \(error.localizedDescription)"])
            return
        }
        NodeRunner.shared.start(scriptPath: script, env: ["STRAWVERSE_DATA_DIR": dataDir.path]) { [weak self] code in
            self?.emit("boot-error", ["message": "Node exited with code \(code)"])
        }
    }

    @objc func whenReady(_ call: CAPPluginCall) {
        if NodeRunner.shared.isRunning {
            call.resolve()
        } else {
            call.reject("Node is not running")
        }
    }

    /// Sends an event shaped like capacitor-nodejs's (`{args: [payload]}`), kept until a listener takes it.
    func emit(_ event: String, _ payload: [String: Any]) {
        notifyListeners(event, data: ["args": [payload]], retainUntilConsumed: true)
    }
}

/// Capacitor 6 only auto-registers plugins from npm packages; the app's own plugin is registered here.
class MainViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(CapacitorNodeJSPlugin())
    }
}
