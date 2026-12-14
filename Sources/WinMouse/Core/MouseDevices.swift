import CoreGraphics
import Foundation
import IOKit
import IOKit.hid

// CGEvent.h 未公开这两个符号，但系统库中一直存在（LinearMouse 同款用法）：
// 取事件的底层 IOHIDEvent，读出产生该事件的设备 registryID（senderID）。
@_silgen_name("CGEventCopyIOHIDEvent")
private func _copyIOHIDEvent(_ event: CGEvent) -> UnsafeMutableRawPointer?

@_silgen_name("IOHIDEventGetSenderID")
private func _senderID(_ ioHidEvent: UnsafeMutableRawPointer?) -> UInt64

@_silgen_name("CFRelease")
private func _cfRelease(_ cf: UnsafeMutableRawPointer?)

// 读取 IOHIDEvent 字段（IOKit 导出、头文件未公开；签名见 IOHIDFamily 开源代码）
@_silgen_name("IOHIDEventGetType")
private func _eventType(_ ioHidEvent: UnsafeMutableRawPointer) -> UInt32

@_silgen_name("IOHIDEventGetEventFlags")
private func _eventFlags(_ ioHidEvent: UnsafeMutableRawPointer) -> UInt32

@_silgen_name("IOHIDEventIsAbsolute")
private func _isAbsolute(_ ioHidEvent: UnsafeMutableRawPointer) -> UInt8

@_silgen_name("IOHIDEventGetFloatValue")
private func _floatValue(_ ioHidEvent: UnsafeMutableRawPointer, _ field: UInt32) -> Double

