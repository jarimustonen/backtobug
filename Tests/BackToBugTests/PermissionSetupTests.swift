import XCTest

@testable import BackToBug

final class PermissionSetupTests: XCTestCase {
  func testRecentSetupReopensPanelOnceAcrossLaunches() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    XCTAssertFalse(PermissionSetup.consume(in: defaults))
    let start = Date()
    PermissionSetup.begin(in: defaults, now: start)
    let relaunched = try XCTUnwrap(UserDefaults(suiteName: suite))
    XCTAssertTrue(PermissionSetup.consume(in: relaunched, now: start.addingTimeInterval(30)))
    XCTAssertFalse(PermissionSetup.consume(in: relaunched, now: start.addingTimeInterval(31)))
  }

  func testAbandonedSetupDoesNotOpenPanelOnLaterLogin() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let start = Date()
    PermissionSetup.begin(in: defaults, now: start)
    XCTAssertFalse(PermissionSetup.consume(in: defaults, now: start.addingTimeInterval(3600)))
  }
}
