import AVFoundation
import ReplayCore
import XCTest

@testable import BackToBug

final class EditHistoryTests: XCTestCase {
  @MainActor
  func testSeparateDragsUndoIndependentlyAndRestoreZoom() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try await makeClip(at: url)
    let session = EditorSession(url: url, model: AppModel())
    let original = try await ReplayEdit(url: url)
    session.edit = original
    let first = CGRect(x: 60, y: 40, width: 120, height: 80)
    let expanded = first.insetBy(dx: -20, dy: -10)
    session.edit?.crop = first
    session.finishCrop(from: original.crop)
    session.edit?.crop = expanded
    session.finishCrop(from: first)
    session.history.undo()
    XCTAssertEqual(session.edit?.crop, first)
    XCTAssertEqual(session.focus, first)
    session.history.undo()
    XCTAssertEqual(session.edit?.crop, original.crop)
    XCTAssertNil(session.focus)
    session.history.redo()
    session.history.redo()
    XCTAssertEqual(session.focus, expanded)

    let before = try XCTUnwrap(session.edit)
    session.trim(start: true, to: 0.1, dragging: true)
    session.trim(start: true, to: 0.2, dragging: true)
    session.finishTrim(from: before)
    session.history.undo()
    XCTAssertEqual(session.edit?.start, 0)
    session.history.redo()
    XCTAssertEqual(session.edit?.start, 0.2)
    session.resetTrim()
    session.resetCrop()
    session.history.undo()
    XCTAssertEqual(session.focus, expanded)
    XCTAssertEqual(session.edit?.start, 0)
    session.history.undo()
    XCTAssertEqual(session.edit?.start, 0.2)
    session.trim(start: false, to: 0.3)
    XCTAssertFalse(session.history.canRedo)
  }

  private func makeClip(at url: URL) async throws {
    let buffer = ReplayBuffer(duration: 1)
    let encoder = try VideoEncoder(width: 320, height: 180, fps: 30, bitrate: 500_000) { result in
      if case .success(let sample) = result { buffer.append(sample) }
    }
    var image: CVPixelBuffer?
    CVPixelBufferCreate(
      kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
    let frame = try XCTUnwrap(image)
    for index in 0..<15 {
      try encoder.encode(frame, at: CMTime(value: Int64(index), timescale: 30))
    }
    try encoder.flush()
    try await ReplayExporter.save(buffer.snapshot(), to: url)
  }
}
