import Foundation

enum MorningRequest: String, CaseIterable, Sendable {
    case codex
    case agy

    var enabledKey: String {
        "morning.\(rawValue).enabled"
    }

    var resultKey: String {
        "morning.\(rawValue).result"
    }

    private var dayKey: String {
        "morning.\(rawValue).day"
    }

    var executable: URL? {
        let directories = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS",
            "/Applications/Codex.app/Contents/Resources",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
        ]
        return directories.map { URL(fileURLWithPath: $0).appendingPathComponent(rawValue) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    var arguments: [String] {
        let prompt = "Reply only OK. Do not use tools or access files."
        switch self {
        case .codex:
            return [
                "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
                "--sandbox", "read-only", prompt,
            ]
        case .agy:
            return ["--sandbox", "--mode", "plan", "--disable-slash-commands", "--print-timeout", "45s", "-p", prompt]
        }
    }

    /// 先记当日尝试，防止启动后退出、时钟回拨或请求结果不明时重复消费。
    @MainActor
    static func run(
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        send: @Sendable (MorningRequest) async -> Bool = { await $0.send() }
    ) async -> Bool {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        guard parts.hour == 7, (parts.minute ?? 60) < 5 else { return false }
        let day = (parts.year ?? 0) * 10000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
        var attempted = false
        for service in allCases where defaults.bool(forKey: service.enabledKey) {
            guard !Task.isCancelled, defaults.integer(forKey: service.dayKey) < day else { continue }
            defaults.set(day, forKey: service.dayKey)
            defaults.set(0.0, forKey: service.resultKey)
            attempted = true
            let success = await send(service)
            defaults.set(now.timeIntervalSince1970 * (success ? 1 : -1), forKey: service.resultKey)
        }
        return attempted
    }

    private func send() async -> Bool {
        guard let executable else { return false }
        return await runCLI(at: executable)
    }

    func runCLI(at executable: URL) async -> Bool {
        guard !Task.isCancelled else { return false }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let process = Process()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            process.currentDirectoryURL = directory
            process.executableURL = executable
            process.arguments = arguments
            process.environment = [
                "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                "TMPDIR": directory.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while process.isRunning, !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            if process.isRunning {
                process.terminate()
                return false
            }
            return process.terminationReason == .exit && process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
