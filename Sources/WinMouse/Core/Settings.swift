import Foundation

/// 全局设置，UserDefaults 持久化。
/// UserDefaults 本身线程安全：UI 在主线程读写，事件 tap 在专用事件线程读取，无需额外加锁。
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard
    private init() {}

    struct Snapshot {
        let enabled: Bool
        let transferFunction: TransferFunction
        let scrollEnabled: Bool
        let scrollSpeed: Double
        let scrollInvert: Bool
        let scrollSmooth: Bool
        let scrollSmoothness: Double
        let scrollAcceleration: Bool
        let scrollModifiers: Bool
        let remapSideButtons: Bool
    }

    var snapshot: Snapshot {
        Snapshot(enabled: enabled, transferFunction: transferFunction,
                 scrollEnabled: scrollEnabled, scrollSpeed: scrollSpeed,
                 scrollInvert: scrollInvert, scrollSmooth: scrollSmooth,
                 scrollSmoothness: scrollSmoothness, scrollAcceleration: scrollAcceleration, scrollModifiers: scrollModifiers,
                 remapSideButtons: remapSideButtons)
    }

    /// UserDefaults 键名集中定义（改名会丢失已保存的设置，勿动）
    private enum Key {
        static let enabled = "winmouse.enabled"
        static let mode = "winmouse.mode"
        static let multiplier = "winmouse.multiplier"
        static let dpi = "winmouse.dpi"
        static let dpiCompensation = "winmouse.dpi.compensation"
        static let scrollEnabled = "winmouse.scroll.enabled"
        static let scrollSpeed = "winmouse.scroll.speed"
        static let scrollInvert = "winmouse.scroll.invert"
        static let scrollSmooth = "winmouse.scroll.smooth"
        static let scrollSmoothness = "winmouse.scroll.smoothness"
        static let scrollAcceleration = "winmouse.scroll.accel"
        static let scrollModifiers = "winmouse.scroll.modifiers"
        static let sideButtons = "winmouse.sidebuttons"
    }

    // MARK: 指针移动

    /// 总开关：关闭时恢复 macOS 自带加速，滚轮与侧键也一并停用
    var enabled: Bool {
        get { d.object(forKey: Key.enabled) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.enabled) }
    }

    var mode: TransferFunction.Mode {
        get { TransferFunction.Mode(rawValue: d.string(forKey: Key.mode) ?? "") ?? .windowsCurve }
        set { d.set(newValue.rawValue, forKey: Key.mode) }
    }

    var multiplier: Double {
        get {
            let v = d.double(forKey: Key.multiplier)
            return v > 0 ? v : 1.0
        }
        set { d.set(min(max(newValue, 0.2), 8.0), forKey: Key.multiplier) }
    }

    var dpi: Double {
        get {
            let v = d.double(forKey: Key.dpi)
            return v >= 100 ? v : 800.0
        }
        set { d.set(newValue, forKey: Key.dpi) }
    }

    /// 曲线速度轴锚定 400dpi 基准（默认关闭 = Windows 原生行为：不识别鼠标 DPI）
    var dpiCompensation: Bool {
        get { d.bool(forKey: Key.dpiCompensation) }
        set { d.set(newValue, forKey: Key.dpiCompensation) }
    }

    var transferFunction: TransferFunction {
        TransferFunction(mode: mode, multiplier: multiplier, dpi: dpi, dpiCompensation: dpiCompensation)
    }

    // MARK: 滚轮

    var scrollEnabled: Bool {
        get { d.object(forKey: Key.scrollEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.scrollEnabled) }
    }

    /// 滚轮速度倍率（0.25×–8×）。平滑滚动时 ×1 = 每格 100pt；关闭平滑时为 macOS 自带滚动的倍率
    var scrollSpeed: Double {
        get {
            let v = d.double(forKey: Key.scrollSpeed)
            return v > 0 ? v : 1.0
        }
        set { d.set(min(max(newValue, 0.25), 8.0), forKey: Key.scrollSpeed) }
    }

    /// 反转滚轮方向（只影响鼠标滚轮，触控板不受影响）
    var scrollInvert: Bool {
        get { d.bool(forKey: Key.scrollInvert) }
        set { d.set(newValue, forKey: Key.scrollInvert) }
    }

    /// 平滑滚动：每格固定距离 + 逐帧动画（替代 macOS 自带的滚轮加速）
    var scrollSmooth: Bool {
        get { d.object(forKey: Key.scrollSmooth) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.scrollSmooth) }
    }

    /// 平滑度：单格动画时长（秒，0.12–0.40）。越长越顺滑，跟手越慢
    var scrollSmoothness: Double {
        get {
            let v = d.double(forKey: Key.scrollSmoothness)
            return SmoothScroller.durationRange.contains(v) ? v : SmoothScroller.defaultDuration
        }
        set {
            let r = SmoothScroller.durationRange
            d.set(min(max(newValue, r.lowerBound), r.upperBound), forKey: Key.scrollSmoothness)
        }
    }

    /// 平滑滚动时，快速连滚按频率加速
    var scrollAcceleration: Bool {
        get { d.object(forKey: Key.scrollAcceleration) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.scrollAcceleration) }
    }

    /// 平滑滚动时的修饰键：⇧ 横向、⌥ 精细（⌘/⌃ 始终原样放行）
    var scrollModifiers: Bool {
        get { d.object(forKey: Key.scrollModifiers) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.scrollModifiers) }
    }

    // MARK: 侧键

    /// X1/X2 → 前进/后退
    var remapSideButtons: Bool {
        get { d.object(forKey: Key.sideButtons) as? Bool ?? true }
        set { d.set(newValue, forKey: Key.sideButtons) }
    }
}
