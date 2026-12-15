import Network
import ScreenCaptureKit
import XCTest

@testable import BackToBug

final class ScriptControlTests: XCTestCase {
  @MainActor
  func testPreAutomationSettingsKeepTheirValuesAndDenyCommands() async throws {
    let oldSettings = """
      {"duration":90,"displayID":0,"quality":"sharp","fps":15,"showsCursor":false,
       "showsClicks":false,"autoStart":false,"shortcutKey":11,"shortcutModifiers":768,
       "folderPath":"/tmp/old-replays"}
      """
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(oldSettings.utf8))
    XCTAssertEqual(settings.duration, 90)
    XCTAssertEqual(settings.recordingDisplayIDs, [0])
    XCTAssertEqual(settings.folderPath, "/tmp/old-replays")
    let model = AppModel(
      settings: settings,
      hasAccess: {
        XCTFail("Unexpected access check")
        return false
      })
    for command in [RemoteCommand.start, .save, .status, .pause] {
      let result = await model.handle(command)
      XCTAssertEqual(result.status, "error")
      XCTAssertNil(result.state)
      XCTAssertNil(result.path)
    }
  }

  @MainActor
  func testPauseCancelsPendingRecordingAndItsRetry() async {
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    let model = AppModel(settings: settings, hasAccess: { true }) {
      throw SCStreamError(.noCaptureSource)
    }
    await model.start()
    let waiting = await model.handle(.status)
    XCTAssertEqual(waiting.state, "waitingForDisplay")
    let paused = await model.handle(.pause)
    XCTAssertEqual(paused.state, "paused")
    await model.displayChanged()
    let save = await model.handle(.save)
    XCTAssertEqual(save.status, "error")
    XCTAssertEqual(save.state, "paused")
    XCTAssertNil(save.path)
  }

  @MainActor
  func testScriptPausePreservesMissingPermission() async {
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    let model = AppModel(settings: settings, hasAccess: { false })
    await model.start()
    let reply = await model.handle(.pause)
    XCTAssertEqual(reply.status, "ok")
    XCTAssertEqual(reply.state, "permission")
  }

  @MainActor
  func testSaveWithoutScreenPermissionExplainsHowToGrantAccess() async throws {
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    let model = AppModel(settings: settings, hasAccess: { false })
    await model.start()
    let reply = await model.handle(.save)
    XCTAssertEqual(reply.status, "error")
    XCTAssertTrue(try XCTUnwrap(reply.error).contains("System Settings"))
  }

  @MainActor
  func testScriptCanDiscoverConfiguredDisplaysButCannotSaveAnUnselectedOne() async {
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    settings.selectDisplays([11, 22], mainID: 22)
    let model = AppModel(settings: settings, hasAccess: {
      XCTFail("An unselected display must not start a save")
      return true
    })
    let status = await model.handle(.status)
    XCTAssertEqual(status.displays?.map(\.id), [22, 11])
    XCTAssertEqual(status.displays?.filter(\.isDefault).map(\.id), [22])
    let unknown = await model.handle(.save, target: .display(33))
    XCTAssertEqual(unknown.status, "error")
    XCTAssertNil(unknown.path)
  }

  @MainActor
  func testStatusGetsItsOwnReplyWhileTargetedSaveIsInFlight() async throws {
    let socket = try XCTUnwrap(ControlSocket(pid: getpid()))
    let ready = expectation(description: "Listening")
    let saving = expectation(description: "Save received")
    var finishSave: CheckedContinuation<Void, Never>?
    let listener = try socket.makeListener { command, target in
      if command == .save {
        XCTAssertEqual(target, .display(UInt32.max))
        await withCheckedContinuation {
          finishSave = $0
          saving.fulfill()
        }
      }
      return ControlReport(
        command: command, status: "ok", path: command == .save ? "/clip.mp4" : nil)
    }
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    listener.start(queue: .main)
    defer {
      listener.cancel()
      unlink(socket.path)
    }
    await fulfillment(of: [ready], timeout: 5)
    let save = Task.detached { socket.request(.save, target: .display(UInt32.max), timeout: 15) }
    await fulfillment(of: [saving], timeout: 5)
    let status = await Task.detached { socket.request(.status, timeout: 5) }.value
    finishSave?.resume()
    XCTAssertEqual(status?.command, .status)
    XCTAssertNil(status?.path)
    let saved = await save.value
    XCTAssertEqual(saved?.path, "/clip.mp4")
  }
}
