import ScreenCaptureKit
import XCTest

@testable import BackToBug

final class DisplayRecoveryTests: XCTestCase {
  @MainActor
  func testDisplayChangeDuringDiscoverySupersedesOldFailure() async {
    let started = expectation(description: "Initial display discovery started")
    let retried = expectation(description: "New display discovery started")
    var pending: CheckedContinuation<SCShareableContent, Error>?
    let model = AppModel(hasAccess: { true }) {
      if pending != nil {
        retried.fulfill()
        throw SCStreamError(.noCaptureSource)
      }
      return try await withCheckedThrowingContinuation {
        pending = $0
        started.fulfill()
      }
    }
    let original = Task { await model.start() }
    await fulfillment(of: [started], timeout: 2)
    await model.displayChanged()
    pending?.resume(throwing: SCStreamError(.userStopped))
    await original.value
    XCTAssertEqual(model.state, .waitingForDisplay)
    await fulfillment(of: [retried], timeout: 3)
    await model.stop()
  }

  @MainActor
  func testLostSourceAndDisplayChangesCoalesceIntoOneRetry() async {
    let retried = expectation(description: "Display discovery retried")
    var attempts = 0
    let model = AppModel(hasAccess: { true }) {
      attempts += 1
      if attempts == 2 { retried.fulfill() }
      throw NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.noCaptureSource.rawValue)
    }
    await model.start()
    XCTAssertEqual(model.state, .waitingForDisplay)
    await model.displayChanged()
    await model.displayChanged()
    await fulfillment(of: [retried], timeout: 3)
    XCTAssertEqual(attempts, 2)
    XCTAssertEqual(model.state, .waitingForDisplay)
    await model.stop()
  }

  @MainActor
  func testManualPauseCancelsRetryAndIgnoresLaterDisplayChanges() async throws {
    var attempts = 0
    let model = AppModel(hasAccess: { true }) {
      attempts += 1
      throw SCStreamError(.noDisplayList)
    }
    await model.start()
    XCTAssertEqual(model.state, .waitingForDisplay)
    await model.stop()
    await model.displayChanged()
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertEqual(model.state, .paused)
    XCTAssertEqual(attempts, 1)
  }
}
