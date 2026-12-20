import XCTest
@testable import VocalStudio

// 【验证轮】提示性的消息（不是出错）弹窗标题用“提示”，真正的错误仍是“出了点问题”。

@MainActor
final class V_NoticeTests: XCTestCase {
    func testNoticeUsesNeutralTitle() {
        let state = AppState()
        XCTAssertNil(state.errorMessage)
        state.showNotice("工程文件夹不见了，已经在原来的位置重新保存了一份")
        XCTAssertEqual(state.errorMessage, "工程文件夹不见了，已经在原来的位置重新保存了一份")
        XCTAssertEqual(state.alertTitle, "提示")

        // 之后来了一个真正的错误：标题换回“出了点问题”
        state.errorMessage = "保存工程失败：磁盘已满"
        XCTAssertEqual(state.alertTitle, "出了点问题")
    }
}
