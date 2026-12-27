import CryptoKit
import Foundation
import QwenDiveCore
import Security

/// Native WSS transport for the QwenDive gateway (`/ws/skydive-native`).
/// Thread-safe `connect()` / `disconnect()` / `send`; callbacks fire on background queues.
public final class URLSessionTransport: NSObject, TransportBridge, URLSessionWebSocketDelegate {
    public static let defaultPath = "/ws/skydive-native"
    public static let maximumMessageSize: Int = 16 * 1024 * 1024
    public static let pingInterval: TimeInterval = 20.0
    public static let requestTimeout: TimeInterval = 30.0

    public var onEvent: ((ServerEvent) -> Void)?
    public var onConnectionState: ((Bool, String) -> Void)?
    /// Optional diagnostic log callback (invoked off the main thread).
    public var onLog: ((String) -> Void)?

    public let serverURL: String
    public let token: String
    /// Fixed for the lifetime of this instance and reused across reconnects.
    public let sessionId: String
    public let certFingerprintSHA256: String

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isConnectedFlag
    }

    private let lock = NSLock()
    private let endpointURL: URL?
    private let session: URLSession
    private let delegateProxy: TransportSessionDelegateProxy
    private let callbackQueue = DispatchQueue(label: "qwendive.net.callbacks", qos: .userInitiated)
    private let pingQueue = DispatchQueue(label: "qwendive.net.ping", qos: .utility)

    // All mutable connection state below is guarded by `lock`.
    private var isExplicitlyDisconnected = true
    private var isConnecting = false
    private var isConnectedFlag = false
    private var currentTask: URLSessionWebSocketTask?
    private var generation: UInt64 = 0
    private var reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var pingTimer: DispatchSourceTimer?
    private var didLogSelfSignedNotice = false

    public convenience init(config: AppConfig) {
        self.init(
            serverURL: config.serverURL,
            token: config.token,
            sessionId: UUID().uuidString,
            certFingerprintSHA256: config.certFingerprintSHA256
        )
    }

    public init(
        serverURL: String,
        token: String,
        sessionId: String = UUID().uuidString,
        certFingerprintSHA256: String = ""
    ) {
        self.serverURL = serverURL
        self.token = token
        self.sessionId = sessionId
        self.certFingerprintSHA256 = certFingerprintSHA256
        self.endpointURL = Self.buildEndpoint(serverURL: serverURL, token: token, sessionId: sessionId)

        // URLSession retains its delegate strongly; a weak proxy avoids a retain cycle
        // while still letting us keep one URLSession across reconnects.
        let proxy = TransportSessionDelegateProxy()
        self.delegateProxy = proxy

        let delegateQueue = OperationQueue()
        delegateQueue.name = "qwendive.net.session-delegate"
        delegateQueue.maxConcurrentOperationCount = 1
        self.session = URLSession(
            configuration: Self.makeSessionConfiguration(),
            delegate: proxy,
            delegateQueue: delegateQueue
        )
        super.init()
        proxy.target = self
    }

    deinit {
        lock.lock()
        isExplicitlyDisconnected = true
        isConnecting = false
        isConnectedFlag = false
        generation &+= 1
        let item = reconnectWorkItem
        reconnectWorkItem = nil
        let timer = pingTimer
        pingTimer = nil
        let task = currentTask
        currentTask = nil
        lock.unlock()

        item?.cancel()
        timer?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    // MARK: - Configuration & pure helpers

    public static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        // Bypass macOS system proxy so LAN gateway requests never get proxied into 502s.
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = requestTimeout
        config.waitsForConnectivity = false
        config.urlCache = nil
        return config
    }

    static func configureWebSocketTask(_ task: URLSessionWebSocketTask) {
        task.maximumMessageSize = maximumMessageSize
    }

    /// Builds `wss://host:port/ws/skydive-native?token=<encoded>&session=<fixedId>`.
    /// Keeps an existing non-empty path, appends `defaultPath` for bare host:port,
    /// replaces any prior `token`/`session` query items, and preserves other items.
    public static func buildEndpoint(serverURL: String, token: String, sessionId: String) -> URL? {
        var raw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.contains("://") {
            raw = "wss://" + raw
        }
        guard var components = URLComponents(string: raw),
              let host = components.host, !host.isEmpty else {
            return nil
        }

        var path = components.path
        while path.hasSuffix("/") && !path.isEmpty {
            path.removeLast()
        }
        if path.isEmpty {
            path = defaultPath
        }
        components.path = path

        let preserved = (components.queryItems ?? []).filter {
            $0.name != "token" && $0.name != "session"
        }
        components.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "session", value: sessionId),
        ] + preserved

        // URLComponents leaves "+" literal in query strings; encode it as %2B so
        // server-side form query parsers do not decode "+" as a space.
        if let encodedQuery = components.percentEncodedQuery {
            components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    static func reconnectBackoff(attempt: Int) -> TimeInterval {
        let clamped = max(0, min(attempt, 10))
        return min(15.0, pow(2.0, Double(clamped)))
    }

    /// `randomUnit` in 0...1 maps linearly to [0.8, 1.2] (+/-20% jitter).
    static func jitteredDelay(base: TimeInterval, randomUnit: Double) -> TimeInterval {
        let u = max(0.0, min(1.0, randomUnit))
        return base * (0.8 + 0.4 * u)
    }

    static func normalizeFingerprint(_ raw: String) -> String {
        raw.lowercased()
            .filter { !$0.isWhitespace }
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Empty configured fingerprint trusts any server cert (self-signed CERT_NONE parity).
    func matchesConfiguredFingerprint(certificateDER: Data) -> Bool {
        let expected = Self.normalizeFingerprint(certFingerprintSHA256)
        if expected.isEmpty { return true }
        return Self.sha256Hex(of: certificateDER) == expected
    }

    // MARK: - TransportBridge

    /// Non-blocking. Idempotent while connecting or connected; after an explicit
    /// `disconnect()`, calling `connect()` starts a fresh connection.
    public func connect() {
        lock.lock()
        if !isExplicitlyDisconnected && (isConnecting || isConnectedFlag) {
            lock.unlock()
            return
        }
        isExplicitlyDisconnected = false
        let item = reconnectWorkItem
        reconnectWorkItem = nil
        lock.unlock()

        item?.cancel()
        startConnectionAttempt()
    }

    /// Cancels the current task, ping timer, and pending reconnect without
    /// invalidating the underlying URLSession (so a later `connect()` reuses it).
    public func disconnect() {
        lock.lock()
        let shouldNotify = !isExplicitlyDisconnected || isConnectedFlag || isConnecting || currentTask != nil
        isExplicitlyDisconnected = true
        isConnecting = false
        isConnectedFlag = false
        generation &+= 1
        let item = reconnectWorkItem
        reconnectWorkItem = nil
        let timer = pingTimer
        pingTimer = nil
        let task = currentTask
        currentTask = nil
        lock.unlock()

        item?.cancel()
        timer?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        if shouldNotify {
            notifyConnectionState(false, "disconnected")
        }
    }

    /// Sends UTF-8 JSON text; silently drops when not connected.
    public func send(_ message: OutgoingMessage) {
        guard let data = try? message.jsonData(),
              let text = String(data: data, encoding: .utf8) else { return }
        lock.lock()
        guard !isExplicitlyDisconnected, isConnectedFlag, let task = currentTask else {
            lock.unlock()
            return
        }
        lock.unlock()

        task.send(.string(text)) { [weak self, weak task] error in
            guard let self, let task, let error else { return }
            self.handleConnectionFailure(task: task, reason: "send_failed: \(error.localizedDescription)")
        }
    }

    /// Sends raw binary frame as `.data` (caller packs `[0x01]+w+h+jpeg` via `BinaryFrameCodec`).
    public func sendBinaryKeyframe(_ data: Data) {
        lock.lock()
        guard !isExplicitlyDisconnected, isConnectedFlag, let task = currentTask else {
            lock.unlock()
            return
        }
        lock.unlock()

        task.send(.data(data)) { [weak self, weak task] error in
            guard let self, let task, let error else { return }
            self.handleConnectionFailure(task: task, reason: "send_failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Connection lifecycle

    private func startConnectionAttempt() {
        guard let url = endpointURL else {
            lock.lock()
            let blocked = isExplicitlyDisconnected
            isConnecting = false
            lock.unlock()
            if !blocked { notifyConnectionState(false, "invalid_server_url") }
            return
        }

        lock.lock()
        if isExplicitlyDisconnected || currentTask != nil {
            lock.unlock()
            return
        }
        isConnecting = true
        generation &+= 1
        let gen = generation
        let oldTimer = pingTimer
        pingTimer = nil
        lock.unlock()
        oldTimer?.cancel()

        // Always build a fresh task; failed tasks are never reused.
        let task = session.webSocketTask(with: url)
        Self.configureWebSocketTask(task)

        lock.lock()
        if isExplicitlyDisconnected || gen != generation {
            lock.unlock()
            task.cancel(with: .normalClosure, reason: nil)
            return
        }
        currentTask = task
        isConnecting = false
        isConnectedFlag = true
        lock.unlock()

        task.resume()
        // Enqueue connected state before starting receive so callback ordering is stable.
        notifyConnectionState(true, "connected")
        startPingTimer(for: task, generation: gen)
        receiveLoop(task: task, generation: gen)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation gen: UInt64) {
        task.receive { [weak self, weak task] result in
            guard let self, let task else { return }
            switch result {
            case .success(let message):
                guard self.isCurrentTask(task, generation: gen) else { return }
                switch message {
                case .string(let text):
                    self.handleIncomingText(text)
                case .data:
                    // Server native channel sends text JSON to clients; ignore binary.
                    break
                @unknown default:
                    break
                }
                if self.isCurrentTask(task, generation: gen) {
                    self.receiveLoop(task: task, generation: gen)
                }
            case .failure(let error):
                self.handleConnectionFailure(
                    task: task,
                    reason: "connection_lost: \(error.localizedDescription)"
                )
            }
        }
    }

    private func handleConnectionFailure(task: URLSessionWebSocketTask, reason: String) {
        lock.lock()
        guard currentTask === task else {
            lock.unlock()
            return
        }
        currentTask = nil
        isConnectedFlag = false
        isConnecting = false
        let timer = pingTimer
        pingTimer = nil
        let shouldReconnect = !isExplicitlyDisconnected
        let attempt = reconnectAttempt
        if shouldReconnect {
            reconnectAttempt += 1
        }
        lock.unlock()

        timer?.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        notifyConnectionState(false, reason)
        if shouldReconnect {
            scheduleReconnect(attempt: attempt)
        }
    }

    private func scheduleReconnect(attempt: Int) {
        let base = Self.reconnectBackoff(attempt: attempt)
        let delay = Self.jitteredDelay(base: base, randomUnit: Double.random(in: 0...1))
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.isExplicitlyDisconnected {
                self.reconnectWorkItem = nil
                self.lock.unlock()
                return
            }
            self.reconnectWorkItem = nil
            self.lock.unlock()
            self.startConnectionAttempt()
        }

        lock.lock()
        if isExplicitlyDisconnected {
            lock.unlock()
            return
        }
        let previous = reconnectWorkItem
        reconnectWorkItem = item
        lock.unlock()

        previous?.cancel()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startPingTimer(for task: URLSessionWebSocketTask, generation gen: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: pingQueue)
        timer.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        timer.setEventHandler { [weak self, weak task] in
            guard let self, let task else { return }
            guard self.isCurrentTask(task, generation: gen) else { return }
            task.sendPing { [weak self, weak task] error in
                guard let self, let task, let error else { return }
                self.handleConnectionFailure(task: task, reason: "ping_failed: \(error.localizedDescription)")
            }
        }

        lock.lock()
        guard !isExplicitlyDisconnected, generation == gen, currentTask === task else {
            lock.unlock()
            timer.resume()
            timer.cancel()
            return
        }
        let oldTimer = pingTimer
        pingTimer = timer
        lock.unlock()

        oldTimer?.cancel()
        timer.resume()
    }

    private func isCurrentTask(_ task: URLSessionWebSocketTask, generation gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isExplicitlyDisconnected && generation == gen && currentTask === task
    }

    // MARK: - Incoming text & callbacks

    /// Parses a JSON text frame and dispatches to `onEvent` synchronously on the caller
    /// (receive loop runs on a background queue). Malformed JSON is ignored.
    internal func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        guard let event = try? ServerEvent.parse(jsonData: data) else { return }
        onEvent?(event)
    }

    private func notifyConnectionState(_ connected: Bool, _ reason: String) {
        let callback = onConnectionState
        callbackQueue.async { [weak self] in
            guard self != nil else { return }
            callback?(connected, reason)
        }
    }

    private func emitLog(_ message: String) {
        NSLog("[QwenDiveNet] %@", message)
        onLog?(message)
    }

    // MARK: - URLSessionWebSocketDelegate / URLSessionTaskDelegate

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        webSocketDidOpen(webSocketTask)
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        handleConnectionFailure(task: webSocketTask, reason: "closed_by_peer (\(closeCode.rawValue))")
    }

    fileprivate func webSocketDidOpen(_ task: URLSessionWebSocketTask) {
        lock.lock()
        if currentTask === task {
            // Handshake genuinely succeeded: reset exponential backoff.
            reconnectAttempt = 0
        }
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handleTaskAuthenticationChallenge(challenge, completionHandler: completionHandler)
    }

    fileprivate func handleTaskAuthenticationChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            handleAuthenticationChallenge(challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    fileprivate func handleAuthenticationChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if Self.normalizeFingerprint(certFingerprintSHA256).isEmpty {
            var shouldLog = false
            lock.lock()
            if !didLogSelfSignedNotice {
                didLogSelfSignedNotice = true
                shouldLog = true
            }
            lock.unlock()
            if shouldLog {
                emitLog("使用自签证书直连网关（未配置证书指纹校验）")
            }
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        guard let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let certDER = SecCertificateCopyData(leaf) as Data
        if matchesConfiguredFingerprint(certificateDER: certDER) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            emitLog("网关证书 SHA-256 指纹不匹配，已拒绝连接")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Forwards URLSession callbacks to `URLSessionTransport` without retaining it.
private final class TransportSessionDelegateProxy: NSObject, URLSessionWebSocketDelegate {
    weak var target: URLSessionTransport?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        target?.urlSession(session, webSocketTask: webSocketTask, didOpenWithProtocol: `protocol`)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        target?.urlSession(session, webSocketTask: webSocketTask, didCloseWith: closeCode, reason: reason)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let target {
            target.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let target {
            target.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
