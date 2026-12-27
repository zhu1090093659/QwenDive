import Foundation

/// Background /bin/zsh command runner with timeout and summary capture.
public final class SubtaskRunner: SubtaskRunning {
    private let lock = NSLock()
    private var active: [String: Process] = [:]
    private let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 35) { self.timeoutSeconds = timeoutSeconds }
    deinit { cancelAll() }

    public func submit(title: String, command: String, onFinish: @escaping (_ title: String, _ summary: String) -> Void) -> String {
        let taskId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        let pipe = Pipe()
        proc.standardOutput = pipe; proc.standardError = pipe
        lock.lock(); active[taskId] = proc; lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let t0 = Date().timeIntervalSince1970
            let flagLock = NSLock()
            var timedOut = false
            do {
                try proc.run()
                try? pipe.fileHandleForWriting.close()
            } catch {
                self?.removeActive(taskId)
                onFinish(title, "后台任务异常: \(error.localizedDescription)")
                return
            }
            let timeout = self?.timeoutSeconds ?? 35
            let timeoutItem = DispatchWorkItem {
                flagLock.lock()
                let running = proc.isRunning
                if running { timedOut = true }
                flagLock.unlock()
                if running { proc.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            timeoutItem.cancel()
            try? pipe.fileHandleForReading.close()
            self?.removeActive(taskId)

            flagLock.lock(); let didTimeout = timedOut; flagLock.unlock()
            if didTimeout { onFinish(title, "后台任务超时(\(Int(timeout))s)"); return }

            let dtMs = Int(((Date().timeIntervalSince1970 - t0) * 1000.0).rounded())
            let lines = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let preview = String(lines.prefix(10).joined(separator: "\n").prefix(600))
            onFinish(title, "[\(dtMs)ms rc=\(proc.terminationStatus)]\n\(preview.isEmpty ? "(无输出)" : preview)")
        }
        return taskId
    }

    public func cancelAll() {
        lock.lock(); let procs = Array(active.values); active.removeAll(); lock.unlock()
        for p in procs where p.isRunning { p.terminate() }
    }

    private func removeActive(_ id: String) { lock.lock(); active.removeValue(forKey: id); lock.unlock() }
}
