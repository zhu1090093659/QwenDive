import Foundation

/// Port of client/edge_audio.py AdaptiveVoiceprintLock over precomputed CAM++ embeddings.
public final class VoiceprintProfile: VoiceprintManaging {
    private let lock = NSLock()
    private let profileURL: URL
    public let ownerThreshold: Double
    public let strangerThreshold: Double

    private var _enabled: Bool
    private var ownerEmb: [Float]?
    private var seedEmbs: [[Float]] = []
    private var pendingEmbs: [String: [Float]] = [:]
    private var pendingOrder: [String] = []
    private var samplesSeen: Int = 0

    public init(
        profilePath: String? = nil,
        ownerThreshold: Double = 0.48,
        strangerThreshold: Double = 0.30,
        enabled: Bool = true
    ) {
        let path = profilePath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".qwendive/owner_voiceprint_mac.json").path
        self.profileURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        self.ownerThreshold = ownerThreshold
        self.strangerThreshold = strangerThreshold
        self._enabled = enabled
        loadProfileLocked()
    }

    public var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set { lock.lock(); _enabled = newValue; lock.unlock() }
    }

    public var statusLabel: String {
        lock.lock()
        defer { lock.unlock() }
        if !_enabled { return "已暂停" }
        if ownerEmb != nil {
            return "自适应已锁定(\(samplesSeen)样本)"
        }
        return "自动学习中(\(seedEmbs.count)/2)"
    }

    public func evaluate(embedding: [Float]) -> (pass: Bool, zone: String, score: Double?) {
        lock.lock()
        defer { lock.unlock() }
        guard _enabled else { return (true, "disabled", nil) }
        guard !embedding.isEmpty, let vec = Self.normalized(embedding) else {
            return (true, "uncalibrated", nil)
        }
        guard let owner = ownerEmb else {
            return (true, "learning", nil)
        }
        let raw = Self.dot(vec, owner)
        let score = (raw * 1000.0).rounded() / 1000.0
        if score >= ownerThreshold { return (true, "owner", score) }
        if score >= strangerThreshold { return (true, "uncertain", score) }
        return (false, "stranger", score)
    }

    public func stashCandidate(uttId: String, embedding: [Float]) {
        guard !uttId.isEmpty, let vec = Self.normalized(embedding) else { return }
        lock.lock()
        defer { lock.unlock() }
        pendingEmbs[uttId] = vec
        pendingOrder.removeAll { $0 == uttId }
        pendingOrder.append(uttId)
        while pendingOrder.count > 12 || pendingEmbs.count > 12 {
            if pendingOrder.isEmpty { break }
            let old = pendingOrder.removeFirst()
            pendingEmbs.removeValue(forKey: old)
        }
    }

    public func confirmOwnerUtterance(_ uttId: String) -> Bool {
        lock.lock()
        var toSave: [Float]?
        defer {
            lock.unlock()
            if let emb = toSave { saveProfile(emb) }
        }
        guard _enabled else { return false }
        guard let vec = pendingEmbs.removeValue(forKey: uttId) else { return false }
        pendingOrder.removeAll { $0 == uttId }

        if ownerEmb == nil {
            seedEmbs.append(vec)
            if seedEmbs.count >= 2 {
                var mean = [Float](repeating: 0, count: vec.count)
                for e in seedEmbs where e.count == vec.count {
                    for i in 0..<vec.count { mean[i] += e[i] }
                }
                let scale = Float(1.0 / Double(seedEmbs.count))
                for i in 0..<mean.count { mean[i] *= scale }
                guard let normed = Self.normalized(mean) else { return false }
                ownerEmb = normed
                samplesSeen = seedEmbs.count
                toSave = normed
                return true
            }
            return false
        } else {
            guard let owner = ownerEmb else { return false }
            let sim = Self.dot(vec, owner)
            if sim >= 0.45 {
                let count = min(owner.count, vec.count)
                var updated = [Float](repeating: 0, count: count)
                for i in 0..<count { updated[i] = 0.90 * owner[i] + 0.10 * vec[i] }
                guard let normed = Self.normalized(updated) else { return false }
                ownerEmb = normed
                samplesSeen += 1
                if samplesSeen % 5 == 0 { toSave = normed }
                return true
            }
            return false
        }
    }

    public func clearProfile() {
        lock.lock()
        ownerEmb = nil
        seedEmbs.removeAll()
        pendingEmbs.removeAll()
        pendingOrder.removeAll()
        samplesSeen = 0
        lock.unlock()
        try? FileManager.default.removeItem(at: profileURL)
    }

    // MARK: - Persistence & math

    private func loadProfileLocked() {
        guard let data = try? Data(contentsOf: profileURL),
              let raw = try? JSONDecoder().decode([Float].self, from: data),
              let vec = Self.normalized(raw) else { return }
        ownerEmb = vec
        samplesSeen = max(samplesSeen, 2)
    }

    private func saveProfile(_ emb: [Float]) {
        do {
            try FileManager.default.createDirectory(
                at: profileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(emb)
            try data.write(to: profileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
        } catch {
            // Persistence failure never blocks voice pipeline.
        }
    }

    private static func normalized(_ v: [Float]) -> [Float]? {
        guard !v.isEmpty else { return nil }
        var sq = 0.0
        for x in v { sq += Double(x) * Double(x) }
        let norm = sq.squareRoot()
        guard norm > 1e-6 else { return nil }
        return v.map { Float(Double($0) / norm) }
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var s = 0.0
        for i in 0..<n { s += Double(a[i]) * Double(b[i]) }
        return s
    }
}
