import Foundation

/// 把 Windows 传递函数拟合成 macOS 自带指针加速能直接执行的"参数曲线"。
///
/// macOS 的 IOHIDPointerScrollFilter（IOHIDFamily 开源代码，IOHIDAcceleration.cpp /
/// IOHIDAccelerationAlgorithm.cpp）对每个鼠标事件：
///
///     v     = floor(|dx, dy|)                     // 本事件的计数，与 Windows 一样按"每次上报"
///     s     = v / (分辨率dpi / 67)
///     P(s)  = c1·s + c2·s² + c3·s³ + c4·s⁴         (s ≤ T)
///           = P(T) + P'(T)·(s − T)                 (s > T，切线延长)
///     输出  = (dx, dy) × (96/67)·P(s) / v
///
/// 曲线参数以 16.16 定点数存放：GainLinear = c1、GainParabolic = √c2、GainCubic = ∛c3、
/// GainQuartic = ⁴√c4、TangentSpeedLinear = T。
///
/// Windows 一侧（见 TransferFunction）：每次上报 v 计数输出 v × gain(v)，
/// 曲线模式下是凸的折线、最后一段起是直线——正好对应"多项式 + 切线延长"。
struct NativeCurve: Equatable {
    var gainLinear: Double = 0
    var gainParabolic: Double = 0
    var gainCubic: Double = 0
    var gainQuartic: Double = 0
    var tangentSpeedLinear: Double = 0

    /// 拟合在常用手速（每报 1–120 计数）上的最大相对增益误差
    var maxError: Double = 0

    static let frameRate = 67.0
    static let cursorScale = 96.0 / 67.0

    // MARK: 写给系统的参数（UserPointerAccelCurvesKey 数组里的一条）

    var dictionary: [String: Any] {
        [
            "HIDAccelIndex": 0,
            "HIDAccelGainLinear": Self.fixed(gainLinear),
            "HIDAccelGainParabolic": Self.fixed(gainParabolic),
            "HIDAccelGainCubic": Self.fixed(gainCubic),
            "HIDAccelGainQuartic": Self.fixed(gainQuartic),
            "HIDAccelTangentSpeedLinear": Self.fixed(tangentSpeedLinear),
            "HIDAccelTangentSpeedParabolicRoot": 0,
        ]
    }

    private static func fixed(_ v: Double) -> Int64 { Int64((v * 65536).rounded()) }
    private static func unfixed(_ v: Double) -> Double { Double(fixed(v)) / 65536 }

    /// 按系统实际执行的精度（定点量化后的参数）
    private var quantized: NativeCurve {
        NativeCurve(gainLinear: Self.unfixed(gainLinear), gainParabolic: Self.unfixed(gainParabolic),
                    gainCubic: Self.unfixed(gainCubic), gainQuartic: Self.unfixed(gainQuartic),
                    tangentSpeedLinear: Self.unfixed(tangentSpeedLinear))
    }

    // MARK: 模拟系统计算

    private func poly(_ s: Double) -> Double {
        gainLinear * s + pow(gainParabolic * s, 2) + pow(gainCubic * s, 3) + pow(gainQuartic * s, 4)
    }

    private func slope(_ s: Double) -> Double {
        gainLinear + 2 * s * pow(gainParabolic, 2) + 3 * s * s * pow(gainCubic, 3)
            + 4 * s * s * s * pow(gainQuartic, 4)
    }

    /// 与 IOHIDParametricAcceleration::multiplier 相同（不含 floor）
    private func accelerated(_ s: Double) -> Double {
        let t = tangentSpeedLinear
        let p = (t == 0 || s <= t) ? poly(s) : poly(t) + slope(t) * (s - t)
        return p * Self.cursorScale
    }

    /// 系统对一个 magnitude 计数的事件实际施加的增益（含 floor 与定点量化）
    func systemGain(counts magnitude: Double, resolution: Double) -> Double {
        let q = quantized
        let v = max(floor(magnitude), 1.0 / 65536)
        return q.accelerated(v / (resolution / Self.frameRate)) / v
    }

    // MARK: 拟合

    /// - Parameters:
    ///   - tf: 目标传递函数（含灵敏度、DPI 锚定、模式）
    ///   - resolution: 设备的 HIDPointerResolution（dpi，缺省 400）
    static func fit(_ tf: TransferFunction, resolution: Double) -> NativeCurve {
        let ds = resolution / frameRate
        // 目标：每次上报 v 计数时，P(s) 应取的值
        func target(_ v: Double) -> Double { v * tf.gain(reportCounts: v) / cursorScale }

        if tf.mode == .linear {
            var c = NativeCurve(gainLinear: tf.multiplier * ds / cursorScale)
            c.maxError = c.error(tf, resolution: resolution)
            return c
        }

        var best: NativeCurve?
        // 切点候选：每报 6–60 计数。切点之后是直线，Windows 曲线末段本身就是直线
        for vT in stride(from: 6.0, through: 60.0, by: 0.5) {
            let T = vT / ds
            let yT = target(vT)
            let h = 0.25
            let mT = (target(vT + h) - yT) / (h / ds) // 切点右侧斜率（s 域）
            for c in candidates(T: T, yT: yT, mT: mT, ds: ds, upTo: vT, target: target) {
                guard c.isMonotonic else { continue }
                var curve = c
                curve.maxError = curve.error(tf, resolution: resolution)
                if best == nil || curve.score(tf, resolution) < best!.score(tf, resolution) {
                    best = curve
                }
            }
        }
        return best ?? NativeCurve(gainLinear: tf.gain(reportCounts: 1) * ds / cursorScale)
    }

