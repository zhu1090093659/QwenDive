import Foundation
import QwenDiveCore
import QwenDiveNet

/// Wraps URLSessionTransport so SessionEngine owns the protocol callbacks while App
/// observes a side channel without overwriting SessionEngine's handlers.
final class ObservingTransportBridge: TransportBridge {
    private let underlying: URLSessionTransport
    private let lock = NSLock()
    private var engineOnEvent: ((ServerEvent) -> Void)?
    private var engineOnConnectionState: ((Bool, String) -> Void)?
    private var appEventHandler: ((ServerEvent) -> Void)?
    private var appConnectionHandler: ((Bool, String) -> Void)?

    init(underlying: URLSessionTransport) {
        self.underlying = underlying
        underlying.onEvent = { [weak self] event in
            self?.receive(event: event)
        }
        underlying.onConnectionState = { [weak self] connected, detail in
            self?.receiveConnection(connected: connected, detail: detail)
        }
    }

    var onEvent: ((ServerEvent) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return engineOnEvent }
        set { lock.lock(); engineOnEvent = newValue; lock.unlock() }
    }

    var onConnectionState: ((Bool, String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return engineOnConnectionState }
        set { lock.lock(); engineOnConnectionState = newValue; lock.unlock() }
    }

    func setAppObservers(
        event: ((ServerEvent) -> Void)?,
        connection: ((Bool, String) -> Void)?
    ) {
        lock.lock()
        appEventHandler = event
        appConnectionHandler = connection
        lock.unlock()
    }

    func connect() { underlying.connect() }
    func disconnect() { underlying.disconnect() }
    func send(_ message: OutgoingMessage) { underlying.send(message) }
    func sendBinaryKeyframe(_ data: Data) { underlying.sendBinaryKeyframe(data) }

    private func receive(event: ServerEvent) {
        lock.lock()
        let engineCb = engineOnEvent
        let appCb = appEventHandler
        lock.unlock()
        engineCb?(event)
        appCb?(event)
    }

    private func receiveConnection(connected: Bool, detail: String) {
        lock.lock()
        let engineCb = engineOnConnectionState
        let appCb = appConnectionHandler
        lock.unlock()
        engineCb?(connected, detail)
        appCb?(connected, detail)
    }
}
