import ScreenCaptureKit
import XCTest

@testable import BackToBug

final class DisplaySwitcherTests: XCTestCase {
  private let two = [DisplayChoice(id: 1, name: "Built-in"), DisplayChoice(id: 2, name: "Dell")]

  func testTargetIsMarkedWithTextAndOthersOfferToStartWhenPaused() {
    let rows = DisplaySwitcher.rows(displays: two, selectedID: 2, mainID: 1, state: .recording)
    XCTAssertEqual(rows.map(\.isTarget), [false, true])
    XCTAssertEqual(rows[1].caption, "Recording")
    XCTAssertNil(rows[0].caption)
    let paused = DisplaySwitcher.rows(displays: two, selectedID: 2, mainID: 1, state: .paused)
    XCTAssertEqual(paused[1].caption, "Paused")
    XCTAssertEqual(paused[0].caption, "Start recording here")
  }

  func testFollowingMainDisplayMarksMainAndSaysSo() {
    let rows = DisplaySwitcher.rows(displays: two, selectedID: 0, mainID: 1, state: .recording)
    XCTAssertEqual(rows.map(\.isTarget), [true, false])
    XCTAssertEqual(rows[0].caption, "Recording · follows main display")
  }

  func testDuplicateNamesGetStableDistinctTitles() {
    let same = [
      DisplayChoice(id: 9, name: "LG"), DisplayChoice(id: 4, name: "LG"),
      DisplayChoice(id: 5, name: "Built-in"),
    ]
    let rows = DisplaySwitcher.rows(displays: same, selectedID: 9, mainID: 5, state: .recording)
    XCTAssertEqual(rows.map(\.title), ["LG (2)", "LG (1)", "Built-in"])
  }

  @MainActor
  private func model(
    displays: [DisplayChoice], selected: UInt32 = 0, attempts: @escaping () throws -> Void
  ) -> (AppModel, () -> AppSettings?) {
    var saved: AppSettings?
    var settings = AppSettings()
    settings.displayID = selected
    let model = AppModel(
      settings: settings, hasAccess: { true },
      loadContent: {
        try attempts()
        throw SCStreamError(.noCaptureSource)
      },
      loadClips: { _ in [] }, screenChoices: { displays }, mainDisplayID: { 1 },
      persistSettings: { saved = $0 })
    model.refreshDisplays()
    return (model, { saved })
  }

  @MainActor
  func testSingleDisplayKeepsCompactLayoutAndSize() {
    let (model, _) = model(displays: [two[0]]) {}
    XCTAssertFalse(model.showsDisplaySwitcher)
    XCTAssertEqual(model.panelHeight, AppModel.basePanelHeight)
  }

  @MainActor
  func testMultipleDisplaysShowSwitcherAndGrowPanel() {
    let (model, _) = model(displays: two) {}
    XCTAssertTrue(model.showsDisplaySwitcher)
    XCTAssertGreaterThan(model.panelHeight, AppModel.basePanelHeight)
  }

  @MainActor
  func testQuickSwitchPreservesMultiDisplaySelection() async {
    var settings = AppSettings()
    settings.displayID = 1
    settings.additionalDisplayIDs = [2]
    let model = AppModel(
      settings: settings, hasAccess: { true }, loadContent: { throw SCStreamError(.noCaptureSource) },
      screenChoices: { self.two }, persistSettings: { _ in XCTFail("Unexpected settings change") })
    model.refreshDisplays()
    XCTAssertFalse(model.showsDisplaySwitcher)
    await model.selectDisplay(2)
    XCTAssertEqual(model.settings.recordingDisplayIDs, [1, 2])
    XCTAssertEqual(model.state, .paused)
  }

  @MainActor
  func testDisconnectedExplicitTargetStillShowsSwitcher() {
    let (model, _) = model(displays: [two[0]], selected: 7) {}
    XCTAssertTrue(model.targetUnavailable)
    XCTAssertTrue(model.showsDisplaySwitcher)
    XCTAssertEqual(model.displayRows.filter(\.isTarget).count, 0)
  }

  @MainActor
  func testClickingAnotherDisplayWhilePausedStartsThereExplicitly() async {
    var attempts = 0
    let (model, saved) = model(displays: two) { attempts += 1 }
    await model.selectDisplay(2)
    XCTAssertEqual(saved()?.displayID, 2)
    XCTAssertEqual(model.settings.displayID, 2)
    XCTAssertEqual(attempts, 1)
    XCTAssertTrue(model.state.wantsCapture)
    await model.stop()
  }

  @MainActor
  func testClickingActiveTargetDoesNotRestartOrChangeFollowSetting() async {
    var attempts = 0
    let (model, saved) = model(displays: two) { attempts += 1 }
    await model.start()  // lands in waitingForDisplay, which wants capture
    XCTAssertEqual(attempts, 1)
    await model.selectDisplay(1)
    XCTAssertEqual(attempts, 1)
    XCTAssertEqual(model.settings.displayID, 0)
    XCTAssertNil(saved())
    await model.stop()
  }

  @MainActor
  func testClickingAnotherDisplayWhileActiveRestartsThere() async {
    var attempts = 0
    let (model, _) = model(displays: two, selected: 1) {
      attempts += 1
      if attempts > 1 { throw SCStreamError(.userStopped) }
    }
    await model.start()
    await model.selectDisplay(2)
    XCTAssertEqual(model.settings.displayID, 2)
    XCTAssertEqual(attempts, 2)
    await model.stop()
  }

  @MainActor
  func testStaleOrUnknownDisplayIsIgnored() async {
    var attempts = 0
    let (model, saved) = model(displays: two) { attempts += 1 }
    await model.selectDisplay(99)
    XCTAssertEqual(attempts, 0)
    XCTAssertNil(saved())
    XCTAssertEqual(model.state, .paused)
  }

  @MainActor
  func testPauseDuringSwitchFromPausedDoesNotStartCapture() async {
    var attempts = 0
    weak var switchingModel: AppModel?
    var settings = AppSettings()
    settings.scriptControlEnabled = true
    let created = AppModel(
      settings: settings, hasAccess: { true },
      loadContent: {
        attempts += 1
        throw SCStreamError(.noCaptureSource)
      },
      loadClips: { _ in
        let reply = await switchingModel?.handle(.pause)
        XCTAssertEqual(reply?.state, "paused")
        return []
      },
      screenChoices: { self.two }, mainDisplayID: { 1 }, persistSettings: { _ in })
    switchingModel = created
    created.refreshDisplays()
    await created.selectDisplay(2)
    XCTAssertEqual(attempts, 0)
    XCTAssertEqual(created.state, .paused)
    XCTAssertEqual(created.settings.displayID, 2)
  }

  @MainActor
  func testPausedActiveTargetClickStartsExplicitlyWithoutChangingSettings() async {
    var attempts = 0
    let (model, saved) = model(displays: two) { attempts += 1 }
    await model.selectDisplay(1)
    XCTAssertEqual(attempts, 1)
    XCTAssertNil(saved())
    XCTAssertEqual(model.settings.displayID, 0)
    await model.stop()
  }
}
