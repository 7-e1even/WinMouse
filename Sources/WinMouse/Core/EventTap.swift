import CoreGraphics
import Foundation
import os

/// HID 级事件 tap：滚轮、侧键在这里接管；指针移动只读不改。
///
/// 模块（对应三个开源项目的核心功能）：
/// - 指针移动：Windows 曲线写进 macOS 原生指针加速（见 PointerAccel），光标由系统按曲线移动。
///   这里用只监听的 tap 读取原始计数，供设置窗口实时监测与诊断录制——改写位移字段
///   不会改变光标行程（WindowServer 在 tap 之前就算好了位置），所以不再改写
/// - 滚轮：平滑滚动（每格固定距离 + 逐帧动画 + 可选加速 + ⇧横向/⌥精细）或速度倍率，
///   外加方向反转（只处理滚轮离散滚动，触控板连续滚动不动）—— Mos / Mac Mouse Fix 核心
/// - 侧键：X1/X2 重映射为 前进/后退（⌘[ / ⌘]）—— Mac Mouse Fix 核心
///
/// 线程模型（跟手的关键）：
/// tap 不挂在主线程，而是跑在专用事件线程（userInteractive QoS）上，
/// 设置窗口动画、菜单、权限轮询定时器都阻塞不了鼠标事件。
/// - start()/stop()/isRunning：仅主线程调用
/// - port/source、逐事件速度与亚像素余量：仅事件线程访问
/// - monitor：事件线程写、主线程读（NSLock 保护）
///
/// 移动走单独的只监听 tap（listenOnly）：系统不必等回调返回，监测对跟手零影响。
final class EventTap {
    /// 最近一次移动事件的处理结果（供设置窗口实时监测）
    struct MonitorSample {
        /// 事件时间（systemUptime）；0 = 尚无事件
        var uptime: TimeInterval = 0
        /// 瞬时速度，counts/ms
        var speed: Double = 0
        /// 曲线输入：本次上报计数
        var reportCounts: Double = 0
        /// 曲线本身的增益（不含灵敏度）
        var curveGain: Double = 0
        /// 目标总增益（含灵敏度）
        var gain: Double = 0
        /// macOS 实际增益：近期累计系统增量 / 累计原始计数；0 = 未知
        var systemScale: Double = 0
    }

    /// 最近一次滚轮格的处理结果（供设置窗口实时监测）
    struct ScrollSample {
        /// 事件时间（systemUptime）；0 = 尚无事件
        var uptime: TimeInterval = 0
        /// 本次格数（不带方向）
        var ticks: Double = 0
        /// true = 格数来自 IOHIDEvent 原始值；false = 按事件计 1 格
        var rawInput = false
        /// 加速倍率
        var gain: Double = 1
        /// 本次每格距离（pt，含速度倍率与精细系数，不含加速）
        var step: Double = 0
        /// ⇧ 横向 / ⌥ 精细
        var horizontal = false
        var precise = false
    }

    static let shared = EventTap()
    private init() {}
    private static let log = Logger(subsystem: "com.winmouse.app", category: "tap")

    // 仅事件线程访问（stop 的拆除块也在事件线程上执行）
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    /// 指针移动的只监听 tap
    private var movePort: CFMachPort?
    private var moveSource: CFRunLoopSource?

    // 仅主线程访问
    private var thread: Thread?
    private var eventRunLoop: RunLoop?
    private var threadDone: DispatchSemaphore?
    private(set) var isRunning = false

    // 指针移动监测：逐事件瞬时速度（仅事件线程访问）
    private var lastTimestamp: UInt64 = 0
    private var speed: Double = 0
    // macOS 实际增益 = 累计系统增量 / 累计原始计数（累计求比值，抵消逐事件整数舍入的偏差）
    private var scaleSysSum: Double = 0
    private var scaleRawSum: Double = 0

    /// CGEvent 时间戳是 mach_absolute_time 刻度（Apple 芯片每刻 41.67ns，Intel 为 1ns），不是纳秒
    static let nsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    private let monitorLock = NSLock()
    private var monitorSample = MonitorSample()
    private var scrollSample = ScrollSample()

    // 平滑滚动动画（仅事件线程访问）
    private let scroller = SmoothScroller()

    // 滚轮：行/像素增量的缩放余量（仅事件线程访问）
    private var remLineV = 0.0
    private var remLineH = 0.0
    private var remPxV = 0.0
    private var remPxH = 0.0

    // 设置很少变化；避免高回报率下每个事件都读 UserDefaults。
    private var cachedSettings: Settings.Snapshot?
    private var cachedSettingsUptime: TimeInterval = 0

