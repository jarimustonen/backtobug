import ScreenCaptureKit
import XCTest

@testable import BackToBug

final class MultiDisplayTests: XCTestCase {
  func testChoosingExtrasPinsTheMainScreenAndKeepsBothWhenChangingShortcutDisplay() throws {
    var settings = AppSettings()
    settings.selectDisplays([11, 22], mainID: 11)
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    XCTAssertEqual(restored.recordingDisplayIDs, [11, 22])
    settings = restored
    settings.selectPrimaryDisplay(22)
    XCTAssertEqual(settings.recordingDisplayIDs, [22, 11])
    settings.selectDisplays([22], mainID: 33)
    XCTAssertEqual(settings.recordingDisplayIDs, [22])
  }

  @MainActor
  func testDisplayChangeClearsExhaustedRetryWarning() async {
    let model = AppModel(hasAccess: { true }) { throw SCStreamError(.noCaptureSource) }
    for _ in 0...CaptureRetries.delays.count { await model.start() }
    XCTAssertNotNil(model.errorMessage)
    await model.displayChanged()
    XCTAssertEqual(model.state, .waitingForDisplay)
    XCTAssertNil(model.errorMessage)
    await model.stop()
  }

  @MainActor
  func testRemovingDisplayDuringStartupIgnoresItsLateFailureAndKeepsOtherCapture() async throws {
    var settings = AppSettings()
    settings.displayID = 11
    let first = expectation(description: "First display discovery")
    let second = expectation(description: "Second display discovery")
    var requests: [CheckedContinuation<SCShareableContent, Error>] = []
    let model = AppModel(
      settings: settings, hasAccess: { true },
      loadContent: {
        guard requests.count < 2 else {
          XCTFail("Unexpected rediscovery")
          throw SCStreamError(.userStopped)
        }
        return try await withCheckedThrowingContinuation {
          requests.append($0)
          (requests.count == 1 ? first : second).fulfill()
        }
      }, persistSettings: { _ in })

    let primary = Task { await model.start() }
    await fulfillment(of: [first], timeout: 3)
    settings.additionalDisplayIDs = [22]
    let expanded = settings
    let both = Task { await model.apply(expanded) }
    await fulfillment(of: [second], timeout: 3)
    settings.additionalDisplayIDs = nil
    let applied = await model.apply(settings)
    XCTAssertTrue(applied)
    try XCTUnwrap(requests.dropFirst().first).resume(throwing: SCStreamError(.userStopped))
    _ = await both.value
    XCTAssertEqual(model.state, .starting)
    XCTAssertNil(model.errorMessage)
    try XCTUnwrap(requests.first).resume(throwing: SCStreamError(.noCaptureSource))
    await primary.value
    XCTAssertEqual(model.state, .waitingForDisplay)
    await model.stop()
  }
}
