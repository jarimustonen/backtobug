import ScreenCaptureKit
import XCTest

@testable import BackToBug

final class ConnectionRecoveryTests: XCTestCase {
  func testShortLivedStreamsShareABoundedBackoff() {
    var retries = CaptureRetries()
    for (index, delay) in [500, 1000, 2000, 4000, 8000].enumerated() {
      let start = Double(index * 40)
      retries.recordingStarted(now: start)
      retries.recordingEnded(now: start + 29)
      XCTAssertEqual(retries.nextDelay(), delay)
    }
    XCTAssertNil(retries.nextDelay())
    retries.recordingStarted(now: 200)
    retries.recordingEnded(now: 230)
    XCTAssertEqual(retries.nextDelay(), 500)
  }

  @MainActor
  func testInterruptedConnectionRetriesDiscoveryAndHonorsUserStop() async {
    let retried = expectation(description: "Reconnected to capture service")
    var attempts = 0
    let model = AppModel(hasAccess: { true }) {
      attempts += 1
      if attempts == 1 { throw NSError(domain: SCStreamErrorDomain, code: -3805) }
      retried.fulfill()
      throw SCStreamError(.userStopped)
    }
    await model.start()
    XCTAssertEqual(model.state, .reconnecting)
    XCTAssertTrue(model.state.wantsCapture)
    XCTAssertNil(model.errorMessage)
    await fulfillment(of: [retried], timeout: 3)
    XCTAssertEqual(model.state, .paused)
    XCTAssertEqual(attempts, 2)
  }

  @MainActor
  func testStatusReportsTheReasonAfterACaptureError() async {
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    let model = AppModel(settings: settings, hasAccess: { true }) {
      throw SCStreamError(.failedApplicationConnectionInterrupted)
    }
    await model.start()
    let status = await model.handle(.status)
    XCTAssertEqual(status.state, "reconnecting")
    XCTAssertEqual(status.lastCaptureEvent?.reason, "Capture error \(SCStreamErrorDomain) (-3805)")
    await model.stop()
  }

  @MainActor
  func testPersistentConnectionFailuresPauseUntilManualResume() async {
    let model = AppModel(hasAccess: { true }) {
      throw SCStreamError(.failedApplicationConnectionInterrupted)
    }
    // Start each pending retry immediately instead of waiting for its timer.
    for _ in 0..<5 {
      await model.start()
      XCTAssertEqual(model.state, .reconnecting)
    }
    await model.start()
    XCTAssertEqual(model.state, .paused)
    XCTAssertNotNil(model.errorMessage)
    await model.start()
    XCTAssertEqual(model.state, .reconnecting)
    await model.stop()
  }

  @MainActor
  func testPauseCancelsReconnection() async throws {
    var attempts = 0
    let model = AppModel(hasAccess: { true }) {
      attempts += 1
      throw SCStreamError(.failedApplicationConnectionInvalid)
    }
    await model.start()
    XCTAssertEqual(model.state, .reconnecting)
    await model.stop()
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertEqual(model.state, .paused)
    XCTAssertEqual(attempts, 1)
  }

  @MainActor
  func testRevocationDuringBackoffPreventsRediscovery() async {
    var allowed = true
    var attempts = 0
    let model = AppModel(hasAccess: { allowed }) {
      attempts += 1
      throw SCStreamError(.failedApplicationConnectionInterrupted)
    }
    await model.start()
    XCTAssertEqual(model.state, .reconnecting)
    allowed = false
    await model.start()
    XCTAssertEqual(model.state, .permission)
    XCTAssertEqual(attempts, 1)
  }

  @MainActor
  func testNoRetryWithoutPermissionOrForUnrelatedErrors() async {
    let denied = AppModel(hasAccess: { false }) {
      XCTFail("Automatic start must wait for screen access before discovery")
      throw SCStreamError(.failedApplicationConnectionInterrupted)
    }
    await denied.start()
    XCTAssertEqual(denied.state, .permission)
    let unrelated = AppModel(hasAccess: { true }) {
      throw NSError(domain: "Other", code: -3805)
    }
    await unrelated.start()
    XCTAssertEqual(unrelated.state, .paused)
  }
}