    /// 无辅助功能权限时返回 false
    @discardableResult
    func start() -> Bool {
        guard thread == nil else { return true }

        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        var tapCreated = false

        let t = Thread { [weak self] in
            guard let self else { return }
            let rl = RunLoop.current
            rl.add(Port(), forMode: .common) // 保活：无事件源时 RunLoop 也不退出
            tapCreated = self.installTap(on: rl)
            self.eventRunLoop = rl
            ready.signal()
            guard tapCreated else { return }
            CFRunLoopRun() // 直到 stop() 在本线程拆除 tap 并 CFRunLoopStop
            done.signal()
        }
        t.name = "winmouse.event-tap"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        threadDone = done

        guard tapCreated else {
            threadDone = nil
            eventRunLoop = nil
            return false
        }
        thread = t
        isRunning = true
        return true
    }

    func stop() {
        guard thread != nil, let rl = eventRunLoop else { return }
        thread = nil
        eventRunLoop = nil
        isRunning = false

        // FIFO：先在事件线程上拆 tap 并复位状态，再停 RunLoop，
        // 保证拆除不会与正在执行的回调竞争
        let cfRL = rl.getCFRunLoop()
        CFRunLoopPerformBlock(cfRL, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self else { return }
            for source in [self.source, self.moveSource].compactMap({ $0 }) {
                CFRunLoopRemoveSource(cfRL, source, .commonModes)
            }
            for port in [self.port, self.movePort].compactMap({ $0 }) { CFMachPortInvalidate(port) }
            self.source = nil
            self.port = nil
            self.moveSource = nil
            self.movePort = nil
            self.resetState()
        }
        CFRunLoopPerformBlock(cfRL, CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopStop(cfRL)
        }
        CFRunLoopWakeUp(cfRL)
        threadDone?.wait()
        threadDone = nil
    }

