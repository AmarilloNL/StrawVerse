import Foundation
import Network
import Security

/// Loopback TCP link to Node (www/nodejs-ios/bridge.js, bundled as `require("bridge")`).
///
/// Wire format, both ways: one JSON object per line, `{"event": String, "payload": Any}`.
/// A client's first line must be `{"event":"hello","payload":{"secret":<secret>}}` or it is closed.
/// Only one client is ever accepted: not a second one, and not a new one after it disconnects.
/// Handlers run on the bridge's serial queue.
final class Bridge {
    static let shared = Bridge()

    /// Longest line read before hello (a hello is about 100 bytes), so a stranger can't fill memory.
    static let maxHelloBytes = 1024
    /// Longest line read from the authenticated client.
    static let maxLineBytes = 64 * 1024 * 1024

    /// Seconds a new connection has to send its hello.
    var helloTimeout: TimeInterval = 5

    private let queue = DispatchQueue(label: "app.strawverse.bridge")
    private var listener: NWListener?
    private var secret = ""
    private var client: NWConnection?
    private var authenticated = false
    private let handlersLock = NSLock()
    private var handlers: [String: (Any?) -> Void] = [:]
    private var prefixHandlers: [String: (String, Any?) -> Void] = [:]

    /// Calls `handler` with the payload of each `event` line from Node. One handler per event.
    func on(_ event: String, _ handler: @escaping (Any?) -> Void) {
        handlersLock.lock()
        handlers[event] = handler
        handlersLock.unlock()
    }

    /// Calls `handler` with the name and payload of each event that starts with `prefix` and has no
    /// `on` handler, like Android's `db-*` intercept. One handler per prefix.
    func on(prefix: String, _ handler: @escaping (String, Any?) -> Void) {
        handlersLock.lock()
        prefixHandlers[prefix] = handler
        handlersLock.unlock()
    }

    /// Listens on 127.0.0.1 at a port the OS picks. Call once; pass both values to Node.
    func start() throws -> (port: UInt16, secret: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw NSError(domain: "Bridge", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "No random bytes for the bridge secret"])
        }
        secret = bytes.map { String(format: "%02x", $0) }.joined()

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }

        let settled = DispatchSemaphore(value: 0)
        var failure: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                settled.signal()
            case .failed(let error):
                print("[bridge] listener failed: \(error)")
                failure = error
                settled.signal()
            default:
                break
            }
        }
        listener.start(queue: queue)
        guard settled.wait(timeout: .now() + 5) == .success, failure == nil, let port = listener.port else {
            listener.cancel()
            throw failure ?? NSError(domain: "Bridge", code: 0,
                                     userInfo: [NSLocalizedDescriptionKey: "The bridge listener did not start"])
        }
        self.listener = listener
        print("[bridge] listening on 127.0.0.1:\(port.rawValue)")
        return (port.rawValue, secret)
    }

    /// The listener now in use (for tests).
    var currentListener: NWListener? { queue.sync { listener } }

    func restartIfNeeded() {}

    /// Sends `{event, payload}` to Node. Dropped if Node isn't connected.
    func send(_ event: String, _ payload: Any?) {
        queue.async { [self] in
            guard let client else { return print("[bridge] dropped \(event): no client") }
            let message: [String: Any] = ["event": event, "payload": payload ?? NSNull()]
            guard JSONSerialization.isValidJSONObject(message),
                  var line = try? JSONSerialization.data(withJSONObject: message) else {
                return print("[bridge] dropped \(event): payload is not JSON")
            }
            line.append(0x0A)
            client.send(content: line, completion: .idempotent)
        }
    }

    private func accept(_ connection: NWConnection) {
        print("[bridge] incoming connection")
        if authenticated { return reject(connection, "a client already connected") }
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            var searchFrom = buffer.endIndex // only new bytes can hold the next newline
            if let data { buffer.append(data) }
            while let newline = buffer[searchFrom...].firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                searchFrom = buffer.startIndex
                guard self.handle(line, from: connection) else { return }
            }
            let limit = connection === self.client ? Self.maxLineBytes : Self.maxHelloBytes
            if buffer.count > limit {
                print("[bridge] rejected a connection: line too long")
                return self.closed(connection) // also forgets the client, so later sends say "no client"
            }
            if let error { print("[bridge] connection error: \(error)") }
            if isComplete || error != nil { return self.closed(connection) }
            self.read(connection, buffer: buffer)
        }
    }

    /// Returns false once `connection` has been closed.
    private func handle(_ line: Data, from connection: NWConnection) -> Bool {
        let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        let event = message?["event"] as? String
        let payload = message?["payload"]

        guard connection === client else {
            let given = (payload as? [String: Any])?["secret"] as? String
            guard event == "hello", let given, Self.constantTimeEqual(given, secret) else {
                reject(connection, "first line is not a valid hello")
                return false
            }
            if authenticated {
                reject(connection, "a client already connected")
                return false
            }
            authenticated = true
            client = connection
            print("[bridge] client connected")
            return true
        }

        guard let event else {
            print("[bridge] dropped a line that is not an event (\(line.count) bytes)")
            return true
        }
        handlersLock.lock()
        let handler = handlers[event]
        let prefixHandler = prefixHandlers.first { event.hasPrefix($0.key) }?.value
        handlersLock.unlock()
        if let handler {
            handler(payload)
        } else if let prefixHandler {
            prefixHandler(event, payload)
        } else {
            print("[bridge] no handler for \(event)")
        }
        return true
    }

    private func reject(_ connection: NWConnection, _ reason: String) {
        print("[bridge] rejected a connection: \(reason)")
        connection.cancel()
    }

    private func closed(_ connection: NWConnection) {
        if connection === client {
            client = nil
            print("[bridge] client disconnected")
        }
        connection.cancel()
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