    /// 给定切点 (T, yT, mT)：c1、c2 由切点条件定，c3、c4 做加权最小二乘（相对误差）
    private static func candidates(T: Double, yT: Double, mT: Double, ds: Double, upTo vT: Double,
                                   target: (Double) -> Double) -> [NativeCurve] {
        // P(T) = yT, P'(T) = mT 解出 c1、c2：
        //   c1 = (2·r1 − T·r2)/T,  c2 = (T·r2 − r1)/T²,  r1 = yT − c3T³ − c4T⁴,  r2 = mT − 3c3T² − 4c4T³
        func c12(_ c3: Double, _ c4: Double) -> (Double, Double) {
            let r1 = yT - c3 * pow(T, 3) - c4 * pow(T, 4)
            let r2 = mT - 3 * c3 * T * T - 4 * c4 * pow(T, 3)
            return ((2 * r1 - T * r2) / T, (T * r2 - r1) / (T * T))
        }
        // P(s) = a(s) + b3(s)·c3 + b4(s)·c4（对 c3、c4 线性）
        func basis(_ s: Double) -> (Double, Double, Double) {
            let (a1, a2) = c12(0, 0)
            let (p1, p2) = c12(1, 0)
            let (q1, q2) = c12(0, 1)
            let a = a1 * s + a2 * s * s
            let b3 = (p1 - a1) * s + (p2 - a2) * s * s + s * s * s
            let b4 = (q1 - a1) * s + (q2 - a2) * s * s + pow(s, 4)
            return (a, b3, b4)
        }
        var rows: [(a: Double, b3: Double, b4: Double, y: Double)] = []
        var v = 1.0
        while v <= vT {
            let s = v / ds
            let (a, b3, b4) = basis(s)
            rows.append((a, b3, b4, target(v)))
            v += 1
        }
        // 最小化 Σ ((a + b3c3 + b4c4)/y − 1)²
        func solve2() -> (Double, Double)? {
            var m11 = 0.0, m12 = 0.0, m22 = 0.0, r1 = 0.0, r2 = 0.0
            for r in rows {
                let x3 = r.b3 / r.y, x4 = r.b4 / r.y, e = 1 - r.a / r.y
                m11 += x3 * x3; m12 += x3 * x4; m22 += x4 * x4
                r1 += x3 * e; r2 += x4 * e
            }
            let det = m11 * m22 - m12 * m12
            guard abs(det) > 1e-18 else { return nil }
            return ((r1 * m22 - r2 * m12) / det, (m11 * r2 - m12 * r1) / det)
        }
        func solve1() -> Double? { // c4 = 0
            var m = 0.0, r = 0.0
            for row in rows {
                let x = row.b3 / row.y
                m += x * x; r += x * (1 - row.a / row.y)
            }
            return m > 1e-18 ? r / m : nil
        }
        func make(_ c3: Double, _ c4: Double) -> NativeCurve? {
            let (c1, c2) = c12(c3, c4)
            // GainParabolic、GainQuartic 以平方/四次方进入公式，只能表示非负系数
            guard c1 > 0, c2 >= -1e-12, c4 >= -1e-12 else { return nil }
            return NativeCurve(gainLinear: c1, gainParabolic: max(c2, 0).squareRoot(),
                               gainCubic: c3 >= 0 ? cbrt(c3) : -cbrt(-c3),
                               gainQuartic: pow(max(c4, 0), 0.25), tangentSpeedLinear: T)
        }
        var out: [NativeCurve] = []
        if let (c3, c4) = solve2(), let c = make(c3, c4) { out.append(c) }
        if let c3 = solve1(), let c = make(c3, 0) { out.append(c) }
        // c2 = 0 边界：由 c2(c3, 0) = 0 解出 c3
        let (_, c2a) = c12(0, 0), (_, c2b) = c12(1, 0)
        if c2b != c2a, let c = make(-c2a / (c2b - c2a), 0) { out.append(c) }
        return out
    }

    private var isMonotonic: Bool {
        let t = tangentSpeedLinear
        guard t > 0 else { return gainLinear > 0 }
        var s = 0.0
        while s <= t {
            if slope(s) <= 0 { return false }
            s += t / 64
        }
        return true
    }

    /// 常用手速（每报 1–120 计数）上的最大相对增益误差
    func error(_ tf: TransferFunction, resolution: Double) -> Double {
        var worst = 0.0
        for v in 1...120 {
            let want = tf.gain(reportCounts: Double(v))
            worst = max(worst, abs(systemGain(counts: Double(v), resolution: resolution) / want - 1))
        }
        return worst
    }

    /// 选型分数：常用段（1–40 计数）平均误差为主，兼顾最坏情况
    private func score(_ tf: TransferFunction, _ resolution: Double) -> Double {
        var sum = 0.0
        for v in 1...40 {
            let e = systemGain(counts: Double(v), resolution: resolution) / tf.gain(reportCounts: Double(v)) - 1
            sum += e * e
        }
        return (sum / 40).squareRoot() + 0.3 * maxError
    }
}
