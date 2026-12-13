import AppKit
import Foundation
import os

/// 监听电源、锁屏与系统时间变化，通知调度器调整后台刷新。
@MainActor
final class WorkspacePowerMonitor {
    private enum PauseReason: String, Sendable {
        case systemSleep
        case displaySleep
        case screenLocked
    }

    enum Mode: Sendable {
        case running
        case dailyOnly
        case sleeping
    }

    private var mode: Mode {
        if pauseReasons.contains(.systemSleep) {
            return .sleeping
        }
        return pauseReasons.isEmpty ? .running : .dailyOnly
    }

    private enum WorkspaceEvent: Sendable {
        case pause(PauseReason)
        case resume(PauseReason)
        case clockChanged
    }

    private static let logger = Logger(subsystem: "com.sadlll.mac-tool", category: "PowerMonitor")
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var eventTask: Task<Void, Never>?
    private var pauseReasons: Set<PauseReason> = []

    /// 开始监听电源、锁屏、系统时间与时区通知。
    func start(
        onModeChange: @escaping @Sendable (Mode) async -> Void,
        onClockChange: @escaping @Sendable () async -> Void
    ) {
        stop()
        let (events, continuation) = AsyncStream<WorkspaceEvent>.makeStream()
        observeSystemEvents(continuation)

        eventTask = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else {
                    break
                }
                let previousMode = mode
                switch event {
                case let .pause(reason):
                    Self.logger.info("收到系统暂停事件：\(reason.rawValue, privacy: .public)")
                    pauseReasons.insert(reason)
                case let .resume(reason):
                    Self.logger.info("收到系统恢复事件：\(reason.rawValue, privacy: .public)")
                    pauseReasons.remove(reason)
                case .clockChanged:
                    await onClockChange()
                    continue
                }
                if mode != previousMode {
                    await onModeChange(mode)
                }
            }
        }
    }

    private func observeSystemEvents(_ continuation: AsyncStream<WorkspaceEvent>.Continuation) {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let distributedCenter = DistributedNotificationCenter.default()
        let notifications: [PauseReason: (pause: Notification.Name, resume: Notification.Name)] = [
            .systemSleep: (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            .displaySleep: (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            .screenLocked: (
                Notification.Name("com.apple.screenIsLocked"),
                Notification.Name("com.apple.screenIsUnlocked")
            ),
        ]

        // 各类通知进入同一个队列，按到达顺序处理。
        for (reason, names) in notifications {
            let center: NotificationCenter = reason == .screenLocked ? distributedCenter : workspaceCenter
            let pause = center.addObserver(forName: names.pause, object: nil, queue: nil) { _ in
                continuation.yield(.pause(reason))
            }
            let resume = center.addObserver(forName: names.resume, object: nil, queue: nil) { _ in
                continuation.yield(.resume(reason))
            }
            observers.append((center, pause))
            observers.append((center, resume))
        }

        let systemCenter = NotificationCenter.default
        for name: Notification.Name in [.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            let observer = systemCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
                continuation.yield(.clockChanged)
            }
            observers.append((systemCenter, observer))
        }
    }

    /// 停止监听并释放任务。
    func stop() {
        for (center, observer) in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
        eventTask?.cancel()
        eventTask = nil
        pauseReasons.removeAll()
    }
}
