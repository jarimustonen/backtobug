import XCTest

@testable import BackToBug

final class CropPreviewTests: XCTestCase {
  private let video = CGSize(width: 2000, height: 1000)
  private let viewport = CGSize(width: 1000, height: 600)

  func testFullFrameAndLargeCropFitWithoutClipping() {
    let fit = CGRect(x: 0, y: 50, width: 1000, height: 500)
    XCTAssertEqual(previewFrame(video: video, viewport: viewport, focus: nil), fit)
    let wide = CGRect(x: 10, y: 300, width: 1900, height: 200)
    XCTAssertEqual(previewFrame(video: video, viewport: viewport, focus: wide), fit)
  }

  func testZoomCentersCropAndLeavesRoomForOutwardDrags() {
    let crop = CGRect(x: 400, y: 500, width: 500, height: 200)
    let frame = previewFrame(video: video, viewport: viewport, focus: crop)
    let scale = frame.width / video.width
    XCTAssertEqual(frame.minX + crop.midX * scale, viewport.width / 2)
    XCTAssertEqual(frame.minY + crop.midY * scale, viewport.height / 2)
    XCTAssertEqual(crop.width * scale, 800)
    XCTAssertEqual(frame.height, video.height * scale)
  }

  func testSmallCornerCropLimitsZoomAndKeepsVideoEdgesVisible() {
    let crop = CGRect(x: 1980, y: 0, width: 20, height: 20)
    let frame = previewFrame(video: video, viewport: viewport, focus: crop)
    XCTAssertEqual(frame.maxX, viewport.width)
    XCTAssertEqual(frame.minY, 0)
    XCTAssertEqual(frame.width, viewport.width * 6)
  }
}
