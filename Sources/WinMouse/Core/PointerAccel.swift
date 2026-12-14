import Foundation
import IOKit.hidsystem

/// 把 Windows 曲线写进 macOS 自带的指针加速，光标由系统自己按这条曲线移动。
///
/// 为什么不在事件 tap 里改位移：WindowServer 在 HID 层 tap 之前就算好了光标位置，
/// 改 CGEvent 的位移字段（甚至 location）都不会让光标多走或少走一点——实测光标
/// 100% 跟随 macOS 自己的加速。真正决定光标行程的是 WindowServer 里的
/// IOHIDPointerScrollFilter（IOHIDFamily 开源），它对每个 HID 上报：
///
///     v = floor(|dx, dy|)                                  // 本次上报计数，与 Windows 一样不看时间
///     输出 = (dx, dy) × 曲线(v / (dpi/67)) × (96/67) / v
///
/// 曲线可以由客户端按设备指定（UserPointerAccelCurvesKey，参数化的"多项式 + 切线延长"），
/// NativeCurve 把 Windows 传递函数拟合成这种形式。
///
/// 行为要点（均出自 IOHIDPointerScrollFilter.cpp，并经实测）：
/// - 写入后过滤器立即重建加速器；只有一条曲线（HIDAccelIndex 0）时，
///   系统"跟踪速度"滑块不再影响速度，灵敏度完全由 WinMouse 决定。
/// - 写空数组即回到系统默认（驱动曲线 / 加速表）。
/// - 写入的进程退出后曲线并不会自动撤销，一直保留到设备重新枚举——所以暂停、退出时必须主动恢复；
///   万一崩溃，下次启动会重新接管，拔插鼠标也能复原。
/// - 系统的"简单客户端"无权写这个键，要用 Monitor 类型的事件系统客户端（私有但长期稳定的 API，
///   不需要额外权限）。
/// - "指针加速"关闭（线性缩放）或 scaling = -1 时系统根本不用曲线，接管期间临时覆盖、恢复时还原。
///
/// 仅主线程使用。
final class PointerAccel {
    static let shared = PointerAccel()

    struct Status {
        /// 事件系统客户端是否可用
        var available = true
        /// 已应用曲线的鼠标服务数
        var applied = 0
        /// 写入失败的服务数
        var failed = 0
        /// 拟合误差（常用手速范围内的最大相对误差）
        var maxError = 0.0
        /// 临时覆盖了系统的"关闭指针加速"
        var overrodeSystem = false
    }

    private(set) var status = Status()

    private static let curvesKey = "UserPointerAccelCurvesKey" as CFString
    private static let linearKey = "HIDUseLinearScalingMouseAcceleration"
    private static let typeKey = "HIDPointerAccelerationType"
    private static let resolutionKey = "HIDPointerResolution" as CFString
    /// 接管期间 scaling = -1 时临时写入的值（系统默认跟踪速度；单曲线下它不影响速度，只需 ≥ 0）
    private static let defaultScaling = 45056 // 0.6875 的 16.16 定点

    private let client: IOHIDEventSystemClient?
    /// registryID → 已写入的曲线
    private var applied: [UInt64: NativeCurve] = [:]
    /// registryID → 被临时覆盖的系统属性原值（恢复用）
    private var saved: [UInt64: [String: Any]] = [:]
    private var fitCache: [String: NativeCurve] = [:]
    private var syncScheduled = false
    private var defaultsObserver: NSObjectProtocol?

    private init() {
        typealias CreateWithType = @convention(c) (CFAllocator?, Int32, CFDictionary?)
            -> Unmanaged<IOHIDEventSystemClient>?
        let handle = dlopen(nil, RTLD_NOW)
        if let sym = dlsym(handle, "IOHIDEventSystemClientCreateWithType") {
            let create = unsafeBitCast(sym, to: CreateWithType.self)
            client = create(kCFAllocatorDefault, 1, nil)?.takeRetainedValue() // kIOHIDEventSystemClientTypeMonitor
        } else {
            client = nil
        }
    }

