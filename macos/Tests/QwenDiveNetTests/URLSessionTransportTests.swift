import Foundation
import QwenDiveCore
import XCTest
@testable import QwenDiveNet

final class URLSessionTransportTests: XCTestCase {
    // 1. URL construction
    func testBuildEndpointFullPathPreserved() throws {
        let url = try XCTUnwrap(URLSessionTransport.buildEndpoint(
            serverURL: "wss://192.168.31.50:8151/ws/skydive-native",
            token: "tok123",
            sessionId: "sess-abc"
        ))
        XCTAssertEqual(url.absoluteString, "wss://192.168.31.50:8151/ws/skydive-native?token=tok123&session=sess-abc")
    }

    func testBuildEndpointHostOnlyAndTrailingSlash() throws {
        for raw in [
            "wss://192.168.31.50:8151",
            "wss://192.168.31.50:8151/",
            "wss://192.168.31.50:8151///",
            "wss://192.168.31.50:8151/ws/skydive-native/",
        ] {
            let url = try XCTUnwrap(URLSessionTransport.buildEndpoint(serverURL: raw, token: "t", sessionId: "s"))
            XCTAssertEqual(
                url.absoluteString,
                "wss://192.168.31.50:8151/ws/skydive-native?token=t&session=s",
                "unexpected URL for input \(raw)"
            )
        }
    }

