import Foundation
import QwenDiveCore

public final class PlaceholderTransport: TransportBridge {
    public var onEvent: ((ServerEvent) -> Void)?
    public var onConnectionState: ((Bool, String) -> Void)?
    public init() {}
    public func connect() {}
    public func disconnect() {}
    public func send(_ message: OutgoingMessage) {}
    public func sendBinaryKeyframe(_ data: Data) {}
}
