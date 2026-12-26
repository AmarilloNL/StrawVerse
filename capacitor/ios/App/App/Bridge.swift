import Foundation
import Network
import Security

/// Loopback TCP link to Node (www/nodejs-ios/bridge.js, bundled as `require("bridge")`).
///
/// Wire format, both ways: one JSON object per line, `{"event": String, "payload": Any}`.
/// A client's first line must be `{"event":"hello","payload":{"secret":<secret>}}`, sent within
/// `helloTimeout`, or it is closed. One client at a time: a second one is closed while the first is
/// connected; once it has left, a new one may say hello (bridge.js reconnects after iOS reclaims the
/// sockets of a suspended app). When the client leaves, or the listener fails or is cancelled, it
/// listens again on the same port.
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
    private var port: NWEndpoint.Port?
    private var secret = ""
    private var client: NWConnection?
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

        let settled = DispatchSemaphore(value: 0)
        var failure: Error?
        let listener = try makeListener(port: .any) { error in
            failure = error
            settled.signal()
        }
        guard settled.wait(timeout: .now() + 5) == .success, failure == nil, let port = listener.port else {
            listener.cancel()
            throw failure ?? NSError(domain: "Bridge", code: 0,
                                     userInfo: [NSLocalizedDescriptionKey: "The bridge listener did not start"])
        }
        queue.sync {
            self.listener = listener
            self.port = port
        }
        print("[bridge] listening on 127.0.0.1:\(port.rawValue)")
        return (port.rawValue, secret)
    }

    /// The listener now in use (for tests).
    var currentListener: NWListener? { queue.sync { listener } }

    #if DEBUG
    /// Tests only: this many coming attempts to listen again fail as if the port were taken.
    var failingListens: Int {
        get { queue.sync { failingListenCount } }
        set { queue.sync { failingListenCount = newValue } }
    }
    private var failingListenCount = 0
    #endif

    /// Listens again if the listener has failed, was cancelled or could not be made again.
    /// Called when the app comes to the foreground; does nothing before `start()`.
    func restartIfNeeded() {
        queue.async { [self] in
            guard port != nil else { return }
            switch listener?.state {
            case nil, .failed?, .cancelled?: listenAgain()
            default: break
            }
        }
    }

    /// A loopback listener on `port`. `settled` gets nil once it is ready, or the error if it fails first;
    /// a failure or cancel after that makes the bridge listen again, if it is still the current listener.
    private func makeListener(port: NWEndpoint.Port, settled: @escaping (Error?) -> Void) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        var isSettled = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready where !isSettled:
                isSettled = true
                settled(nil)
            case .failed(let error):
                print("[bridge] listener failed: \(error)")
                if isSettled { self?.stopped(listener) } else { isSettled = true; settled(error) }
            case .cancelled where isSettled:
                self?.stopped(listener)
            default:
                break
            }
        }
        listener.start(queue: queue)
        return listener
    }

    private func stopped(_ stopped: NWListener?) {
        guard let stopped, stopped === listener else { return }
        listenAgain()
    }

    /// On the queue. Replaces the listener with a new one on the same port, retrying a few times.
    private func listenAgain(attempt: Int = 1) {
        guard let port else { return }
        let old = listener
        listener = nil
        old?.cancel() // its .cancelled is ignored: it is no longer `listener`
        let retry = { [weak self] (error: Error) in
            print("[bridge] listening again failed (attempt \(attempt)): \(error)")
            guard attempt < 10 else { return }
            self?.queue.asyncAfter(deadline: .now() + 1) { self?.listenAgain(attempt: attempt + 1) }
        }
        #if DEBUG
        if failingListenCount > 0 {
            failingListenCount -= 1
            return retry(NWError.posix(.EADDRINUSE))
        }
        #endif
        do {
            listener = try makeListener(port: port) { error in
                if let error { return retry(error) }
                print("[bridge] listening again on 127.0.0.1:\(port.rawValue)")
            }
        } catch {
            retry(error)
        }
    }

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
        if client != nil { return reject(connection, "a client already connected") }
        connection.start(queue: queue)
        read(connection, buffer: Data())
        queue.asyncAfter(deadline: .now() + helloTimeout) { [weak self] in
            guard let self, connection !== self.client else { return }
            if case .cancelled = connection.state { return }
            self.reject(connection, "no hello in time")
        }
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
            if client != nil {
                reject(connection, "a client already connected")
                return false
            }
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
        connection.cancel()
        if connection === client {
            client = nil
            print("[bridge] client disconnected")
            // Node only drops the link when iOS reclaimed its sockets, and then the listener still
            // looks ready while it refuses connections (seen on CI with pid_shutdown_sockets).
            listenAgain()
        }
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
