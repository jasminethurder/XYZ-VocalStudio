import XCTest
@testable import VocalStudio

final class VocalStudioTestsPlaceholder: XCTestCase {
    @MainActor func testAppStateStartsEmpty() {
        let s = AppState()
        XCTAssertNil(s.project)
        XCTAssertFalse(s.canUndo)
    }
}
