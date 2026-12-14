import XCTest

@testable import BackToBug

final class ReplayWindowTests: XCTestCase {
  private let defaultSize = CGSize(width: 960, height: 708)

  @MainActor
  func testEditorFillsMostOfAnOffsetDisplay() {
    let visible = CGRect(x: -1512, y: 578, width: 1512, height: 950)
    let frame = ReplayWindow.initialFrame(in: visible, defaultSize: defaultSize)
    XCTAssertEqual(frame, visible.insetBy(dx: 75, dy: 47))
  }

  @MainActor
  func testEditorReducesMarginsBeforeShrinkingOnSmallDisplays() {
    let visible = CGRect(x: 0, y: 20, width: 1024, height: 680)
    let frame = ReplayWindow.initialFrame(in: visible, defaultSize: defaultSize)
    XCTAssertEqual(frame, CGRect(x: 32, y: 20, width: 960, height: 680))
  }
}
