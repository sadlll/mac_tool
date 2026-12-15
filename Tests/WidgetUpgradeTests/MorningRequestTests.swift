import XCTest

final class MorningRequestTests: XCTestCase {
    @MainActor
    func testOptInAndNoReplayAfterFailureOrRestart() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendar = Calendar.current
        let morning = try XCTUnwrap(calendar.date(bySettingHour: 7, minute: 1, second: 0, of: Date()))
        let unexpected: @Sendable (MorningRequest) async -> Bool = { _ in
            XCTFail("Unexpected model request")
            return true
        }
        let disabled = await MorningRequest.run(defaults: defaults, now: morning, send: unexpected)
        XCTAssertFalse(disabled)
        defaults.set(true, forKey: MorningRequest.codex.enabledKey)
        let first = await MorningRequest.run(defaults: defaults, now: morning) { service in
            XCTAssertEqual(service, .codex)
            return false
        }
        XCTAssertTrue(first)
        XCTAssertLessThan(defaults.double(forKey: MorningRequest.codex.resultKey), 0)
        let restarted = try XCTUnwrap(UserDefaults(suiteName: suite))
        let replay = await MorningRequest.run(defaults: restarted, now: morning, send: unexpected)
        XCTAssertFalse(replay)
        defaults.set(true, forKey: MorningRequest.agy.enabledKey)
        let late = await MorningRequest.run(defaults: defaults, now: morning.addingTimeInterval(3600), send: unexpected)
        XCTAssertFalse(late)
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: morning))
        let next = await MorningRequest.run(defaults: defaults, now: tomorrow) { $0 == .agy }
        XCTAssertTrue(next)
        XCTAssertGreaterThan(defaults.double(forKey: MorningRequest.agy.resultKey), 0)
        XCTAssertEqual(defaults.double(forKey: MorningRequest.codex.resultKey), -tomorrow.timeIntervalSince1970)
    }

    func testCLIUsesEmptyWorkspaceAndHandlesExitStatus() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: script) }
        let fixture = """
        #!/bin/sh
        [ "$1" = exec ] && [ . -ef "$TMPDIR" ] && [ -z "$(ls -A)" ] && [ -z "$OPENAI_API_KEY" ]
        """
        try fixture.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let success = await MorningRequest.codex.runCLI(at: script)
        let failure = await MorningRequest.agy.runCLI(at: script)
        XCTAssertTrue(success)
        XCTAssertFalse(failure)
    }

    func testCommandsUseNonInteractiveRestrictedModes() {
        XCTAssertTrue(MorningRequest.codex.arguments.starts(with: ["exec", "--ephemeral", "--ignore-user-config"]))
        XCTAssertTrue(MorningRequest.codex.arguments.contains("read-only"))
        XCTAssertTrue(MorningRequest.agy.arguments.contains("-p"))
        XCTAssertTrue(MorningRequest.agy.arguments.contains("--sandbox"))
        XCTAssertEqual(MorningRequest.agy.arguments.last, MorningRequest.codex.arguments.last)
    }
}