    /// 开始跟随设置变化（主线程调用一次）
    func start() {
        guard defaultsObserver == nil else { return }
        // 设置都在 UserDefaults 里：任何一项变了都排一次同步（去抖；同步本身幂等、只在曲线变化时写入）
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.setNeedsSync()
        }
        sync()
    }

    /// 合并短时间内的多次变化（拖动灵敏度滑块时每帧都会触发）
    func setNeedsSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.sync()
        }
    }

    /// 让所有已识别鼠标的系统曲线与当前设置一致：启用时写入 Windows 曲线，暂停时恢复系统默认
    func sync() {
        syncScheduled = false
        guard let client else {
            status = Status(available: false)
            return
        }
        let s = Settings.shared
        let tf = s.transferFunction
        var st = Status()
        var present = Set<UInt64>()

        for service in services(client) {
            guard let id = Self.registryID(service), MouseDevices.shared.contains(id) else { continue }
            present.insert(id)

            guard s.enabled else {
                if applied[id] != nil || saved[id] != nil { restore(service, id) }
                continue
            }
            if overrideSystem(service, id) { st.overrodeSystem = true }
            let curve = fit(tf, resolution: Self.resolution(service))
            if applied[id] != curve {
                guard IOHIDServiceClientSetProperty(service, Self.curvesKey, [curve.dictionary] as CFArray) else {
                    st.failed += 1
                    continue
                }
                applied[id] = curve
            }
            st.applied += 1
            st.maxError = max(st.maxError, curve.maxError)
        }
        // 已拔掉的设备：系统里的曲线随服务一起消失，无需恢复
        applied = applied.filter { present.contains($0.key) }
        saved = saved.filter { present.contains($0.key) }
        status = st
    }

    /// 恢复所有鼠标的系统默认加速（退出、暂停时）
    func restoreAll() {
        guard let client, !(applied.isEmpty && saved.isEmpty) else { return }
        for service in services(client) {
            guard let id = Self.registryID(service), applied[id] != nil || saved[id] != nil else { continue }
            restore(service, id)
        }
        applied = [:]
        saved = [:]
        status.applied = 0
    }

    // MARK: - 内部

    private func services(_ client: IOHIDEventSystemClient) -> [IOHIDServiceClient] {
        (IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient]) ?? []
    }

    private func restore(_ service: IOHIDServiceClient, _ id: UInt64) {
        _ = IOHIDServiceClientSetProperty(service, Self.curvesKey, [] as CFArray)
        for (key, value) in saved[id] ?? [:] {
            _ = IOHIDServiceClientSetProperty(service, key as CFString, value as CFTypeRef)
        }
        applied[id] = nil
        saved[id] = nil
    }

    /// 系统不用曲线的两种设置：关闭"指针加速"（线性缩放）、scaling = -1（完全不加速）。
    /// 接管期间临时改掉，原值记下来恢复时还原；用户期间又改了系统设置，则以最新值为准。
    /// - Returns: 本次是否处于覆盖状态
    private func overrideSystem(_ service: IOHIDServiceClient, _ id: UInt64) -> Bool {
        var overrode = false
        if let linear = IOHIDServiceClientCopyProperty(service, Self.linearKey as CFString) as? NSNumber,
           linear.intValue != 0 {
            saved[id, default: [:]][Self.linearKey] = linear
            _ = IOHIDServiceClientSetProperty(service, Self.linearKey as CFString, NSNumber(value: 0))
        }
        // 速度值存在"加速类型"指向的键里（鼠标为 HIDMouseAcceleration）
        let scalingKey = (IOHIDServiceClientCopyProperty(service, Self.typeKey as CFString) as? String)
            ?? "HIDMouseAcceleration"
        if let scaling = IOHIDServiceClientCopyProperty(service, scalingKey as CFString) as? NSNumber,
           scaling.intValue < 0 {
            saved[id, default: [:]][scalingKey] = scaling
            _ = IOHIDServiceClientSetProperty(service, scalingKey as CFString,
                                              NSNumber(value: Self.defaultScaling))
        }
        if saved[id] != nil { overrode = true }
        return overrode
    }

    private func fit(_ tf: TransferFunction, resolution: Double) -> NativeCurve {
        let key = "\(tf.mode.rawValue)|\(tf.multiplier)|\(tf.dpiCompensation)|\(tf.dpi)|\(resolution)"
        if let c = fitCache[key] { return c }
        let c = NativeCurve.fit(tf, resolution: resolution)
        if fitCache.count > 64 { fitCache.removeAll() }
        fitCache[key] = c
        return c
    }

    private static func registryID(_ service: IOHIDServiceClient) -> UInt64? {
        (IOHIDServiceClientGetRegistryID(service) as? NSNumber)?.uint64Value
    }

    /// 设备分辨率（dpi，16.16 定点）；未声明时系统按 400 计算
    private static func resolution(_ service: IOHIDServiceClient) -> Double {
        if let v = IOHIDServiceClientCopyProperty(service, resolutionKey) as? NSNumber, v.intValue > 0 {
            return v.doubleValue / 65536
        }
        return 400
    }
}
