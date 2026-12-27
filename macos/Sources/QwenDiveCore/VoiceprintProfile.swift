import Accelerate
import Foundation

/// Adaptive 3-zone CAM++ voiceprint lock with NEON SIMD cosine evaluation and strict finite-norm/dim invariants.
public final class VoiceprintProfile: VoiceprintManaging {
    private let lock = NSLock(), profileURL: URL
    public let ownerThreshold: Double, strangerThreshold: Double
    private var _enabled: Bool, ownerEmb: [Float]?, seedEmbs: [[Float]] = [], pendingEmbs: [String: [Float]] = [:], pendingOrder: [String] = [], samplesSeen = 0

    public init(profilePath: String? = nil, ownerThreshold: Double = 0.48, strangerThreshold: Double = 0.30, enabled: Bool = true) {
        let path = profilePath ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwendive/owner_voiceprint_mac.json").path
        self.profileURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        self.ownerThreshold = ownerThreshold; self.strangerThreshold = strangerThreshold; self._enabled = enabled
        if let data = try? Data(contentsOf: profileURL), let raw = try? JSONDecoder().decode([Float].self, from: data), let vec = Self.normalized(raw) {
            ownerEmb = vec; samplesSeen = max(samplesSeen, 2)
        }
    }

    public var enabled: Bool { get { lock.lock(); defer { lock.unlock() }; return _enabled } set { lock.lock(); _enabled = newValue; lock.unlock() } }
    public var statusLabel: String {
        lock.lock(); defer { lock.unlock() }
        if !_enabled { return "已暂停" }
        return ownerEmb != nil ? "自适应已锁定(\(samplesSeen)样本)" : "自动学习中(\(seedEmbs.count)/2)"
    }

    /// Zero-allocation SIMD evaluation: vDSP_svesq checks finiteness (NaN/Inf propagate) & norm in one pass.
    public func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) {
        lock.lock(); defer { lock.unlock() }
        guard _enabled else { return (true, "disabled", nil) }
        guard !embedding.isEmpty else { return (true, "uncalibrated", nil) }
        var sq: Float = 0
        vDSP_svesq(embedding, 1, &sq, vDSP_Length(embedding.count))
        guard sq.isFinite, sq > 1e-12 else { return (true, "uncalibrated", nil) }
        guard let owner = ownerEmb else { return (true, "learning", nil) }
        guard embedding.count == owner.count else { return (false, "uncalibrated", nil) }
        var dp: Float = 0
        vDSP_dotpr(embedding, 1, owner, 1, &dp, vDSP_Length(embedding.count))
        let raw = max(-1.0, min(1.0, Double(dp) / Double(sq).squareRoot()))
        guard raw.isFinite else { return (true, "uncalibrated", nil) }
        let score = (raw * 1000.0).rounded() / 1000.0
        if score >= ownerThreshold { return (true, "owner", score) }
        if score >= strangerThreshold { return (true, "uncertain", score) }
        return (false, "stranger", score)
    }

    public func stashCandidate(uttId: String, embedding: [Float]) {
        guard !uttId.isEmpty, let vec = Self.normalized(embedding) else { return }
        lock.lock(); defer { lock.unlock() }
        pendingEmbs[uttId] = vec; pendingOrder.removeAll { $0 == uttId }; pendingOrder.append(uttId)
        while pendingOrder.count > 12 { pendingEmbs.removeValue(forKey: pendingOrder.removeFirst()) }
    }

    public func confirmOwnerUtterance(_ uttId: String) -> Bool {
        lock.lock()
        var toSave: [Float]?
        defer { lock.unlock(); if let emb = toSave { saveProfile(emb) } }
        guard _enabled, let vec = pendingEmbs.removeValue(forKey: uttId) else { return false }
        pendingOrder.removeAll { $0 == uttId }
        if ownerEmb == nil {
            if let first = seedEmbs.first, first.count != vec.count { seedEmbs.removeAll() }
            seedEmbs.append(vec); guard seedEmbs.count >= 2 else { return false }
            var mean = [Float](repeating: 0, count: vec.count)
            for e in seedEmbs { vDSP_vadd(mean, 1, e, 1, &mean, 1, vDSP_Length(vec.count)) }
            guard let normed = Self.normalized(mean) else { seedEmbs.removeAll(); return false }
            ownerEmb = normed; samplesSeen = seedEmbs.count; toSave = normed; return true
        }
        guard let owner = ownerEmb, owner.count == vec.count else { return false }
        var dp: Float = 0; vDSP_dotpr(vec, 1, owner, 1, &dp, vDSP_Length(owner.count))
        guard dp >= 0.45 else { return false }
        var updated = [Float](repeating: 0, count: owner.count)
        for i in 0..<owner.count { updated[i] = 0.90 * owner[i] + 0.10 * vec[i] }
        guard let normed = Self.normalized(updated) else { return false }
        ownerEmb = normed; samplesSeen += 1; if samplesSeen % 5 == 0 { toSave = normed }; return true
    }

    public func clearProfile() {
        lock.lock(); ownerEmb = nil; seedEmbs.removeAll(); pendingEmbs.removeAll(); pendingOrder.removeAll(); samplesSeen = 0; lock.unlock()
        try? FileManager.default.removeItem(at: profileURL)
    }

    private func saveProfile(_ emb: [Float]) {
        try? FileManager.default.createDirectory(at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(emb) {
            try? d.write(to: profileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
        }
    }

    private static func normalized(_ v: [Float]) -> [Float]? {
        guard !v.isEmpty else { return nil }
        var sq: Float = 0
        vDSP_svesq(v, 1, &sq, vDSP_Length(v.count))
        var norm = sq.squareRoot()
        guard norm.isFinite, norm > 1e-6 else { return nil }
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsdiv(v, 1, &norm, &out, 1, vDSP_Length(v.count))
        return out
    }
}
