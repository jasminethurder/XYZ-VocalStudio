import SwiftUI

extension Color {
    static let studioBlue = Color(red: 0.46, green: 0.71, blue: 1)
}

/// 按显示宽度聚合双声道的实际均方根包络，不同尺寸共用同一份数据。
struct StudioWaveform: View {
    let values: [Float]
    let progress: Double
    var tint = Color.studioBlue

    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else { return }
            let bars = min(values.count, max(1, Int(size.width / 3)))
            let step = size.width / CGFloat(bars)
            let head = size.width * max(0, min(1, progress))
            for i in 0..<bars {
                let lo = i * values.count / bars, hi = (i + 1) * values.count / bars
                let peak = CGFloat(values[lo..<hi].max() ?? 0)
                let height = min(size.height, max(2, peak * size.height))
                let x = step * CGFloat(i)
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: step * 0.62, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(x < head ? tint : .white.opacity(0.32)))
            }
        }.accessibilityHidden(true)
    }
}
