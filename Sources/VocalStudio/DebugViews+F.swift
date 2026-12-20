import SwiftUI
import AppKit
import VocalCore
import VocalDSP

// 【F 负责】在这里登记 F 的调试视图（例如 "eq-editor"、"inspector-tone"、"inspector-dynamics"……）
extension DebugViews {
    static var f: [String: DebugViewEntry] {
        [
            "eq-editor": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: true)
                s.centerView = .eqCurve
                if let b = s.mixSettings.vocal.eq.bands.dropFirst(2).first { EQFocus.shared.selectedBandID = b.id }
                FDebug.pushDemoSpectrum(s)
            }, make: { s in
                AnyView(EQEditorView(state: s).background(Color(nsColor: .windowBackgroundColor)))
            }),
            "eq-editor-hover": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: true)
                var m = s.mixSettings
                m.vocal.eq.enabled = true
                s.mixSettings = m
                FDebug.pushDemoSpectrum(s)
            }, make: { s in
                AnyView(EQEditorView(state: s, previewHoverBandIndex: 3).background(Color(nsColor: .windowBackgroundColor)))
            }),
            "eq-editor-off": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: true)
                var m = s.mixSettings
                m.vocal.eq.enabled = false
                s.mixSettings = m
            }, make: { s in
                AnyView(EQEditorView(state: s).background(Color(nsColor: .windowBackgroundColor)))
            }),
            "inspector-pitch": inspector(.pitch),
            "inspector-tone": inspector(.tone),
            "inspector-dynamics": inspector(.dynamics),
            "inspector-space": inspector(.space),
            "inspector-mix": inspector(.mix),
            // 动态页：底噪压低打开、“更多”展开、表头模拟“停顿处正在压低”（检查新控件的排版）
            "inspector-dynamics-gate": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: true)
                s.inspectorTab = .dynamics
                var m = s.mixSettings
                m.vocal.noiseGate.enabled = true
                s.mixSettings = m
            }, make: { s in
                AnyView(
                    InspectorView(state: s)
                        .environment(\.inspectorPreviewMeters, FDebug.pauseMeters)
                        .environment(\.moreDisclosureExpandedByDefault, true)
                        .background(Color(nsColor: .windowBackgroundColor))
                )
            }),
            "inspector-mix-solo": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: false)
                s.inspectorTab = .mix
            }, make: { s in
                AnyView(InspectorView(state: s).background(Color(nsColor: .windowBackgroundColor)))
            }),
            "meters": DebugViewEntry(prepare: { s in
                FDebug.ensureProject(s, hasBacking: true)
            }, make: { s in
                AnyView(
                    MetersView(state: s)
                        .environment(\.inspectorPreviewMeters, FDebug.demoMeters)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                )
            }),
        ]
    }

    private static func inspector(_ tab: InspectorTab) -> DebugViewEntry {
        DebugViewEntry(prepare: { s in
            FDebug.ensureProject(s, hasBacking: true)
            s.inspectorTab = tab
            if tab == .tone, let b = s.mixSettings.vocal.eq.bands.dropFirst(2).first { EQFocus.shared.selectedBandID = b.id }
        }, make: { s in
            AnyView(
                InspectorView(state: s)
                    .environment(\.inspectorPreviewMeters, FDebug.demoMeters)
                    .background(Color(nsColor: .windowBackgroundColor))
            )
        })
    }
}

