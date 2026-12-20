import SwiftUI
import Observation
import VocalDSP

// 【F 负责】频响曲线用到的坐标换算、响应计算、频段配色、频谱平滑等纯逻辑。

// MARK: - 坐标轴

enum EQAxis {
    static let minHz: Double = 20
    static let maxHz: Double = 20000
    /// 纵轴 ±18 dB
    static let maxDb: Double = 18
    /// 频谱背景的 dB 范围（底 → 顶）
    static let spectrumFloorDb: Double = -90
    static let spectrumTopDb: Double = 0

    /// 带文字的频率刻度
    static let labeledTicks: [Double] = [50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]
    /// 所有竖网格线（1-2-5 之外的细线也画，更像专业 EQ）
    static let gridTicks: [Double] = [
        20, 30, 40, 50, 60, 70, 80, 90,
        100, 200, 300, 400, 500, 600, 700, 800, 900,
        1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000,
        10000, 20000,
    ]
    static let majorTicks: Set<Double> = [100, 1000, 10000]

    static func tickLabel(_ hz: Double) -> String {
        hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
    }

    /// 频段区域说明（画在图上方，给不熟悉频率的人一个直觉）
    static let regions: [(lo: Double, hi: Double, name: String)] = [
        (20, 120, "低沉"),
        (120, 500, "厚度 · 温暖"),
        (500, 1500, "闷 · 鼻音"),
        (1500, 5000, "清晰 · 刺耳"),
        (5000, 9000, "齿音"),
        (9000, 20000, "空气感"),
    ]
}

/// 绘图区几何：频率 ↔ x，dB ↔ y
struct EQPlotGeometry: Equatable {
    var rect: CGRect

    private static let logSpan = log(EQAxis.maxHz / EQAxis.minHz)

    func x(_ hz: Double) -> CGFloat {
        let f = min(max(hz, EQAxis.minHz * 0.5), EQAxis.maxHz * 2)
        return rect.minX + rect.width * CGFloat(log(f / EQAxis.minHz) / Self.logSpan)
    }

    func frequency(atX x: CGFloat) -> Double {
        let n = Double((x - rect.minX) / max(rect.width, 1))
        return EQAxis.minHz * exp(n * Self.logSpan)
    }

    func y(_ db: Double) -> CGFloat {
        let d = min(max(db, -EQAxis.maxDb * 1.6), EQAxis.maxDb * 1.6)
        return rect.midY - rect.height / 2 * CGFloat(d / EQAxis.maxDb)
    }

    func gain(atY y: CGFloat) -> Double {
        Double((rect.midY - y) / max(rect.height / 2, 1)) * EQAxis.maxDb
    }

    /// 频谱 dB → y（-90 在底，0 在顶）
    func spectrumY(_ db: Double) -> CGFloat {
        let n = (db - EQAxis.spectrumFloorDb) / (EQAxis.spectrumTopDb - EQAxis.spectrumFloorDb)
        return rect.maxY - rect.height * CGFloat(min(max(n, 0), 1))
    }
}

// MARK: - 响应计算

enum EQResponse {
    /// 对数均匀分布的频率点
    static func logFrequencies(count: Int, minHz: Double = EQAxis.minHz, maxHz: Double = EQAxis.maxHz) -> [Double] {
        guard count > 1 else { return [minHz] }
        let r = log(maxHz / minHz)
        return (0..<count).map { minHz * exp(r * Double($0) / Double(count - 1)) }
    }

    /// 人声通道低切（24 dB/oct = 两级二阶高通级联，四阶巴特沃斯）的响应
    static let lowCutStageQs: [Double] = [0.541_196_100_146_197, 1.306_562_964_876_376_5]

    static func lowCutDb(frequency: Double, at freqs: [Double], sampleRate: Double) -> [Double] {
        let stages = lowCutStageQs.map { BiquadCoefficients.highPass(frequency: frequency, q: $0, sampleRate: sampleRate) }
        return freqs.map { f in
            var sum = 0.0
            for s in stages { sum += s.magnitudeDb(at: f, sampleRate: sampleRate) }
            return sum.isFinite ? sum : -120
        }
    }

    /// 人声通道“音色”部分的总响应 = 低切（若开）+ EQ（若开）
    static func totalDb(vocal: VocalChainSettings, at freqs: [Double], sampleRate: Double) -> [Double] {
        var out = [Double](repeating: 0, count: freqs.count)
        if vocal.eq.enabled {
            let eq = vocal.eq.responseDb(at: freqs, sampleRate: sampleRate)
            for i in 0..<min(out.count, eq.count) where eq[i].isFinite { out[i] += eq[i] }
        }
        if vocal.highPassEnabled {
            let hp = lowCutDb(frequency: vocal.highPassHz, at: freqs, sampleRate: sampleRate)
            for i in 0..<min(out.count, hp.count) { out[i] += hp[i] }
        }
        return out
    }
}

// MARK: - 频段配色（检查器的圆点和曲线节点用同一套）

enum EQPalette {
    private static let colors: [Color] = [
        Color(red: 0.95, green: 0.62, blue: 0.18),   // 橙
        Color(red: 0.90, green: 0.78, blue: 0.16),   // 黄
        Color(red: 0.36, green: 0.78, blue: 0.40),   // 绿
        Color(red: 0.20, green: 0.74, blue: 0.80),   // 青
        Color(red: 0.36, green: 0.56, blue: 0.98),   // 蓝
        Color(red: 0.64, green: 0.46, blue: 0.96),   // 紫
        Color(red: 0.93, green: 0.42, blue: 0.70),   // 粉
        Color(red: 0.62, green: 0.66, blue: 0.72),   // 灰蓝
    ]

