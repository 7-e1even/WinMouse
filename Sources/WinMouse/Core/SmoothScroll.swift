import CoreGraphics
import CoreVideo
import Foundation

/// 平滑滚动：把鼠标滚轮的离散"格"换成跟随显示器刷新、逐帧发出的连续像素滚动。
///
/// 手感目标（Windows 上 Edge / Chrome 的平滑滚动）：
/// - 每格固定距离（×1 = 100pt，约等于 Windows 默认"一次滚动 3 行"），不吃 macOS 自带的滚轮加速；
/// - 每轴一个临界阻尼弹簧追目标：起步柔和加速、收尾减速，不回弹（单格时长 = 设置里的"平滑度"）；
/// - 动画进行中来了新的一格：目标往后延、当前速度保留，连续滚动是一股稳定的流而不是一顿一顿；
/// - 反向滚动立即刹车，不会先把上一段滚完；
/// - 可选加速：快速连滚时每格距离逐步放大（最多 ×4），一格一格慢慢滚时保持线性。
///
/// 线程：feed / cancel / frame 都只在事件线程执行。CVDisplayLink 回调线程只负责把 frame
/// 投递到事件线程的 RunLoop，所以状态不用加锁；DisplayLink 的启停也都在事件线程，
/// 不会出现在回调里停止自身导致的死锁。
///
/// 合成事件：连续（像素）滚动、不带手势阶段（phase / momentum 都是 0）——应用按精确增量滚动，
/// 但不会触发边缘回弹、Safari/Chrome 横滑返回等触控板手势行为。事件发到 session 层
/// （在我们的 HID 层 tap 之后），并带 userData 标记，即使绕回来也不会被再次处理。
final class SmoothScroller {
    /// 合成事件的 eventSourceUserData 标记（"WMSC"）
    static let marker: Int64 = 0x574D_5343
    /// 每格基础距离（pt），乘以设置里的滚轮速度倍率
    static let baseStep = 100.0
    /// 按住 ⌥ 精细滚动时的距离系数
    static let preciseFactor = 0.2
    /// 加速上限
    static let maxGain = 4.0

    /// 平滑度（单格动画时长，秒）的范围与默认值
    static let durationRange = 0.12...0.40
    static let defaultDuration = 0.25
    /// 动画结束后 DisplayLink 再空转一会儿，一格一格滚时不必反复启停
    private static let linger = 0.5
    /// 单轴累计目标距离上限（pt），防止自由滚轮狂转时积压
    static let maxPending = 10_000.0

    private static let hostSeconds: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    // 以下全部仅事件线程访问
    private var runLoop: CFRunLoop?
    private var link: CVDisplayLink?
    private let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = SmoothScroller.marker
        return s
    }()

    private var animating = false
    private var springV = ScrollSpring()
    private var springH = ScrollSpring()
    /// 弹簧角频率 ω（1/s），由平滑度换算
    private var omega = ScrollSpring.omega(duration: SmoothScroller.defaultDuration)
    private var lastFrame = 0.0
    private var lastActive = 0.0
    private var flags: CGEventFlags = []

    // 加速：滚动频率（格/秒）的平滑估计
    private var lastTick = 0.0
    private var lastDirection = 0
    private var rate = 0.0

    /// 绑定事件线程的 RunLoop（tap 每次启动时调用；旧的 DisplayLink 绑着旧 RunLoop，丢掉重建）
    func attach(to rl: CFRunLoop) {
        cancel()
        link = nil
        runLoop = rl
    }

    /// 喂入一格（或几格）滚轮。
    /// - Parameters:
    ///   - v: 竖直格数，带方向（正负与系统事件一致，已含"自然滚动"和反转设置）
    ///   - h: 水平格数，同上
    ///   - step: 每格距离（pt）
    ///   - accelerate: 是否按滚动频率加速
    ///   - duration: 平滑度（单格动画时长，秒）
    ///   - flags: 合成事件携带的修饰键
    ///   - location: 光标位置，用来让动画跟随所在显示器的刷新率
    /// - Returns: 本次使用的加速倍率
    @discardableResult
    func feed(v: Double, h: Double, step: Double, accelerate: Bool, duration: Double,
              flags: CGEventFlags, location: CGPoint) -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        omega = ScrollSpring.omega(duration: duration)

        // 滚动频率：同方向、间隔 < 250ms 才算连滚；首格从 0 起算，前几格加速很温和
        let direction = v != 0 ? (v > 0 ? 1 : -1) : (h > 0 ? 2 : -2)
        let ticks = abs(v) + abs(h)
        let dt = now - lastTick
        if lastTick > 0, dt > 0, dt < 0.25, direction == lastDirection {
            rate = rate * 0.6 + ticks / max(dt, 0.004) * 0.4
        } else {
            rate = 0
        }
        lastTick = now
        lastDirection = direction

        // 10 格/秒以内线性；往上每多 15 格/秒加 ×1，上限 ×4
        let gain = accelerate ? min(Self.maxGain, 1 + max(0, rate - 10) / 15) : 1
        // 新的一格只把目标往后延，速度保留；反向时弹簧内部先刹停
        springV.add(v * step * gain)
        springH.add(h * step * gain)
        self.flags = flags
        lastActive = now

        if !animating {
            animating = true
            lastFrame = 0
            startLink(near: location)
        }
        return gain
    }

    /// 立即停止并清空（设置关闭、tap 停止时）
    func cancel() {
        animating = false
        springV = ScrollSpring()
        springH = ScrollSpring()
        rate = 0
        lastTick = 0
        lastFrame = 0
        if let link, CVDisplayLinkIsRunning(link) { CVDisplayLinkStop(link) }
    }

    // MARK: - 逐帧

    private func startLink(near point: CGPoint) {
        guard let rl = runLoop else { return }
        if link == nil {
            var l: CVDisplayLink?
            guard CVDisplayLinkCreateWithActiveCGDisplays(&l) == kCVReturnSuccess, let l else { return }
            // 回调在 CoreVideo 线程：只投递到事件线程，带上本帧的目标显示时间
            CVDisplayLinkSetOutputHandler(l) { [weak self] _, _, outputTime, _, _ in
                let t = Double(outputTime.pointee.hostTime) * SmoothScroller.hostSeconds
                CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { self?.frame(at: t) }
                CFRunLoopWakeUp(rl)
                return kCVReturnSuccess
            }
            link = l
        }
        guard let link else { return }
        if !CVDisplayLinkIsRunning(link) {
            // 跟随光标所在显示器的刷新节奏（ProMotion 120Hz 与外接 60Hz 混用时不抖）
            var display: CGDirectDisplayID = 0
            var count: UInt32 = 0
            if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 {
                CVDisplayLinkSetCurrentCGDisplay(link, display)
            }
            CVDisplayLinkStart(link)
        }
    }

    private func frame(at t: Double) {
        guard animating else {
            // 空转一段时间后再停，下一格到来时不用重新启动 DisplayLink
            if let link, CVDisplayLinkIsRunning(link),
               ProcessInfo.processInfo.systemUptime - lastActive > Self.linger {
                CVDisplayLinkStop(link)
            }
            return
        }

        let dt = lastFrame > 0 ? min(max(t - lastFrame, 0.001), 0.05) : nominalPeriod()
        lastFrame = t

        var outV = springV.advance(dt: dt, omega: omega)
        var outH = springH.advance(dt: dt, omega: omega)

        let done = springV.isIdle && springH.isIdle
        if done {
            outV += springV.flush()
            outH += springH.flush()
        }
        if outV != 0 || outH != 0 { post(v: outV, h: outH) }
        if done {
            animating = false
            lastActive = ProcessInfo.processInfo.systemUptime
        }
    }

    private func nominalPeriod() -> Double {
        guard let link else { return 1.0 / 60 }
        let p = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
        guard p.timeScale > 0, p.timeValue > 0 else { return 1.0 / 60 }
        return min(max(Double(p.timeValue) / Double(p.timeScale), 0.001), 0.05)
    }

    private func post(v: Int32, h: Int32) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                              wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        e.flags = flags
        // 滚动送往光标下的窗口：用当前光标位置（动画期间光标可能移动）
        if let cursor = CGEvent(source: nil)?.location { e.location = cursor }
        e.post(tap: .cgSessionEventTap)
    }
}