/// 调试截图用的假数据
@MainActor
enum FDebug {
    /// 没有工程时造一个（EQ 给几段明显的增益，便于看曲线）
    static func ensureProject(_ s: AppState, hasBacking: Bool) {
        guard s.project == nil else { return }
        var mix = MixSettings()
        var bands = EQSettings.defaultBands
        let gains: [Double] = [1.5, 2.0, -3.0, -2.5, -4.0, 3.0]
        for i in bands.indices where i < gains.count { bands[i].gainDb = gains[i] }
        bands[4].enabled = true
        bands.append(EQBand(kind: .highCut, enabled: false, frequency: 16000, q: 0.707, slopeDbPerOct: 12, label: "高切"))
        mix.vocal.eq.bands = bands
        mix.vocal.highPassHz = 84
        mix.vocal.saturation.enabled = true
        mix.vocal.leveler.enabled = true
        mix.vocal.harshness.enabled = true
        mix.vocal.room.enabled = true
        mix.vocal.delay.enabled = true
        mix.vocal.inputTrimDb = 6.5
        mix.backing.inputTrimDb = 6.5
        mix.master.targetLUFS = -12
        s.project = Project(name: "示例工程", sampleRate: 44100, hasBacking: hasBacking, separated: hasBacking,
                            sourceFileName: "示例.wav", mix: mix, presetID: PresetLibrary.defaultPresetID)
    }

    /// 合成一段类似人声的信号送进频谱分析器（几个音高的谐波 + 共振峰 + 颤音 + 气声），
    /// 相当于几句歌声的平均频谱，让截图里有频谱背景
    static func pushDemoSpectrum(_ s: AppState) {
        let sr = s.eqSampleRate
        let n = 16384
        var buf = [Float](repeating: 0, count: n)
        let notes: [Double] = [196, 220, 247, 262, 294, 330]
        let formants: [(f: Double, bw: Double, g: Double)] = [(520, 140, 1.0), (1450, 220, 0.45), (2800, 320, 0.38), (3600, 450, 0.2)]
        for (ni, f0) in notes.enumerated() {
            var h = 1
            while Double(h) * f0 < sr / 2 - 500 {
                let f = Double(h) * f0
                var env = 0.06
                for fm in formants { env += fm.g * exp(-pow((f - fm.f) / fm.bw, 2) / 2) }
                let amp = 0.12 * env / pow(Double(h), 0.8)
                // 带一点颤音（5.5 Hz、±30 音分），谐波不会是一根根细线
                var phase = Double(h) * 0.7 + Double(ni)
                for i in 0..<n {
                    let vib = 1 + 0.0175 * sin(2 * .pi * 5.5 * Double(i) / sr + Double(ni))
                    phase += 2 * .pi * f * vib / sr
                    buf[i] += Float(amp * sin(phase))
                }
                h += 1
            }
        }
        // 气声和房间底噪（简单的伪随机噪声，一阶滤波成偏暗的噪声）
        var seed: UInt32 = 12345
        var lp: Float = 0
        for i in 0..<n {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let r = Float(Int32(bitPattern: seed)) / Float(Int32.max)
            lp += (r - lp) * 0.35
            buf[i] += 0.006 * lp + 0.0015 * r
        }
        buf.withUnsafeBufferPointer { p in
            var off = 0
            while off < n {
                let c = min(1024, n - off)
                s.playback.vocalSpectrum.push(p.baseAddress! + off, count: c)
                off += c
            }
        }
    }

    static var demoMeters: MixMeters {
        var m = MixMeters()
        m.vocalPeakDb = -8
        m.backingPeakDb = -10
        m.outputPeakLDb = -3.2
        m.outputPeakRDb = -7.5
        m.levelerBoostDb = 1.4
        m.compressorGRDb = 3.2
        m.deEsserGRDb = 1.8
        m.harshnessGRDb = 0.9
        m.limiterGRDb = 0.6
        m.vocalActivity = 0.8
        m.momentaryLUFS = -11.6
        m.shortTermLUFS = -12.3
        return m
    }

    /// 歌声停顿处的表头：底噪压低正在压，其他处理都松开
    static var pauseMeters: MixMeters {
        var m = MixMeters()
        m.vocalPeakDb = -52
        m.backingPeakDb = -14
        m.outputPeakLDb = -15.5
        m.outputPeakRDb = -16.8
        m.noiseGateGRDb = 9.4
        m.vocalActivity = 0
        m.momentaryLUFS = -21.4
        m.shortTermLUFS = -15.2
        return m
    }
}
