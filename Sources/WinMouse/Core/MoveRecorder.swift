import CoreGraphics
import Foundation
import os

/// 诊断：把一段指针移动的逐事件数据记到 CSV，用来核对系统原生曲线的实际增益、排查延迟。
///
/// 触发：菜单栏 →"录制 15 秒移动数据（诊断）"，或终端（秒数）：
///     defaults write com.winmouse.app winmouse.debug.record -int 10
/// 下一次移动鼠标时开始，最长 120 秒。输出：~/Library/Logs/WinMouse/move-<时间>.csv。
/// 开始记录时自动清掉该键，不会重复触发；到时由事件线程上的定时器落盘（不必等下一次移动）。
/// 开始/保存写系统日志：log show --predicate 'subsystem == "com.winmouse.app"'
///
/// 只在事件线程调用；不记录时每个事件只多一次时间比较，每 0.25s 读一次 UserDefaults。
final class MoveRecorder {
    static let shared = MoveRecorder()
    private init() {}

    private static let key = "winmouse.debug.record"
    private static let maxSeconds = 120.0
    private static let log = Logger(subsystem: "com.winmouse.app", category: "recorder")
    static let menuTitle = "录制 15 秒移动数据（诊断）"

    /// 任意线程调用：请求下一次移动起录（UserDefaults 线程安全，事件线程 0.25s 内看到）
    static func request(seconds: Double) {
        UserDefaults.standard.set(seconds, forKey: key)
    }

    private var checkedAt: TimeInterval = 0
    private var startNs: UInt64 = 0
    private var endAt: TimeInterval = 0
    private var rows: [String] = []
    private var timer: CFRunLoopTimer?
    private var skipped = 0

    /// 是否正在记录（顺带检查触发键、到时落盘）
    func isActive() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if endAt > 0 {
            if now < endAt { return true }
            finish()
            return false
        }
        guard now - checkedAt > 0.25 else { return false }
        checkedAt = now
        let seconds = UserDefaults.standard.double(forKey: Self.key)
        guard seconds > 0 else { return false }
        UserDefaults.standard.removeObject(forKey: Self.key)
        let duration = min(seconds, Self.maxSeconds)
        endAt = now + duration
        startNs = 0
        rows = ["t_ms,dt_ms,latency_ms,type,raw_dx,raw_dy,sys_dx,sys_dy,counts,gain,non_coalesced,loc_x,loc_y,sender,status"]
        skipped = 0
        rows.reserveCapacity(Int(duration * 1000) + 1)
        // 到时自动落盘：定时器挂在当前（事件）线程的 RunLoop 上，与 add() 不会并发
        let t = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + duration,
                                                0, 0, 0) { [weak self] _ in
            guard let self, self.endAt > 0 else { return }
            self.finish()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, .commonModes)
        timer = t
        Self.log.notice("recording started: \(duration, format: .fixed(precision: 0)) s")
        return true
    }

    /// 被筛掉（非鼠标 / 无原始计数）的移动事件：只记时间、位置与原因
    func addSkipped(_ event: CGEvent, sender: UInt64?, fromMouse: Bool, hasRaw: Bool) {
        let k = EventTap.nsPerTick / 1e6
        let t = event.timestamp
        if startNs == 0 { startNs = t }
        let tMs = t >= startNs ? Double(t - startNs) * k : 0
        let status = sender == nil ? "no-sender" : (!fromMouse ? "not-mouse" : (hasRaw ? "zero-raw" : "no-raw"))
        let loc = event.location
        skipped += 1
        rows.append(String(format: "%.3f,,,%d,,,%lld,%lld,,,,%.2f,%.2f,%llu,%@",
                           tMs, Int(event.type.rawValue),
                           event.getIntegerValueField(.mouseEventDeltaX), event.getIntegerValueField(.mouseEventDeltaY),
                           loc.x, loc.y, sender ?? 0, status))
    }

    /// - Parameter gain: 目标增益（Windows 曲线）；光标实际增益看 loc 差 / raw
    func add(_ event: CGEvent, prevTimestamp: UInt64, sender: UInt64, dx: Double, dy: Double,
             sysDx: Double, sysDy: Double, counts: Double, gain: Double) {
        // CGEvent 时间戳是 mach_absolute_time 刻度，换算成毫秒要乘 timebase
        let k = EventTap.nsPerTick / 1e6
        let t = event.timestamp
        if startNs == 0 { startNs = t }
        let now = mach_absolute_time()
        let latencyMs = now > t ? Double(now - t) * k : 0
        let tMs = t >= startNs ? Double(t - startNs) * k : 0
        let dtMs = prevTimestamp != 0 && t > prevTimestamp ? Double(t - prevTimestamp) * k : 0
        let nonCoalesced = event.flags.contains(.maskNonCoalesced) ? 1 : 0
        // 光标位置：相邻事件的位置差 = 光标实际走的距离（由 macOS 原生加速决定）
        let loc = event.location
        rows.append(String(format: "%.3f,%.3f,%.3f,%d,%.0f,%.0f,%.0f,%.0f,%.0f,%.4f,%d,%.2f,%.2f,%llu,ok",
                           tMs, dtMs, latencyMs, Int(event.type.rawValue), dx, dy,
                           sysDx, sysDy, counts, gain, nonCoalesced, loc.x, loc.y, sender))
    }

    private func finish() {
        endAt = 0
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timer = nil
        let count = rows.count - 1
        let skippedCount = skipped
        let text = rows.joined(separator: "\n") + "\n"
        rows = []
        DispatchQueue.global(qos: .utility).async {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/WinMouse", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let url = dir.appendingPathComponent("move-\(f.string(from: Date())).csv")
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                Self.log.notice("recording saved: \(url.path, privacy: .public) (\(count) events, \(skippedCount) skipped)")
            } catch {
                Self.log.error("recording save failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
