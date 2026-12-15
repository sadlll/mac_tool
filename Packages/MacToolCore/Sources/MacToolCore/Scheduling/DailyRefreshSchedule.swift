import Foundation

struct DailyRefreshSchedule {
    private static let times = [
        DateComponents(hour: 7, minute: 0, second: 0),
        DateComponents(hour: 12, minute: 30, second: 0),
        DateComponents(hour: 18, minute: 0, second: 0),
    ]
    private var recentSlots: [DateComponents] = []

    mutating func claim(_ slot: DateComponents) -> Bool {
        guard !recentSlots.contains(slot) else {
            return false
        }
        recentSlots.append(slot)
        // 最多保留两天的时点，避免常驻期间累积历史。
        if recentSlots.count > 2 * Self.times.count {
            recentSlots.removeFirst()
        }
        return true
    }

    static func nextDate(after date: Date, calendar: Calendar) -> Date? {
        times.compactMap { time in
            calendar.nextDate(after: date, matching: time, matchingPolicy: .strict, repeatedTimePolicy: .first)
        }.min()
    }

    /// 将默认异步等待留在定义模块，规避 Swift 6.3 的跨模块调用帧问题（swiftlang/swift#92017）。
    static func sleep(for duration: Duration) async throws {
        let clock = ContinuousClock()
        try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: .zero)
    }

    static func run(
        now: @Sendable () -> Date,
        sleep: @Sendable (Duration) async throws -> Void,
        refresh: @Sendable (DateComponents) async -> Void
    ) async {
        while !Task.isCancelled {
            let currentDate = now()
            let calendar = Calendar.current
            guard let deadline = nextDate(after: currentDate, calendar: calendar) else {
                return
            }
            do {
                try await sleep(.seconds(deadline.timeIntervalSince(currentDate)))
            } catch {
                return
            }
            if now() >= deadline, !Task.isCancelled {
                let slot = calendar.dateComponents([.era, .year, .month, .day, .hour, .minute], from: deadline)
                await refresh(slot)
            }
        }
    }
}
