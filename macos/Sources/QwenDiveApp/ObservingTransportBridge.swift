import Foundation
import QwenDiveCore
import QwenDiveNet

/// Wraps URLSessionTransport so SessionEngine owns protocol callbacks while App observes side events.
final class ObservingTransportBridge: TransportBridge {
    private let underlying: URLSessionTransport
    private let lock = NSLock()
    private var engineOnEvent: ((ServerEvent) -> Void)?
    private var engineOnConn: ((Bool, String) -> Void)?
    private var appOnEvent: ((ServerEvent) -> Void)?
    private var appOnConn: ((Bool, String) -> Void)?

    init(underlying: URLSessionTransport) {
        self.underlying = underlying
        underlying.onEvent = { [weak self] ev in
            guard let self else { return }
            let (e, a) = self.withLock { (self.engineOnEvent, self.appOnEvent) }
            e?(ev); a?(ev)
        }
        underlying.onConnectionState = { [weak self] ok, detail in
            guard let self else { return }
            let (e, a) = self.withLock { (self.engineOnConn, self.appOnConn) }
            e?(ok, detail); a?(ok, detail)
        }
    }

    private func withLock<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var onEvent: ((ServerEvent) -> Void)? {
        get { withLock { engineOnEvent } }
        set { withLock { engineOnEvent = newValue } }
    }
    var onConnectionState: ((Bool, String) -> Void)? {
        get { withLock { engineOnConn } }
        set { withLock { engineOnConn = newValue } }
    }

    func setAppObservers(event: ((ServerEvent) -> Void)?, connection: ((Bool, String) -> Void)?) {
        withLock { appOnEvent = event; appOnConn = connection }
    }

    func connect() { underlying.connect() }
    func disconnect() { underlying.disconnect() }
    func send(_ message: OutgoingMessage) { underlying.send(message) }
    func sendBinaryKeyframe(_ data: Data) { underlying.sendBinaryKeyframe(data) }
}
