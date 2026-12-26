import Network
import XCTest

/// Real TCP connections against a real Bridge listener on 127.0.0.1.
final class BridgeTests: XCTestCase {
    private var bridge: Bridge!
    private var port: UInt16 = 0
    private var secret = ""

    override func setUpWithError() throws {
        bridge = Bridge()
        (port, secret) = try bridge.start()
        bridge.on("ping") { [weak self] payload in self?.bridge.send("pong", payload) }
    }

    private func hello(_ secret: String) -> [String: Any] {
        ["event": "hello", "payload": ["secret": secret]]
    }

    func testRejectsWrongSecret() throws {
        let pinged = expectation(description: "ping handler")
        pinged.isInverted = true
        bridge.on("ping") { _ in pinged.fulfill() }

        let client = LineClient(port: port)
        client.send(hello(String(repeating: "0", count: secret.count)), ["event": "ping", "payload": [String: Int]()])
        XCTAssertNil(client.readLine(), "the connection should be closed")
        wait(for: [pinged], timeout: 0.5)
    }

    func testRejectsSecondClient() throws {
        let first = LineClient(port: port)
        first.send(hello(secret), ["event": "ping", "payload": ["n": 1]])
        XCTAssertEqual(try first.readJSON()["event"] as? String, "pong")

        let second = LineClient(port: port)
        second.send(hello(secret), ["event": "ping", "payload": ["n": 2]])
        XCTAssertNil(second.readLine(), "a second client should be closed")

        first.send(["event": "ping", "payload": ["n": 3]])
        XCTAssertEqual(try first.readJSON()["payload"] as? [String: Int], ["n": 3])
    }

    func testRoundTripsEvent() throws {
        let client = LineClient(port: port)
        let payload: [String: Any] = ["requestId": 7, "text": "é😀\nline two", "rows": [[1, "a"], [2, NSNull()]]]
        client.send(hello(secret), ["event": "ping", "payload": payload])
        let reply = try client.readJSON()
        XCTAssertEqual(reply["event"] as? String, "pong")
        XCTAssertEqual(reply["payload"] as? NSDictionary, payload as NSDictionary)
    }

    func testRejectsLongLineBeforeHello() throws {
        let client = LineClient(port: port)
        client.sendRaw(Data(repeating: 0x41, count: Bridge.maxHelloBytes * 4))
        XCTAssertNil(client.readLine(), "an endless first line should be closed")
    }

    func testAcceptsNewClientAfterDisconnect() throws {
        let first = LineClient(port: port)
        first.send(hello(secret), ["event": "ping", "payload": ["n": 1]])
        XCTAssertEqual(try first.readJSON()["event"] as? String, "pong")
        first.close()

        // The bridge sees the close on its own queue; a hello that beats it is rejected, so retry as bridge.js does.
        var reply: String?
        for _ in 0..<20 where reply == nil {
            let next = LineClient(port: port)
            next.send(hello(secret), ["event": "ping", "payload": ["n": 2]])
            reply = next.readLine()
            if reply == nil { Thread.sleep(forTimeInterval: 0.1) }
        }
        let line = try XCTUnwrap(reply, "a new client should be accepted once the first one left")
        let pong = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(pong["payload"] as? [String: Int], ["n": 2])
    }

    func testClosesConnectionWithoutHello() throws {
        bridge.helloTimeout = 0.5
        let silent = LineClient(port: port)
        XCTAssertNil(silent.readLine(timeout: 3), "a connection that never says hello should be closed")
    }

    func testListensAgainOnSamePortAfterListenerStops() throws {
        let old = try XCTUnwrap(bridge.currentListener)
        old.cancel()
        var restarted: NWListener?
        let deadline = Date().addingTimeInterval(10)
        while restarted == nil, Date() < deadline {
            if let listener = bridge.currentListener, listener !== old, case .ready = listener.state {
                restarted = listener
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        let listener = try XCTUnwrap(restarted, "the bridge should listen again")
        XCTAssertEqual(listener.port?.rawValue, port)

        let client = LineClient(port: port)
        client.send(hello(secret), ["event": "ping", "payload": ["n": 1]])
        XCTAssertEqual(try client.readJSON()["event"] as? String, "pong")
    }

    func testRestartIfNeededKeepsWorkingListener() throws {
        let before = try XCTUnwrap(bridge.currentListener)
        bridge.restartIfNeeded()
        XCTAssertTrue(bridge.currentListener === before)
    }
}

/// Minimal newline-delimited JSON client over NWConnection (also used by DatabaseBridgeTests).
final class LineClient {
    private let connection: NWConnection
    private var buffer = Data()
    private var closed = false

    init(port: UInt16) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: DispatchQueue(label: "test-client"))
    }

    func send(_ messages: [String: Any]...) {
        var data = Data()
        for message in messages {
            data.append(try! JSONSerialization.data(withJSONObject: message))
            data.append(0x0A)
        }
        sendRaw(data)
    }

    func sendRaw(_ data: Data) {
        connection.send(content: data, completion: .idempotent)
    }

    /// The next line, or nil once the server has closed the connection.
    func readLine(timeout: TimeInterval = 5) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            if closed { return nil }
            let got = DispatchSemaphore(value: 0)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let data { self.buffer.append(data) }
                if isComplete || error != nil { self.closed = true }
                got.signal()
            }
            if got.wait(timeout: .now() + deadline.timeIntervalSinceNow) == .timedOut {
                XCTFail("timed out waiting for the bridge")
                return nil
            }
        }
    }

    func readJSON() throws -> [String: Any] {
        let line = try XCTUnwrap(readLine(), "connection closed")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    func close() {
        connection.cancel()
    }
}