/// 返回 CFArrayRef（Get 语义，不转移所有权），无子事件时为 NULL
@_silgen_name("IOHIDEventGetChildren")
private func _children(_ ioHidEvent: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?

private let kPointerEventType: UInt32 = 17                     // kIOHIDEventTypePointer
private let kPointerFieldX: UInt32 = kPointerEventType << 16    // kIOHIDEventFieldPointerX
private let kPointerFieldY: UInt32 = kPointerFieldX | 1         // kIOHIDEventFieldPointerY
private let kScrollEventType: UInt32 = 6                       // kIOHIDEventTypeScroll
private let kScrollFieldX: UInt32 = kScrollEventType << 16      // kIOHIDEventFieldScrollX（水平）
private let kScrollFieldY: UInt32 = kScrollFieldX | 1           // kIOHIDEventFieldScrollY（竖直）
private let kAcceleratedFlag: UInt32 = 0x0001_0000             // kIOHIDAccelerated

/// 事件底层 IOHIDEvent 里与指针相关的信息
struct HIDPointerInfo {
    /// 产生本事件的 HID 设备 registryID；合成事件（无来源设备）为 nil
    var senderID: UInt64?
    /// 本次 HID 上报的原始计数（macOS 加速/跟踪速度缩放之前）；取不到时为 nil
    var rawDelta: (dx: Double, dy: Double)?
}

extension CGEvent {
    /// 一次拷贝 IOHIDEvent，同时取出来源设备与原始计数（每个移动事件只付一次开销）
    var hidPointerInfo: HIDPointerInfo {
        guard let io = _copyIOHIDEvent(self) else { return HIDPointerInfo() }
        defer { _cfRelease(io) }
        let id = _senderID(io)
        return HIDPointerInfo(senderID: id == 0 ? nil : id,
                              rawDelta: rawDelta(io, type: kPointerEventType,
                                                 fieldX: kPointerFieldX, fieldY: kPointerFieldY, depth: 0))
    }

    /// 滚轮事件的原始格数（macOS 滚轮加速之前）；dx = 水平，dy = 竖直。取不到时为 nil。
    /// 方向未必含"自然滚动"设置，只用其大小，方向以 CGEvent 自身增量为准。
    var hidRawScroll: (dx: Double, dy: Double)? {
        guard let io = _copyIOHIDEvent(self) else { return nil }
        defer { _cfRelease(io) }
        return rawDelta(io, type: kScrollEventType, fieldX: kScrollFieldX, fieldY: kScrollFieldY, depth: 0)
    }
}

/// 在事件树里找第一个"未加速"的指定类型相对事件（指针 / 滚轮），返回它的 X/Y。
///
/// macOS 的 IOHIDPointerScrollFilter 不改原事件：它把加速（含"跟踪速度"线性缩放）后的
/// 结果拷贝成带 kIOHIDAccelerated 标记的子事件追加上去，原事件的 X/Y 仍是设备上报的
/// 原始计数——正是 Windows 曲线要吃的输入。绝对坐标事件（绘图板）不是位移，跳过。
private func rawDelta(_ e: UnsafeMutableRawPointer, type: UInt32, fieldX: UInt32, fieldY: UInt32,
                      depth: Int) -> (dx: Double, dy: Double)? {
    if _eventType(e) == type,
       _eventFlags(e) & kAcceleratedFlag == 0,
       _isAbsolute(e) == 0 {
        return (_floatValue(e, fieldX), _floatValue(e, fieldY))
    }
    guard depth < 4, let ref = _children(e) else { return nil }
    let children = Unmanaged<CFArray>.fromOpaque(ref).takeUnretainedValue()
    for i in 0..<CFArrayGetCount(children) {
        guard let child = CFArrayGetValueAtIndex(children, i) else { continue }
        if let d = rawDelta(UnsafeMutableRawPointer(mutating: child), type: type,
                            fieldX: fieldX, fieldY: fieldY, depth: depth + 1) {
            return d
        }
    }
    return nil
}

/// 枚举本机"真鼠标"（IOHID GenericDesktop/Mouse），供事件 tap 按设备来源过滤。
/// 内置触控板走私有 usage（vendor-defined），不在集合内——其移动事件原样放行；
/// 蓝牙/2.4G 接收器鼠标按标准鼠标 usage 枚举，正常接管。
///
/// 注：不依赖 IOHIDManagerRegisterInputValueCallback 检测回报率；该回调在无输入监控
/// 权限时可能收不到事件，实际回报率由 HID 事件时间戳自动估计或由用户手动指定。
final class MouseDevices {
    static let shared = MouseDevices()
    private init() {}

    private var manager: IOHIDManager?
    private let lock = NSLock()
    /// 鼠标设备（IOHIDDevice 服务）的 registryID
    private var registryIDs: Set<UInt64> = []
    /// 事件 senderID → 是否来自某只鼠标（缓存；设备增减时清空）
    private var verdicts: [UInt64: Bool] = [:]

    /// 鼠标增减后回调（主线程）
    var onChange: (() -> Void)?

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, 0) // kIOHIDManagerOptionNone

        // UsagePage=1 (GenericDesktop) / Usage=2 (Mouse)
        let match: [String: Any] = [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 2]
        IOHIDManagerSetDeviceMatching(m, match as CFDictionary)

        let cb: IOHIDDeviceCallback = { _, result, _, _ in
            guard result == kIOReturnSuccess else { return }
            MouseDevices.shared.refresh()
        }
        IOHIDManagerRegisterDeviceMatchingCallback(m, cb, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(m, cb, nil)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, 0)

        manager = m
        refresh()
    }

    private func refresh() {
        guard let m = manager else { return }
        var ids = Set<UInt64>()
        if let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> {
            for d in devices {
                // 内置触控板会额外暴露一个 (1,2) 兼容鼠标服务，按 Built-In 属性排除
                let builtIn = (IOHIDDeviceGetProperty(d, "Built-In" as CFString) as? Bool) ?? false
                guard !builtIn else { continue }
                // senderID 对应 HID 设备内核服务的注册表条目 ID
                let service = IOHIDDeviceGetService(d)
                var id: UInt64 = 0
                if service != 0, IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS {
                    ids.insert(id)
                }
            }
        }
        lock.lock()
        registryIDs = ids
        verdicts = [:]
        lock.unlock()
        onChange?()
    }

    /// 事件的 senderID 是否来自已识别的鼠标。
    ///
    /// senderID 是"发出事件的服务"的 registryID，不一定是设备本身：DriverKit 鼠标（如 USB 游戏鼠标）
    /// 的事件由设备下两层的 AppleUserHIDEventService 发出（设备 → IOHIDInterface → EventService），
    /// 直接比对设备 ID 永远对不上，鼠标会被当成非鼠标放行、曲线完全不生效。
    /// 所以沿 IOService 树往上找父节点，碰到已识别的鼠标设备即算；结果按 senderID 缓存，
    /// 每个来源只在首个事件付一次查询开销。
    func contains(_ id: UInt64) -> Bool {
        lock.lock()
        if let v = verdicts[id] {
            lock.unlock()
            return v
        }
        let devices = registryIDs
        lock.unlock()

        let v = Self.belongs(id, toAnyOf: devices)
        lock.lock()
        if registryIDs == devices { verdicts[id] = v } // 期间设备集合变了就不缓存旧结论
        lock.unlock()
        return v
    }

    private static func belongs(_ id: UInt64, toAnyOf devices: Set<UInt64>) -> Bool {
        if devices.contains(id) { return true }
        guard !devices.isEmpty, let match = IORegistryEntryIDMatching(id) else { return false }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, match) // 会消耗 match
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        for _ in 0..<6 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else {
                return false
            }
            IOObjectRelease(entry)
            entry = parent
            var pid: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(entry, &pid) == KERN_SUCCESS, devices.contains(pid) {
                return true
            }
        }
        return false
    }

    /// 当前枚举到的鼠标设备数（调试用）
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return registryIDs.count
    }
}
