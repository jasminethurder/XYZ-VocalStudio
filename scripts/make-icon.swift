// 渲染 XYZ VocalStudio 的应用图标（1024×1024 PNG），只用 AppKit。
// usage: swift scripts/make-icon.swift <output.png>
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// 圆角方形底板 + 阴影
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let squircle = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 30
shadow.set()
NSColor.black.setFill()
squircle.fill()
ctx.restoreGState()

squircle.addClip()
// 蓝色渐变（和应用的默认主题一致）：深海军蓝 → 宝蓝 → 天蓝
NSGradient(colors: [
    NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.28, alpha: 1),
    NSColor(calibratedRed: 0.17, green: 0.33, blue: 0.86, alpha: 1),
    NSColor(calibratedRed: 0.38, green: 0.72, blue: 1.00, alpha: 1),
])!.draw(in: rect, angle: 62)

// 钢琴卷帘的横线
for i in 0..<9 {
    let y = rect.minY + 120 + CGFloat(i) * 64
    let line = NSBezierPath()
    line.move(to: NSPoint(x: rect.minX, y: y))
    line.line(to: NSPoint(x: rect.maxX, y: y))
    line.lineWidth = i % 3 == 0 ? 3 : 1.5
    NSColor.white.withAlphaComponent(i % 3 == 0 ? 0.10 : 0.06).setStroke()
    line.stroke()
}

// 原始音高（虚线，抖动）和修正后音高（实线，贴在格线上）
func pitchCurve(wobble: CGFloat, snapped: Bool) -> NSBezierPath {
    let p = NSBezierPath()
    let segments: [(CGFloat, CGFloat, CGFloat)] = [ // x 起点, x 终点, 格线 y
        (rect.minX + 40, rect.minX + 250, rect.minY + 170),
        (rect.minX + 300, rect.minX + 520, rect.minY + 290),
        (rect.minX + 570, rect.maxX - 40, rect.minY + 226),
    ]
    var first = true
    for (idx, seg) in segments.enumerated() {
        let (x0, x1, y) = seg
        var x = x0
        while x <= x1 {
            let t = (x - x0) / (x1 - x0)
            let vib = sin(t * .pi * 6 + CGFloat(idx)) * wobble * (snapped ? 0.25 : 1)
            let drift = snapped ? 0 : (t - 0.5) * 26 * (idx == 1 ? -1 : 1)
            let pt = NSPoint(x: x, y: y + vib + drift)
            if first { p.move(to: pt); first = false } else { p.line(to: pt) }
            x += 4
        }
    }
    return p
}
let raw = pitchCurve(wobble: 16, snapped: false)
raw.lineWidth = 10
raw.lineCapStyle = .round
raw.lineJoinStyle = .round
raw.setLineDash([2, 22], count: 2, phase: 0)
NSColor.white.withAlphaComponent(0.35).setStroke()
raw.stroke()

ctx.saveGState()
let glow = NSShadow()
glow.shadowColor = NSColor(calibratedRed: 0.62, green: 0.86, blue: 1, alpha: 0.9)
glow.shadowOffset = .zero
glow.shadowBlurRadius = 26
glow.set()
let tuned = pitchCurve(wobble: 16, snapped: true)
tuned.lineWidth = 16
tuned.lineCapStyle = .round
tuned.lineJoinStyle = .round
NSColor(calibratedRed: 0.90, green: 0.96, blue: 1, alpha: 1).setStroke()
tuned.stroke()
ctx.restoreGState()

// 麦克风
let config = NSImage.SymbolConfiguration(pointSize: 330, weight: .medium)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
if let mic = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
    let s = mic.size
    let r = NSRect(x: (size - s.width) / 2, y: rect.maxY - s.height - 70, width: s.width, height: s.height)
    ctx.saveGState()
    let sh = NSShadow()
    sh.shadowColor = NSColor.black.withAlphaComponent(0.3)
    sh.shadowOffset = NSSize(width: 0, height: -10)
    sh.shadowBlurRadius = 24
    sh.set()
    mic.draw(in: r)
    ctx.restoreGState()
}
image.unlockFocus()

guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else { fatalError("render failed") }
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