/// 单轴临界阻尼弹簧：e = 离目标的剩余距离，v = 当前速度（与 e 同号表示朝目标走）。
/// 逐帧用精确解推进，任意 dt 都稳定；输出整数 pt，小数部分累到下一帧（AppKit 只认整数像素增量）。
struct ScrollSpring {
    private(set) var e = 0.0
    private(set) var v = 0.0
    private var carry = 0.0

    var isIdle: Bool { e == 0 && v == 0 }

    /// 平滑度（单格时长）→ 角频率：从静止滚一格，ω·t = 6.6 时走完 99%
    static func omega(duration: Double) -> Double {
        6.6 / min(max(duration, SmoothScroller.durationRange.lowerBound),
                  SmoothScroller.durationRange.upperBound)
    }

    /// 目标往后延 d（pt）。反向时先刹停：丢掉剩余距离和速度
    mutating func add(_ d: Double) {
        guard d != 0 else { return }
        let moving = e != 0 ? e : v
        if moving != 0, (d > 0) != (moving > 0) {
            e = 0
            v = 0
            carry = 0
        }
        e = min(max(e + d, -SmoothScroller.maxPending), SmoothScroller.maxPending)
    }

    /// 推进 dt 秒，返回本帧要发出的整数 pt
    mutating func advance(dt: Double, omega w: Double) -> Int32 {
        guard !isIdle else { return 0 }
        // e'' = -ω²e - 2ωe'，解：e(t) = (e0 + B·t)·e^(-ωt)，B = e0' + ω·e0，e0' = -v
        let e0 = e
        let de0 = -v
        let b = de0 + w * e0
        let decay = exp(-w * dt)
        var e1 = (e0 + b * dt) * decay
        var de1 = (de0 - w * b * dt) * decay
        if e0 != 0, e1 != 0, (e1 > 0) != (e0 > 0) {
            // 一帧内越过目标：夹到目标并停下，不回弹
            e1 = 0
            de1 = 0
        }
        var moved = e0 - e1
        e = e1
        v = -de1
        if abs(e) < 0.5, abs(v) < 20 {
            // 足够接近：把剩下的一点走完并结束
            moved += e
            e = 0
            v = 0
        }
        carry += moved
        let out = carry.rounded(.towardZero)
        carry -= out
        return Int32(clamping: Int64(out))
    }

    /// 结束时冲掉亚像素余量
    mutating func flush() -> Int32 {
        let out = carry.rounded()
        carry = 0
        return Int32(clamping: Int64(out))
    }
}
