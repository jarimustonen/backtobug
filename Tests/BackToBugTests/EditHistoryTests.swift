import AVFoundation
import AppKit
import ReplayCore
import XCTest

@testable import BackToBug

final class EditHistoryTests: XCTestCase {
  @MainActor
  func testRangeDragReplacesTrimInEitherDirectionAndUndoesAsOneEdit() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try await makeClip(at: url)
    let session = EditorSession(url: url, model: AppModel())
    var before = try await ReplayEdit(url: url)
    before.trimEnd(to: 0.1)
    session.edit = before
    session.selectRange(from: 0.301, to: 0.399)
    XCTAssertEqual(session.edit?.start, 0.3)
    XCTAssertEqual(session.edit?.end, 0.4)
    session.selectRange(from: 0.301, to: 0.201)
    XCTAssertEqual(session.edit?.start, 0.2)
    XCTAssertEqual(session.edit?.end, 0.3)
    session.finishTrim(from: before)
    session.history.undo()
    XCTAssertEqual(session.edit?.start, 0)
    XCTAssertEqual(session.edit?.end, 0.1)
    session.history.redo()
    XCTAssertEqual(session.edit?.start, 0.2)
    XCTAssertEqual(session.edit?.end, 0.3)

    session.selectRange(from: 0.499, to: 2)
    XCTAssertEqual(session.edit?.start, before.duration - before.frame)
    XCTAssertEqual(session.edit?.end, before.duration)
    session.selectRange(from: 1, to: -1)
    XCTAssertEqual(session.edit?.start, 0)
    XCTAssertEqual(session.edit?.end, before.duration)
  }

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

  @MainActor
  func testCopyFrameRequiresPauseAndUsesSourceCrop() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try await makeClip(at: url)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let session = EditorSession(url: url, model: AppModel(), pasteboard: board)
    await session.load()
    board.setString("untouched", forType: .string)
    let count = board.changeCount
    session.togglePlayback()
    XCTAssertNil(session.copyFrame())
    XCTAssertTrue(session.playing)
    XCTAssertEqual(board.changeCount, count)
    session.togglePlayback()
    session.seek(0.2)
    await session.copyFrame()?.value
    let full = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(board.data(forType: .png))))
    XCTAssertEqual(full.pixelsWide, 320)
    XCTAssertEqual(full.pixelsHigh, 180)
    session.edit?.crop = CGRect(x: 170, y: 10, width: 120, height: 80)
    await session.copyFrame()?.value
    let crop = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(board.data(forType: .png))))
    XCTAssertEqual(crop.pixelsWide, 120)
    XCTAssertEqual(crop.pixelsHigh, 80)
    let color = try XCTUnwrap(crop.colorAt(x: 60, y: 40)?.usingColorSpace(.deviceRGB))
    XCTAssertGreaterThan(color.redComponent, 0.8)
    XCTAssertNil(session.error)
  }

  @MainActor
  func testPendingCopyPreservesNewerClipboardContents() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try await makeClip(at: url)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let session = EditorSession(url: url, model: AppModel(), pasteboard: board)
    await session.load()
    let pending = try XCTUnwrap(session.copyFrame())
    board.clearContents()
    board.setString("Newer copy", forType: .string)
    await pending.value
    XCTAssertEqual(board.string(forType: .string), "Newer copy")
  }

  @MainActor
  func testCopyPathReusesMatchingExportAndLeavesClipboardAloneOnFailure() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("clip with spaces.mp4")
    try await makeClip(at: url)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let session = EditorSession(url: url, model: AppModel(), pasteboard: board)
    session.edit = try await ReplayEdit(url: url)
    session.trim(start: true, to: 0.1)
    await session.copyPath()?.value
    let path = try XCTUnwrap(board.string(forType: .string))
    XCTAssertNotEqual(path, url.path)
    XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    board.clearContents()
    XCTAssertNil(session.copyPath())
    XCTAssertEqual(board.string(forType: .string), path)
    try Data("replacement file".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    await session.copyPath()?.value
    let replacement = try XCTUnwrap(board.string(forType: .string))
    XCTAssertNotEqual(replacement, path)
    session.edit?.crop = CGRect(x: 20, y: 10, width: 100, height: 100)
    await session.copyPath()?.value
    XCTAssertNotEqual(board.string(forType: .string), replacement)
    let count = board.changeCount
    session.edit?.crop = .zero
    await session.copyPath()?.value
    XCTAssertNotNil(session.error)
    XCTAssertEqual(board.changeCount, count)
  }

  @MainActor
  func testTrimLoopsAtPreviewSpeedUntilTurnedOff() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try await makeClip(at: url)
    let session = EditorSession(url: url, model: AppModel())
    await session.load()
    XCTAssertFalse(session.looping)
    session.trim(start: true, to: 0.1)
    XCTAssertTrue(session.looping)
    session.resetTrim()
    XCTAssertFalse(session.looping)
    session.trim(start: true, to: 0.1)
    session.trim(start: false, to: 0.4)
    session.speed = 0.5
    session.togglePlayback()
    session.playbackEnded()
    XCTAssertTrue(session.playing)
    XCTAssertEqual(session.position, 0.1, accuracy: 0.001)
    XCTAssertEqual(session.player.rate, 0.5)
    session.looping = false
    session.playbackEnded()
    XCTAssertFalse(session.playing)
    XCTAssertEqual(session.position, 0.4 - 1.0 / 30, accuracy: 0.001)
    session.trim(start: true, to: 0.2)
    XCTAssertFalse(session.looping)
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
    CVPixelBufferLockBaseAddress(frame, [])
    let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
    let stride = CVPixelBufferGetBytesPerRow(frame)
    memset(base, 0, CVPixelBufferGetDataSize(frame))
    for row in 0..<90 {
      memset(base.advanced(by: row * stride + 160 * 4), 255, 160 * 4)
    }
    CVPixelBufferUnlockBaseAddress(frame, [])
    for index in 0..<15 {
      try encoder.encode(frame, at: CMTime(value: Int64(index), timescale: 30))
    }
    try encoder.flush()
    try await ReplayExporter.save(buffer.snapshot(), to: url)
  }
}