    func testBuildEndpointSpecialCharacterTokenPercentEncoding() throws {
        let token = "a+b/c=d&e ?中文#frag"
        let sessionId = "fixed-session-001"
        let url = try XCTUnwrap(URLSessionTransport.buildEndpoint(
            serverURL: "wss://192.168.31.50:8151",
            token: token,
            sessionId: sessionId
        ))
        let str = url.absoluteString
        // Literal '+' must be encoded as %2B so form parsers never turn it into a space.
        XCTAssertFalse(str.contains("token=a+b"), "raw '+' leaked into query: \(str)")
        XCTAssertTrue(str.contains("token=a%2Bb"), "expected %2B for '+' in: \(str)")

        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "wss")
        XCTAssertEqual(comps.host, "192.168.31.50")
        XCTAssertEqual(comps.port, 8151)
        XCTAssertEqual(comps.path, "/ws/skydive-native")
        let items = comps.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "token" })?.value, token)
        XCTAssertEqual(items.first(where: { $0.name == "session" })?.value, sessionId)
        XCTAssertEqual(items.filter { $0.name == "token" }.count, 1)
        XCTAssertEqual(items.filter { $0.name == "session" }.count, 1)
    }

    func testBuildEndpointReplacesExistingTokenSessionAndPreservesOtherQuery() throws {
        let url = try XCTUnwrap(URLSessionTransport.buildEndpoint(
            serverURL: "wss://192.168.31.50:8151/ws/skydive-native?foo=bar&token=old&session=old",
            token: "new+token",
            sessionId: "new-session"
        ))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)).queryItems ?? []
        XCTAssertEqual(items.filter { $0.name == "foo" }.map(\.value), ["bar"])
        XCTAssertEqual(items.filter { $0.name == "token" }.map(\.value), ["new+token"])
        XCTAssertEqual(items.filter { $0.name == "session" }.map(\.value), ["new-session"])
    }

    func testBuildEndpointInvalidInputReturnsNil() {
        XCTAssertNil(URLSessionTransport.buildEndpoint(serverURL: "", token: "t", sessionId: "s"))
        XCTAssertNil(URLSessionTransport.buildEndpoint(serverURL: "   ", token: "t", sessionId: "s"))
    }

    func testSessionIdFixedPerInstanceAndInitConfig() {
        let t1 = URLSessionTransport(serverURL: "wss://192.168.31.50:8151", token: "tok")
        let t2 = URLSessionTransport(serverURL: "wss://192.168.31.50:8151", token: "tok")
        XCTAssertFalse(t1.sessionId.isEmpty)
        XCTAssertNotEqual(t1.sessionId, t2.sessionId)

        // sessionId is immutable and endpoint derived from it stays stable
        let e1 = URLSessionTransport.buildEndpoint(serverURL: t1.serverURL, token: t1.token, sessionId: t1.sessionId)
        let e2 = URLSessionTransport.buildEndpoint(serverURL: t1.serverURL, token: t1.token, sessionId: t1.sessionId)
        XCTAssertEqual(e1, e2)

        let explicit = URLSessionTransport(
            serverURL: "wss://192.168.31.50:8151/",
            token: "tk",
            sessionId: "my-fixed-sid",
            certFingerprintSHA256: "AA:BB"
        )
        XCTAssertEqual(explicit.sessionId, "my-fixed-sid")
        XCTAssertEqual(explicit.certFingerprintSHA256, "AA:BB")

        var cfg = AppConfig(serverURL: "wss://192.168.31.50:8151", token: "cfg-token")
        cfg.certFingerprintSHA256 = "cc:dd"
        let fromCfg = URLSessionTransport(config: cfg)
        XCTAssertEqual(fromCfg.token, "cfg-token")
        XCTAssertEqual(fromCfg.certFingerprintSHA256, "cc:dd")
        XCTAssertFalse(fromCfg.sessionId.isEmpty)
        XCTAssertFalse(fromCfg.isConnected)
    }

    // 2. Session and task limits
    func testSessionConfigurationBypassesProxyAndTimeouts() {
        let config = URLSessionTransport.makeSessionConfiguration()
        XCTAssertNotNil(config.connectionProxyDictionary)
        XCTAssertTrue(config.connectionProxyDictionary?.isEmpty ?? false)
        XCTAssertEqual(config.timeoutIntervalForRequest, 30.0, accuracy: 0.001)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertEqual(URLSessionTransport.maximumMessageSize, 16 * 1024 * 1024)
        XCTAssertEqual(URLSessionTransport.pingInterval, 20.0, accuracy: 0.001)
    }

    func testWebSocketTaskMaximumMessageSizeConfiguration() throws {
        // Never call resume(): zero network traffic.
        let session = URLSession(configuration: URLSessionTransport.makeSessionConfiguration())
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "wss://127.0.0.1:9/ws/skydive-native"))
        let task = session.webSocketTask(with: url)
        URLSessionTransport.configureWebSocketTask(task)
        XCTAssertEqual(task.maximumMessageSize, 16 * 1024 * 1024)
        task.cancel()
    }

    // 3. Fingerprint normalization and matching
    func testFingerprintNormalization() {
        XCTAssertEqual(URLSessionTransport.normalizeFingerprint("AA:BB:cc:01"), "aabbcc01")
        XCTAssertEqual(URLSessionTransport.normalizeFingerprint(" aA:bb\nCC-12 "), "aabbcc12")
        XCTAssertEqual(
            URLSessionTransport.normalizeFingerprint("AA:BB:CC:DD"),
            URLSessionTransport.normalizeFingerprint("aa:bb:cc:dd")
        )
        XCTAssertEqual(URLSessionTransport.normalizeFingerprint(""), "")
    }

    func testSHA256HexAndFingerprintMatchDecision() {
        let data = Data("abc".utf8)
        let hex = URLSessionTransport.sha256Hex(of: data)
        let known = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(hex, known)

        // Empty fingerprint -> trust self-signed cert
        let trustAll = URLSessionTransport(serverURL: "wss://127.0.0.1:8151", token: "t")
        XCTAssertTrue(trustAll.matchesConfiguredFingerprint(certificateDER: data))

        // Colon-separated uppercase fingerprint must match lowercase hex digest
        let colonUpper = stride(from: 0, to: known.count, by: 2).map { i -> String in
            let start = known.index(known.startIndex, offsetBy: i)
            let end = known.index(start, offsetBy: 2)
            return String(known[start..<end])
        }.joined(separator: ":").uppercased()
        let exact = URLSessionTransport(
            serverURL: "wss://127.0.0.1:8151", token: "t", certFingerprintSHA256: colonUpper
        )
        XCTAssertTrue(exact.matchesConfiguredFingerprint(certificateDER: data))
        XCTAssertFalse(exact.matchesConfiguredFingerprint(certificateDER: Data("abd".utf8)))
    }

    // 4. Reconnect backoff
    func testReconnectBackoffSequenceAndCap() {
        let seq = (0..<6).map { URLSessionTransport.reconnectBackoff(attempt: $0) }
        XCTAssertEqual(seq, [1, 2, 4, 8, 15, 15])
        XCTAssertEqual(URLSessionTransport.reconnectBackoff(attempt: -3), 1.0)
        XCTAssertEqual(URLSessionTransport.reconnectBackoff(attempt: 50), 15.0)
    }

    func testReconnectJitterBounds() {
        XCTAssertEqual(URLSessionTransport.jitteredDelay(base: 10, randomUnit: 0.0), 8.0, accuracy: 0.0001)
        XCTAssertEqual(URLSessionTransport.jitteredDelay(base: 10, randomUnit: 0.5), 10.0, accuracy: 0.0001)
        XCTAssertEqual(URLSessionTransport.jitteredDelay(base: 10, randomUnit: 1.0), 12.0, accuracy: 0.0001)
    }

    // 5. Incoming text dispatch and disconnected send behavior
    func testHandleIncomingTextDispatchesServerEventsAndIgnoresGarbage() {
        let transport = URLSessionTransport(serverURL: "wss://127.0.0.1:8151", token: "t")
        var received: [ServerEvent] = []
        transport.onEvent = { received.append($0) }

        transport.handleIncomingText("{\"type\":\"ready\",\"session\":\"abc\"}")
        transport.handleIncomingText("{\"type\":\"capture_now\"}")
        transport.handleIncomingText("{\"type\":\"text_input\"}") // unknown upstream-only type -> .unknown
        transport.handleIncomingText("{\"type\":\"exec_batch\",\"req_id\":\"r1\",\"mode\":\"fast\",\"actions\":[{\"act\":\"click\",\"x\":120,\"y\":340}]}")

        XCTAssertEqual(received.count, 4)
        XCTAssertEqual(received[0], .ready(session: "abc"))
        XCTAssertEqual(received[1], .captureNow)
        XCTAssertEqual(received[2], .unknown(type: "text_input"))
        guard case .execBatch(let reqId, let mode, let actions) = received[3] else {
            return XCTFail("expected execBatch event, got \(received[3])")
        }
        XCTAssertEqual(reqId, "r1")
        XCTAssertEqual(mode, "fast")
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.act, "click")
        XCTAssertEqual(actions.first?.x, 120)
        XCTAssertEqual(actions.first?.y, 340)

        // Malformed payloads must never crash or emit events.
        transport.handleIncomingText("")
        transport.handleIncomingText("not json")
        transport.handleIncomingText("{\"type\":")
        transport.handleIncomingText("[1,2,3]") // non-object -> .unknown(type: "non_object")
        XCTAssertEqual(received.count, 5)
        XCTAssertEqual(received.last, .unknown(type: "non_object"))
    }

    func testDisconnectedSendAndRepeatedDisconnectAreSafeNoOps() {
        let transport = URLSessionTransport(serverURL: "wss://127.0.0.1:8151", token: "t")
        var states: [(Bool, String)] = []
        transport.onConnectionState = { states.append(($0, $1)) }
        transport.send(.textInput(text: "hello"))
        transport.sendBinaryKeyframe(BinaryFrameCodec.keyframe(jpegData: Data([0xFF, 0xD8]), width: 2, height: 2))
        transport.disconnect()
        transport.disconnect()
        XCTAssertFalse(transport.isConnected)
        XCTAssertTrue(states.isEmpty, "disconnect when never connected should stay silent")
    }
}
