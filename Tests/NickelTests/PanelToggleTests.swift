import XCTest
@testable import Nickel

final class PanelToggleTests: XCTestCase {
    private func shouldHide(visible: Bool = true, focused: Bool = false, animating: Bool = false) -> Bool {
        FloatingPanel.shouldHideOnToggle(isVisible: visible, isFocused: focused, isAnimating: animating)
    }

    func testClosedPanelShows() {
        XCTAssertFalse(shouldHide(visible: false))
    }

    func testFocusedPanelHides() {
        XCTAssertTrue(shouldHide(focused: true))
    }

    /// One double-Shift closes the panel even while another app has focus.
    func testOpenButUnfocusedPanelHides() {
        XCTAssertTrue(shouldHide())
    }

    func testUnfocusedToggleMidAnimationShows() {
        XCTAssertFalse(shouldHide(animating: true))
    }
}