    static func color(_ index: Int) -> Color {
        colors[((index % colors.count) + colors.count) % colors.count]
    }

    /// 低切节点的颜色
    static let lowCut = Color(red: 0.55, green: 0.60, blue: 0.68)
}

// MARK: - 数值格式

enum EQFormat {
    static func hz(_ v: Double) -> String {
        if v >= 10000 { return String(format: "%.1f kHz", v / 1000) }
        if v >= 1000 { return String(format: "%.2f kHz", v / 1000) }
        if v >= 100 { return String(format: "%.0f Hz", v) }
        // 整数频率不带“.0”（和滑杆上的“90 Hz”一致）
        if abs(v - v.rounded()) < 0.05 { return String(format: "%.0f Hz", v) }
        return String(format: "%.1f Hz", v)
    }

    static func db(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        if r == 0 { return "0.0 dB" }
        return String(format: "%@%.1f dB", r > 0 ? "+" : "−", abs(r))
    }

    static func q(_ v: Double) -> String { String(format: "Q %.2f", v) }
}

// MARK: - 频段的通用操作

extension EQBand {
    /// 界面上显示的名字：有中文用途名就用它，否则用类型名
    var inspectorLabel: String { label.isEmpty ? kind.displayName : label }

    /// 切类型（低切/高切）没有增益，节点放在 0 dB 线上
    var isCutType: Bool { kind == .lowCut || kind == .highCut }

    /// 节点显示用的增益
    var nodeGainDb: Double { isCutType ? 0 : gainDb }
}

/// 频段参数范围
enum EQRanges {
    static let q: ClosedRange<Double> = 0.1...10
    static let gain: ClosedRange<Double> = -18...18
    static let frequency: ClosedRange<Double> = 20...20000
    static let lowCutHz: ClosedRange<Double> = 20...300
}

extension EQSettings {
    /// 找一个空档频率，用来添加新频段（相邻频段在对数轴上间隔最大的中点）
    func suggestedNewBandFrequency() -> Double {
        let fs = ([EQAxis.minHz * 2] + bands.map(\.frequency) + [EQAxis.maxHz / 1.5]).sorted()
        var best = (gap: 0.0, f: 1000.0)
        for i in 1..<fs.count {
            let g = log(fs[i] / fs[i - 1])
            if g > best.gap { best = (g, sqrt(fs[i] * fs[i - 1])) }
        }
        return min(max(best.f, 30), 16000)
    }

    /// 给新频段起一个中文用途名
    static func suggestedLabel(for hz: Double) -> String {
        switch hz {
        case ..<120: return "低频"
        case ..<350: return "厚度"
        case ..<900: return "闷/箱声"
        case ..<1800: return "鼻音"
        case ..<4500: return "清晰/刺耳"
        case ..<8500: return "齿音区"
        default: return "空气感"
        }
    }

    /// 某个位置上的默认频段（用于“重置”）
    static func defaultBandForReset(at index: Int) -> EQBand? {
        let d = EQSettings.defaultBands
        return index >= 0 && index < d.count ? d[index] : nil
    }
}

// MARK: - 编辑器与检查器共享的选中频段

@MainActor @Observable final class EQFocus {
    static let shared = EQFocus()
    var selectedBandID: UUID?
}

// MARK: - 频谱时间平滑（上升快、下降慢）

final class EQSpectrumSmoother {
    private(set) var values: [Float] = []
    private var lastTime: Date?
    var attackSeconds: Double = 0.012
    var releaseSeconds: Double = 0.45

    var hasData: Bool { !values.isEmpty }

    func reset() { values = []; lastTime = nil }

    /// 输入一帧新数据，返回平滑后的结果
    @discardableResult
    func push(_ frame: [Float], at time: Date) -> [Float] {
        let dt = lastTime.map { min(max(time.timeIntervalSince($0), 0), 0.25) } ?? 1
        lastTime = time
        if values.count != frame.count {
            values = frame.map { $0.isFinite ? $0 : -120 }
            return values
        }
        let up = Float(1 - exp(-dt / attackSeconds))
        let down = Float(1 - exp(-dt / releaseSeconds))
        for i in 0..<frame.count {
            let x = frame[i].isFinite ? frame[i] : -120
            let s = values[i]
            values[i] = s + (x - s) * (x > s ? up : down)
        }
        return values
    }

    /// 频率方向按“分数倍频程”平滑（在功率上取三角加权平均），让频谱更像人耳听到的大致轮廓。
    /// values 为对数均匀分布的点；octaveWidth 为平滑窗总宽（倍频程）。
    static func smoothAcrossFrequency(_ v: [Float], octaveWidth: Double = 1.0 / 6,
                                      minHz: Double = EQAxis.minHz, maxHz: Double = EQAxis.maxHz) -> [Float] {
        let n = v.count
        guard n > 2 else { return v }
        let octPerPoint = log2(maxHz / minHz) / Double(n - 1)
        let half = max(1, Int((octaveWidth / 2 / octPerPoint).rounded()))
        var power = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let db = v[i].isFinite ? Double(max(v[i], -140)) : -140
            power[i] = pow(10, db / 10)
        }
        var out = [Float](repeating: -140, count: n)
        for i in 0..<n {
            var sum = 0.0, wsum = 0.0
            let lo = max(0, i - half), hi = min(n - 1, i + half)
            for j in lo...hi {
                let w = Double(half + 1 - abs(j - i))
                sum += power[j] * w
                wsum += w
            }
            out[i] = Float(10 * log10(max(sum / wsum, 1e-14)))
        }
        return out
    }
}
