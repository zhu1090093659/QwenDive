import CryptoKit
import Foundation
import QwenDiveCore
import Security

/// Native WSS transport for `/ws/skydive-native` with strict cert fingerprint pinning and backoff reconnect.
public final class URLSessionTransport: NSObject, TransportBridge, URLSessionWebSocketDelegate {
    public static let defaultPath = "/ws/skydive-native", maximumMessageSize = 16 * 1024 * 1024
    public static let pingInterval: TimeInterval = 20.0, requestTimeout: TimeInterval = 30.0

    public var onEvent: ((ServerEvent) -> Void)?, onConnectionState: ((Bool, String) -> Void)?, onLog: ((String) -> Void)?
    public let serverURL: String, token: String, sessionId: String, certFingerprintSHA256: String
    public var isConnected: Bool { withLock { isConnectedFlag } }

    private let lock = NSLock(), endpointURL: URL?, session: URLSession, delegateProxy = TransportSessionDelegateProxy()
    private let callbackQueue = DispatchQueue(label: "qwendive.net.callbacks", qos: .userInitiated)
    private let pingQueue = DispatchQueue(label: "qwendive.net.ping", qos: .utility)
    private var isExplicitlyDisconnected = true, isConnecting = false, isConnectedFlag = false, didLogSelfSignedNotice = false
    private var currentTask: URLSessionWebSocketTask?, generation: UInt64 = 0, reconnectAttempt = 0
    private var reconnectWorkItem: DispatchWorkItem?, pingTimer: DispatchSourceTimer?

    public convenience init(config: AppConfig) {
        self.init(serverURL: config.serverURL, token: config.token, sessionId: UUID().uuidString, certFingerprintSHA256: config.certFingerprintSHA256)
    }

