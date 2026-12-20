import XCTest
import Foundation
@testable import VocalCore
import VocalDSP

/// 【R3】导出长度的约定（R1 给 MixRenderer 加了结尾混响/延迟尾巴之后）：
/// 带效果的内容 = 输入长度 … 输入长度 + 尾巴（≤ MixRenderer.tailSeconds）；修音后干声 = 输入长度。
func assertRenderLength(_ frames: Int, input n: Int, settings: MixSettings, content: ExportContent, sampleRate sr: Double,
                        _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
    if content == .tunedDryVocal || content == .backing {
        // 干声和伴奏分轨与歌曲严格等长（伴奏处理没有空间效果，不带尾巴），方便在别的软件里对齐
        XCTAssertEqual(frames, n, "\(content == .backing ? "伴奏分轨" : "干声")应与输入等长 \(what)", file: file, line: line)
        return
    }
    let maxTail = Int((MixRenderer.tailSeconds(for: settings) * sr).rounded(.up)) + 1
    XCTAssertGreaterThanOrEqual(frames, n, "输出不应比输入短 \(what)", file: file, line: line)
    XCTAssertLessThanOrEqual(frames, n + maxTail, "尾巴不应超过 \(MixRenderer.tailSeconds(for: settings)) 秒 \(what)", file: file, line: line)
}