    /// 在调用线程（事件线程）的 RunLoop 上创建并挂载 tap
    private func installTap(on rl: RunLoop) -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.scrollWheel.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.otherMouseUp.rawValue)
        let moveMask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                EventTap.handle(type: type, event: event)
            },
            userInfo: nil
        ) else { return false }

        port = tap
        scroller.attach(to: rl.getCFRunLoop())
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(rl.getCFRunLoop(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        // 移动只读：只监听 tap 不阻塞事件流。建不起来不影响其他功能（只是没有实时监测）
        if let moveTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: moveMask,
            callback: { _, type, event, _ in
                EventTap.handle(type: type, event: event)
            },
            userInfo: nil
        ) {
            movePort = moveTap
            moveSource = CFMachPortCreateRunLoopSource(nil, moveTap, 0)
            CFRunLoopAddSource(rl.getCFRunLoop(), moveSource, .commonModes)
            CGEvent.tapEnable(tap: moveTap, enable: true)
        }
        return true
    }

    /// 仅在事件线程调用（stop 的拆除块 / 暂停接管时）
    private func resetState() {
        lastTimestamp = 0
        speed = 0
        scaleSysSum = 0
        scaleRawSum = 0
        remLineV = 0
        remLineH = 0
        remPxV = 0
        remPxH = 0
        scroller.cancel()
        monitorLock.lock()
        monitorSample = MonitorSample()
        scrollSample = ScrollSample()
        monitorLock.unlock()
    }

    // MARK: - 监测快照（主线程读）

    var monitor: MonitorSample {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        return monitorSample
    }

    var scrollMonitor: ScrollSample {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        return scrollSample
    }

    private func updateMonitor(_ sample: MonitorSample) {
        monitorLock.lock()
        monitorSample = sample
        monitorLock.unlock()
    }

    private func updateScrollMonitor(_ sample: ScrollSample) {
        monitorLock.lock()
        scrollSample = sample
        monitorLock.unlock()
    }

    private func settingsSnapshot() -> Settings.Snapshot {
        let now = ProcessInfo.processInfo.systemUptime
        if let cachedSettings, now - cachedSettingsUptime < 0.02 {
            return cachedSettings
        }
        let fresh = Settings.shared.snapshot
        cachedSettings = fresh
        cachedSettingsUptime = now
        return fresh
    }

    // MARK: - 事件处理（C 回调上下文，只能访问静态成员；运行在事件线程）

    private static func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let me = shared

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return handleMove(event, me)
        case .scrollWheel:
            return handleScroll(event, me)
        case .otherMouseDown:
            return handleButton(event, down: true)
        case .otherMouseUp:
            return handleButton(event, down: false)
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // 系统超时禁用时自动恢复
            Self.log.notice("event tap disabled (type \(type.rawValue)), re-enabling")
            for p in [me.port, me.movePort].compactMap({ $0 }) { CGEvent.tapEnable(tap: p, enable: true) }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: 指针移动

    private static func handleMove(_ event: CGEvent, _ me: EventTap) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let settings = me.settingsSnapshot()
        guard settings.enabled else {
            me.resetState()
            return pass
        }

        // 只看已识别的鼠标（IOHID 枚举到的鼠标设备与事件 senderID 匹配），
        // 并且要取到 macOS 加速之前的原始计数——这正是系统曲线吃的输入
        let hid = event.hidPointerInfo
        let fromMouse = hid.senderID.map { MouseDevices.shared.contains($0) } ?? false
        let recording = MoveRecorder.shared.isActive()
        guard fromMouse, let raw = hid.rawDelta, raw.dx != 0 || raw.dy != 0 else {
            // 录制时被筛掉的事件也记一行（诊断用：来源、是否识别为鼠标、有无原始计数）
            if recording {
                MoveRecorder.shared.addSkipped(event, sender: hid.senderID, fromMouse: fromMouse,
                                               hasRaw: hid.rawDelta != nil)
            }
            return pass
        }
        let dx = raw.dx, dy = raw.dy

        // macOS 加速后的增量（整数，逐事件有舍入；累计求比值得到系统实际增益）
        let sysDx = Double(event.getIntegerValueField(.mouseEventDeltaX))
        let sysDy = Double(event.getIntegerValueField(.mouseEventDeltaY))
        let magnitude = (dx * dx + dy * dy).squareRoot()
        me.scaleSysSum += (sysDx * sysDx + sysDy * sysDy).squareRoot()
        me.scaleRawSum += magnitude
        if me.scaleRawSum > 4000 { // 衰减旧样本，设置改动后能跟上
            me.scaleSysSum *= 0.5
            me.scaleRawSum *= 0.5
        }

        // 瞬时速度（counts/ms），仅用于显示手速；曲线输入是每次上报的计数，与时间无关
        let t = event.timestamp
        let prevTimestamp = me.lastTimestamp
        if prevTimestamp != 0, t > prevTimestamp {
            let dtMs = Double(t - prevTimestamp) * nsPerTick / 1_000_000
            // 静止后的第一批移动不把空档时间算进速度
            me.speed = magnitude / (dtMs > 20 ? 1 : max(dtMs, 0.1))
        } else {
            me.speed = magnitude
        }
        me.lastTimestamp = t

        // 与系统一致：曲线输入是 floor(|dx, dy|)
        let tf = settings.transferFunction
        let counts = max(magnitude.rounded(.down), 1)
        let g = tf.gain(reportCounts: counts)
        me.updateMonitor(MonitorSample(uptime: ProcessInfo.processInfo.systemUptime,
                                       speed: me.speed, reportCounts: counts,
                                       curveGain: g / max(tf.multiplier, 0.01), gain: g,
                                       systemScale: me.scaleRawSum > 0 ? me.scaleSysSum / me.scaleRawSum : 0))

        if recording {
            MoveRecorder.shared.add(event, prevTimestamp: prevTimestamp, sender: hid.senderID ?? 0,
                                    dx: dx, dy: dy, sysDx: sysDx, sysDy: sysDy, counts: counts, gain: g)
        }
        return pass
    }

    // MARK: 滚轮

    private static func handleScroll(_ event: CGEvent, _ me: EventTap) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        // 自己合成的平滑滚动事件（发在 session 层，一般不会经过这里；保险起见）
        if event.getIntegerValueField(.eventSourceUserData) == SmoothScroller.marker { return pass }

        let s = me.settingsSnapshot()
        guard s.enabled, s.scrollEnabled else {
            me.scroller.cancel()
            return pass
        }
        // 只处理滚轮的离散滚动；触控板/平滑滚动的连续事件原样放行
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 { return pass }

        if s.scrollSmooth {
            let flags = event.flags
            let held = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
            // ⌘/⌃ + 滚轮常被应用拿来缩放（含系统辅助缩放 ⌃+滚轮），关掉修饰键增强时
            // 任何修饰键都不接管：原样交给应用，只套方向反转
            let passThrough = held.contains(.maskCommand) || held.contains(.maskControl)
                || (!s.scrollModifiers && !held.isEmpty)
            if !passThrough {
                smoothScroll(event, s, held, me)
                return nil // 吞掉原离散事件，由动画逐帧发出连续滚动
            }
            if s.scrollInvert { scaleScroll(event, 1, -1, me) }
            return pass
        }

        let m = s.scrollSpeed
        guard abs(m - 1) > 0.001 || s.scrollInvert else { return pass }
        scaleScroll(event, m, s.scrollInvert ? -1 : 1, me)
        return pass
    }

    /// 平滑滚动：格数取原始值（不吃 macOS 滚轮加速），方向取系统事件（已含"自然滚动"设置）
    private static func smoothScroll(_ event: CGEvent, _ s: Settings.Snapshot,
                                     _ held: CGEventFlags, _ me: EventTap) {
        let raw = event.hidRawScroll
        var v = wheelTicks(event, raw: raw?.dy, fixed: .scrollWheelEventFixedPtDeltaAxis1,
                           line: .scrollWheelEventDeltaAxis1, point: .scrollWheelEventPointDeltaAxis1)
        var h = wheelTicks(event, raw: raw?.dx, fixed: .scrollWheelEventFixedPtDeltaAxis2,
                           line: .scrollWheelEventDeltaAxis2, point: .scrollWheelEventPointDeltaAxis2)
        guard v != 0 || h != 0 else { return }

        var step = SmoothScroller.baseStep * s.scrollSpeed
        var accelerate = s.scrollAcceleration
        var flags = event.flags
        var horizontal = false
        var precise = false
        if s.scrollModifiers {
            if held.contains(.maskShift) {
                // 与 Windows 一致：⇧ + 向下滚 = 向右。系统没替我们换轴时自己换
                if h == 0 { h = v; v = 0 }
                flags.remove(.maskShift)
                horizontal = true
            }
            if held.contains(.maskAlternate) {
                step *= SmoothScroller.preciseFactor
                accelerate = false
                flags.remove(.maskAlternate)
                precise = true
            }
        }
        if s.scrollInvert { v = -v; h = -h }

        let gain = me.scroller.feed(v: v, h: h, step: step, accelerate: accelerate,
                                    duration: s.scrollSmoothness,
                                    flags: flags, location: event.location)
        me.updateScrollMonitor(ScrollSample(uptime: ProcessInfo.processInfo.systemUptime,
                                            ticks: abs(v) + abs(h),
                                            rawInput: raw.map { $0.dx != 0 || $0.dy != 0 } ?? false,
                                            gain: gain, step: step,
                                            horizontal: horizontal, precise: precise))
    }

    /// 单轴格数（带方向）。方向：系统增量的正负；大小：IOHIDEvent 原始格数，
    /// 不超过系统自己给的行数（原始值单位异常时也不会放大），取不到时按 1 格计。
    private static func wheelTicks(_ event: CGEvent, raw: Double?, fixed: CGEventField,
                                   line: CGEventField, point: CGEventField) -> Double {
        let lines = Double(event.getIntegerValueField(line))
        var dir = event.getDoubleValueField(fixed)
        if dir == 0 { dir = lines }
        if dir == 0 { dir = Double(event.getIntegerValueField(point)) }
        guard dir != 0 else { return 0 }
        var n = 1.0
        if let raw, raw != 0 { n = min(abs(raw), max(abs(lines), 1)) }
        return dir > 0 ? n : -n
    }

    /// 关闭平滑时的旧路径：按倍率缩放系统增量（行/像素）+ 可选反转
    private static func scaleScroll(_ event: CGEvent, _ m: Double, _ sign: Double, _ me: EventTap) {
        let lineV = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let lineH = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        let pxV = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        let pxH = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))

        if lineV != 0 {
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1,
                                       value: scaled(lineV, m, sign, &me.remLineV))
        }
        if lineH != 0 {
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2,
                                       value: scaled(lineH, m, sign, &me.remLineH))
        }
        if pxV != 0 {
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1,
                                       value: scaled(pxV, m, sign, &me.remPxV))
        }
        if pxH != 0 {
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2,
                                       value: scaled(pxH, m, sign, &me.remPxH))
        }
    }

    /// 增量缩放 + 余量累加，返回可写入整数字段的新值
    private static func scaled(_ v: Double, _ m: Double, _ sign: Double, _ rem: inout Double) -> Int64 {
        rem += v * m * sign
        let out = rem.rounded(.towardZero)
        rem -= out
        return min(max(Int64(out), -10000), 10000)
    }

    // MARK: 侧键

    /// X1/X2（button number 3/4）→ ⌘[ / ⌘]（Safari/Chrome/Finder 的后退/前进）
    private static func handleButton(_ event: CGEvent, down: Bool) -> Unmanaged<CGEvent>? {
        let s = shared.settingsSnapshot()
        guard s.enabled, s.remapSideButtons else { return Unmanaged.passUnretained(event) }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        switch button {
        case 3:
            if down { postKey(virtualKey: 33) } // '['
            return nil // 吞掉原事件
        case 4:
            if down { postKey(virtualKey: 30) } // ']'
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private static func postKey(virtualKey: CGKeyCode) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let flags = CGEventFlags.maskCommand
        let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }
}