    public init(serverURL: String, token: String, sessionId: String = UUID().uuidString, certFingerprintSHA256: String = "") {
        self.serverURL = serverURL; self.token = token; self.sessionId = sessionId; self.certFingerprintSHA256 = certFingerprintSHA256
        self.endpointURL = Self.buildEndpoint(serverURL: serverURL, token: token, sessionId: sessionId)
        let q = OperationQueue(); q.name = "qwendive.net.session-delegate"; q.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: Self.makeSessionConfiguration(), delegate: delegateProxy, delegateQueue: q)
        super.init(); delegateProxy.target = self
    }

    deinit {
        let (item, timer, task) = withLock { () -> (DispatchWorkItem?, DispatchSourceTimer?, URLSessionWebSocketTask?) in
            isExplicitlyDisconnected = true; isConnecting = false; isConnectedFlag = false; generation &+= 1
            defer { reconnectWorkItem = nil; pingTimer = nil; currentTask = nil }
            return (reconnectWorkItem, pingTimer, currentTask)
        }
        item?.cancel(); timer?.cancel(); task?.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel()
    }

    private func withLock<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    public static func makeSessionConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.default
        c.connectionProxyDictionary = [:]; c.timeoutIntervalForRequest = requestTimeout; c.waitsForConnectivity = false; c.urlCache = nil
        return c
    }

    static func configureWebSocketTask(_ task: URLSessionWebSocketTask) { task.maximumMessageSize = maximumMessageSize }
    static func reconnectBackoff(attempt: Int) -> TimeInterval { min(15.0, pow(2.0, Double(max(0, min(attempt, 10))))) }
    static func jitteredDelay(base: TimeInterval, randomUnit: Double) -> TimeInterval { base * (0.8 + 0.4 * max(0, min(1, randomUnit))) }
    static func normalizeFingerprint(_ raw: String) -> String { raw.lowercased().filter { !$0.isWhitespace && $0 != ":" && $0 != "-" } }
    static func sha256Hex(of data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public static func buildEndpoint(serverURL: String, token: String, sessionId: String) -> URL? {
        var raw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.contains("://") { raw = "wss://" + raw }
        guard var comps = URLComponents(string: raw), let host = comps.host, !host.isEmpty else { return nil }
        var path = comps.path; while path.hasSuffix("/") && !path.isEmpty { path.removeLast() }
        comps.path = path.isEmpty ? defaultPath : path
        let preserved = (comps.queryItems ?? []).filter { $0.name != "token" && $0.name != "session" }
        comps.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "session", value: sessionId)] + preserved
        if let q = comps.percentEncodedQuery { comps.percentEncodedQuery = q.replacingOccurrences(of: "+", with: "%2B") }
        return comps.url
    }

    /// Empty/whitespace config trusts self-signed cert; non-empty malformed config (e.g. ":::") fails closed.
    func matchesConfiguredFingerprint(certificateDER: Data) -> Bool {
        let trimmed = certFingerprintSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let expected = Self.normalizeFingerprint(trimmed)
        return !expected.isEmpty && Self.sha256Hex(of: certificateDER) == expected
    }

    public func connect() {
        let (shouldStart, oldItem) = withLock { () -> (Bool, DispatchWorkItem?) in
            guard isExplicitlyDisconnected || (!isConnecting && !isConnectedFlag) else { return (false, nil) }
            isExplicitlyDisconnected = false; defer { reconnectWorkItem = nil }; return (true, reconnectWorkItem)
        }
        guard shouldStart else { return }
        oldItem?.cancel(); startConnectionAttempt()
    }

    public func disconnect() {
        let (notify, item, timer, task) = withLock { () -> (Bool, DispatchWorkItem?, DispatchSourceTimer?, URLSessionWebSocketTask?) in
            let n = !isExplicitlyDisconnected || isConnectedFlag || isConnecting || currentTask != nil
            isExplicitlyDisconnected = true; isConnecting = false; isConnectedFlag = false; generation &+= 1
            defer { reconnectWorkItem = nil; pingTimer = nil; currentTask = nil }
            return (n, reconnectWorkItem, pingTimer, currentTask)
        }
        item?.cancel(); timer?.cancel(); task?.cancel(with: .normalClosure, reason: nil)
        if notify { notifyConnectionState(false, "disconnected") }
    }

    public func send(_ message: OutgoingMessage) {
        if let d = try? message.jsonData(), let t = String(data: d, encoding: .utf8) { sendPayload(.string(t)) }
    }
    public func sendBinaryKeyframe(_ data: Data) { sendPayload(.data(data)) }

    private func sendPayload(_ msg: URLSessionWebSocketTask.Message) {
        guard let task = withLock({ (!isExplicitlyDisconnected && isConnectedFlag) ? currentTask : nil }) else { return }
        task.send(msg) { [weak self, weak task] err in
            if let self, let task, let err { self.handleConnectionFailure(task: task, reason: "send_failed: \(err.localizedDescription)") }
        }
    }

    private func startConnectionAttempt() {
        guard let url = endpointURL else {
            if !withLock({ isConnecting = false; return isExplicitlyDisconnected }) { notifyConnectionState(false, "invalid_server_url") }
            return
        }
        guard let (gen, oldTimer) = withLock({ () -> (UInt64, DispatchSourceTimer?)? in
            guard !isExplicitlyDisconnected, currentTask == nil else { return nil }
            isConnecting = true; generation &+= 1; defer { pingTimer = nil }; return (generation, pingTimer)
        }) else { return }
        oldTimer?.cancel()

        let task = session.webSocketTask(with: url); Self.configureWebSocketTask(task)
        guard withLock({ guard !isExplicitlyDisconnected, gen == generation else { return false }; currentTask = task; isConnecting = false; isConnectedFlag = true; return true }) else {
            task.cancel(with: .normalClosure, reason: nil); return
        }
        task.resume(); notifyConnectionState(true, "connected"); startPingTimer(for: task, generation: gen); receiveLoop(task: task, generation: gen)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation gen: UInt64) {
        task.receive { [weak self, weak task] result in
            guard let self, let task else { return }
            switch result {
            case .success(let msg):
                guard self.isCurrentTask(task, generation: gen) else { return }
                if case .string(let text) = msg { self.handleIncomingText(text) }
                if self.isCurrentTask(task, generation: gen) { self.receiveLoop(task: task, generation: gen) }
            case .failure(let err): self.handleConnectionFailure(task: task, reason: "connection_lost: \(err.localizedDescription)")
            }
        }
    }

    private func handleConnectionFailure(task: URLSessionWebSocketTask, reason: String) {
        guard let (timer, retry, attempt) = withLock({ () -> (DispatchSourceTimer?, Bool, Int)? in
            guard currentTask === task else { return nil }
            currentTask = nil; isConnectedFlag = false; isConnecting = false
            let t = pingTimer; pingTimer = nil; let r = !isExplicitlyDisconnected; let a = reconnectAttempt; if r { reconnectAttempt += 1 }
            return (t, r, a)
        }) else { return }
        timer?.cancel(); task.cancel(with: .normalClosure, reason: nil); notifyConnectionState(false, reason)
        if retry { scheduleReconnect(attempt: attempt) }
    }

    private func scheduleReconnect(attempt: Int) {
        let delay = Self.jitteredDelay(base: Self.reconnectBackoff(attempt: attempt), randomUnit: Double.random(in: 0...1))
        let item = DispatchWorkItem { [weak self] in
            if let self, self.withLock({ self.reconnectWorkItem = nil; return !self.isExplicitlyDisconnected }) { self.startConnectionAttempt() }
        }
        guard let prev = withLock({ () -> DispatchWorkItem?? in guard !isExplicitlyDisconnected else { return nil }; defer { reconnectWorkItem = item }; return reconnectWorkItem }) else { return }
        prev?.cancel(); DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startPingTimer(for task: URLSessionWebSocketTask, generation gen: UInt64) {
        let timer = DispatchSource.makeTimerSource(queue: pingQueue)
        timer.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval)
        timer.setEventHandler { [weak self, weak task] in
            guard let self, let task, self.isCurrentTask(task, generation: gen) else { return }
            task.sendPing { [weak self, weak task] err in if let self, let task, let err { self.handleConnectionFailure(task: task, reason: "ping_failed: \(err.localizedDescription)") } }
        }
        guard let prev = withLock({ () -> DispatchSourceTimer?? in guard !isExplicitlyDisconnected, generation == gen, currentTask === task else { return nil }; defer { pingTimer = timer }; return pingTimer }) else {
            timer.resume(); timer.cancel(); return
        }
        prev?.cancel(); timer.resume()
    }

    private func isCurrentTask(_ task: URLSessionWebSocketTask, generation gen: UInt64) -> Bool { withLock { !isExplicitlyDisconnected && generation == gen && currentTask === task } }
    internal func handleIncomingText(_ text: String) { if let d = text.data(using: .utf8), let ev = try? ServerEvent.parse(jsonData: d) { onEvent?(ev) } }
    private func notifyConnectionState(_ ok: Bool, _ reason: String) { let cb = onConnectionState; callbackQueue.async { [weak self] in if self != nil { cb?(ok, reason) } } }
    private func emitLog(_ message: String) { NSLog("[QwenDiveNet] %@", message); onLog?(message) }

    public func urlSession(_ s: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol p: String?) { withLock { if currentTask === webSocketTask { reconnectAttempt = 0 } } }
    public func urlSession(_ s: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith c: URLSessionWebSocketTask.CloseCode, reason: Data?) { handleConnectionFailure(task: webSocketTask, reason: "closed_by_peer (\(c.rawValue))") }
    public func urlSession(_ s: URLSession, didReceive ch: URLAuthenticationChallenge, completionHandler h: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { handleAuthChallenge(ch, completionHandler: h) }
    public func urlSession(_ s: URLSession, task: URLSessionTask, didReceive ch: URLAuthenticationChallenge, completionHandler h: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { handleAuthChallenge(ch, completionHandler: h) }

    private func handleAuthChallenge(_ ch: URLAuthenticationChallenge, completionHandler h: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard ch.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = ch.protectionSpace.serverTrust else { h(.performDefaultHandling, nil); return }
        if certFingerprintSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if withLock({ guard !didLogSelfSignedNotice else { return false }; didLogSelfSignedNotice = true; return true }) { emitLog("使用自签证书直连网关（未配置证书指纹校验）") }
            h(.useCredential, URLCredential(trust: trust)); return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              matchesConfiguredFingerprint(certificateDER: SecCertificateCopyData(leaf) as Data) else {
            emitLog("网关证书 SHA-256 指纹不匹配，已拒绝连接"); h(.cancelAuthenticationChallenge, nil); return
        }
        h(.useCredential, URLCredential(trust: trust))
    }
}

private final class TransportSessionDelegateProxy: NSObject, URLSessionWebSocketDelegate {
    weak var target: URLSessionTransport?
    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didOpenWithProtocol p: String?) { target?.urlSession(s, webSocketTask: t, didOpenWithProtocol: p) }
    func urlSession(_ s: URLSession, webSocketTask t: URLSessionWebSocketTask, didCloseWith c: URLSessionWebSocketTask.CloseCode, reason r: Data?) { target?.urlSession(s, webSocketTask: t, didCloseWith: c, reason: r) }
    func urlSession(_ s: URLSession, didReceive ch: URLAuthenticationChallenge, completionHandler h: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let target { target.urlSession(s, didReceive: ch, completionHandler: h) } else { h(.performDefaultHandling, nil) }
    }
    func urlSession(_ s: URLSession, task t: URLSessionTask, didReceive ch: URLAuthenticationChallenge, completionHandler h: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let target { target.urlSession(s, task: t, didReceive: ch, completionHandler: h) } else { h(.performDefaultHandling, nil) }
    }
}
