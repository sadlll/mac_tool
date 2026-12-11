import Foundation

enum DailyRefreshSchedule {
    private static let times = [
        DateComponents(hour: 7, minute: 0, second: 0),
        DateComponents(hour: 12, minute: 30, second: 0),
        DateComponents(hour: 18, minute: 0, second: 0),
    ]

    static func nextDate(after date: Date, calendar: Calendar) -> Date? {
        times.compactMap { time in
            calendar.nextDate(after: date, matching: time, matchingPolicy: .strict, repeatedTimePolicy: .first)
        }.min()
    }

    static func run(
        now: @Sendable () -> Date,
        sleep: @Sendable (Duration) async throws -> Void,
        refresh: @Sendable () async -> Void
    ) async {
        while !Task.isCancelled {
            let currentDate = now()
            guard let deadline = nextDate(after: currentDate, calendar: .autoupdatingCurrent) else {
                return
            }
            do {
                try await sleep(.seconds(deadline.timeIntervalSince(currentDate)))
            } catch {
                return
            }
            if now() >= deadline, !Task.isCancelled {
                await refresh()
            }
        }
    }
}
