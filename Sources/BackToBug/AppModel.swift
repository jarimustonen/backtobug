import AppKit
import Combine
import ReplayCore
import ScreenCaptureKit
import ServiceManagement
import os

enum RecorderState: String {
  case permission, paused, starting, waitingForDisplay, reconnecting, recording

  var wantsCapture: Bool {
    self == .recording || self == .starting || self == .waitingForDisplay || self == .reconnecting
  }

  var label: String {
    switch self {
    case .permission: return "Set up"
    case .paused: return "Paused"
    case .starting: return "Starting"
    case .waitingForDisplay: return "Waiting for display"
    case .reconnecting: return "Reconnecting"
    case .recording: return "Recording"
    }
  }
}

struct CaptureRetries {
  static let delays: ArraySlice<Int> = [500, 1000, 2000, 4000, 8000]
  private var remaining = delays
  private var recordingSince: TimeInterval?

  mutating func recordingStarted(now: TimeInterval) {
    recordingSince = now
  }

  // A stream can start successfully and immediately lose its connection again.
  mutating func recordingEnded(now: TimeInterval) {
    if let recordingSince, now - recordingSince >= 30 { self = CaptureRetries() }
    recordingSince = nil
  }

  mutating func nextDelay() -> Int? { remaining.popFirst() }
}

private struct CaptureDisplay: Equatable {
  let id: CGDirectDisplayID
  let width: Int
  let height: Int
  let pixelWidth: Int
  let pixelHeight: Int
  let rotation: Double
  let mirror: CGDirectDisplayID

  init?(_ id: CGDirectDisplayID) {
    guard CGDisplayIsActive(id) != 0, let mode = CGDisplayCopyDisplayMode(id) else { return nil }
    self.id = id
    width = mode.width
    height = mode.height
    pixelWidth = mode.pixelWidth
    pixelHeight = mode.pixelHeight
    rotation = CGDisplayRotation(id)
    mirror = CGDisplayMirrorsDisplay(id)
  }
}

struct DisplayChoice: Identifiable {
  let id: UInt32
  let name: String
}

struct DisplayRow: Identifiable, Equatable {
  let id: UInt32
  let title: String
  let isTarget: Bool
  let caption: String?
}

enum DisplaySwitcher {
  // Equal names get a stable number, ordered by display ID, so every button stays distinct.
  static func titles(_ choices: [DisplayChoice]) -> [UInt32: String] {
    var result: [UInt32: String] = [:]
    for (name, group) in Dictionary(grouping: choices, by: \.name) {
      let ordered = group.sorted { $0.id < $1.id }
      for (index, choice) in ordered.enumerated() {
        result[choice.id] = ordered.count > 1 ? "\(name) (\(index + 1))" : name
      }
    }
    return result
  }

  static func rows(
    displays: [DisplayChoice], selectedID: UInt32, mainID: UInt32, state: RecorderState
  ) -> [DisplayRow] {
    let target = selectedID == 0 ? mainID : selectedID
    let titles = titles(displays)
    return displays.map { choice in
      let isTarget = choice.id == target
      let caption: String?
      if isTarget {
        let base = state.label
        caption = selectedID == 0 ? "\(base) · follows main display" : base
      } else {
        caption = state == .paused ? "Start recording here" : nil
      }
      return DisplayRow(
        id: choice.id, title: titles[choice.id] ?? choice.name, isTarget: isTarget,
        caption: caption)
    }
  }
}

struct SavedClip: Identifiable, Hashable {
  let url: URL
  let date: Date
  let bytes: Int
  var id: URL { url }
}

func replayLengthLabel(_ seconds: Double, width: Duration.UnitsFormatStyle.UnitWidth = .wide)
  -> String
{
  let duration = Duration.seconds(max(1, Int(seconds)))
  let label = duration.formatted(.units(allowed: [.seconds], width: width))
  return seconds < 1 ? "<\(label)" : label
}

@MainActor
final class AppModel: ObservableObject {
  @Published private(set) var settings: AppSettings
  @Published private(set) var state: RecorderState = .paused
  @Published private(set) var bufferedSeconds = 0.0
  @Published private(set) var displays: [DisplayChoice] = []
  @Published private(set) var clips: [SavedClip] = []
  @Published private(set) var isSaving = false
  @Published var errorMessage: String?
  @Published var savedMessage: String?
  @Published var shortcutAvailable = true
  @Published var loginEnabled = SMAppService.mainApp.status == .enabled
  let shortcut = Shortcut()
  var onSave: (() -> Void)?
  var onEdit: ((URL) -> Void)?
  var exporting = 0
  private var engine: CaptureEngine?
  private var generation = UUID()
  private var clipsOperation = UUID()
  private var timer: Timer?
  private var resumeAfterSleep = false
  private var capturingDisplay: CaptureDisplay?
  private var lastCaptureEvent: CaptureEvent?
  @Published private(set) var quietSeconds: Int?
  @Published private(set) var bufferContainsGap = false
  private let captureLog = Logger(subsystem: "app.backtobug.mac", category: "capture")
  private var retry: Task<Void, Never>?
  private var stopping: Task<Void, Never>?
  private var displayRetries = CaptureRetries.delays
  private var connectionRetries = CaptureRetries()
  private var observers: [NSObjectProtocol] = []
  private let hasAccess: () -> Bool
  private let loadContent: () async throws -> SCShareableContent
  private let screenChoices: () -> [DisplayChoice]
  private let mainDisplayID: () -> UInt32
  private let persistSettings: (AppSettings) -> Void
  @Published private(set) var isSwitchingDisplay = false

  init(
    settings: AppSettings = .load(),
    hasAccess: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
    loadContent: @escaping () async throws -> SCShareableContent = {
      try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    },
    screenChoices: @escaping () -> [DisplayChoice] = AppModel.currentScreens,
    mainDisplayID: @escaping () -> UInt32 = { CGMainDisplayID() },
    persistSettings: @escaping (AppSettings) -> Void = { $0.persist() }
  ) {
    self.settings = settings
    self.hasAccess = hasAccess
    self.loadContent = loadContent
    self.screenChoices = screenChoices
    self.mainDisplayID = mainDisplayID
    self.persistSettings = persistSettings
  }

  nonisolated static func currentScreens() -> [DisplayChoice] {
    NSScreen.screens.compactMap { screen in
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      else { return nil }
      return DisplayChoice(id: id.uint32Value, name: screen.localizedName)
    }
  }

  func refreshDisplays() { displays = screenChoices() }

  var displayRows: [DisplayRow] {
    DisplaySwitcher.rows(
      displays: displays, selectedID: settings.displayID, mainID: mainDisplayID(), state: state)
  }

  /// An explicitly chosen display that is no longer connected.
  var targetUnavailable: Bool {
    settings.displayID != 0 && !displays.contains { $0.id == settings.displayID }
  }

  nonisolated static let basePanelHeight: CGFloat = 590
  nonisolated static let maxVisibleDisplayRows = 4

  nonisolated static func switcherRowsHeight(_ count: Int) -> CGFloat {
    CGFloat(min(max(count, 1), maxVisibleDisplayRows)) * 34
  }

  /// The compact layout keeps its size; the switcher grows the panel instead of squeezing replays.
  var panelHeight: CGFloat {
    guard showsDisplaySwitcher else { return Self.basePanelHeight }
    let extra = Self.switcherRowsHeight(displays.count) + 12 + (targetUnavailable ? 32 : 0)
    return Self.basePanelHeight + extra
  }

  var showsDisplaySwitcher: Bool { displays.count > 1 || targetUnavailable }

  /// One click on a display button: switch there now, or start there when paused.
  func selectDisplay(_ id: UInt32) async {
    guard state != .permission, !isSavingOrSwitching, displays.contains(where: { $0.id == id })
    else { return }
    let current = settings.displayID == 0 ? mainDisplayID() : settings.displayID
    let wasCapturing = state.wantsCapture
    if id == current && wasCapturing { return }
    // A pause (`btb pause`, the menu button) while `apply` awaits replaces `generation`; starting
    // afterwards would undo it.
    let launchGeneration = generation
    isSwitchingDisplay = true
    defer { isSwitchingDisplay = false }
    if id != current {
      var next = settings
      next.displayID = id
      guard await apply(next) else { return }
    }
    if !wasCapturing && !state.wantsCapture && generation == launchGeneration { await start() }
  }

  private var isSavingOrSwitching: Bool { isSaving || isSwitchingDisplay }

  var isBusy: Bool { state == .starting }
  var canSave: Bool { state == .recording && bufferedSeconds > 0 && !isSaving }
  var displayName: String {
    let wanted = settings.displayID == 0 ? mainDisplayID() : settings.displayID
    return DisplaySwitcher.titles(displays)[wanted]
      ?? (settings.displayID == 0 ? "Main display" : "Selected display unavailable")
  }

  func prepare() {
    shortcut.action = { [weak self] in self?.saveReplay() }
    shortcutAvailable = shortcut.register(
      key: settings.shortcutKey, modifiers: settings.shortcutModifiers)
    state = hasAccess() ? .paused : .permission
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, let engine = self.engine else { return }
        let statistics = engine.buffer.statistics
        self.bufferedSeconds = statistics.duration
        let now = ProcessInfo.processInfo.systemUptime
        let activity = engine.currentActivity
        self.bufferContainsGap = activity.containsGap(since: statistics.start)
        let age = now - (activity.videoAt ?? activity.callbackAt ?? activity.startedAt)
        let quiet = age >= CaptureTimeline.quietInterval ? Int(age) : nil
        if self.quietSeconds == nil && quiet != nil {
          self.recordCaptureEvent("Waiting for screen updates")
        }
        if self.quietSeconds != quiet { self.quietSeconds = quiet }
      }
    }
    let center = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          Task { @MainActor in
            guard let self else { return }
            if self.state.wantsCapture {
              self.recordCaptureEvent(name.rawValue)
              self.resumeAfterSleep = true
              await self.stop()
            }
          }
        })
    }
    for name in [
      NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
      NSWorkspace.screensDidWakeNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          Task { @MainActor in
            guard let self, self.resumeAfterSleep else { return }
            self.resumeAfterSleep = false
            await self.start()
          }
        })
    }
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          await self?.displayChanged()
        }
      })
    let launchOperation = generation
    Task {
      await refreshClips()
      if generation == launchOperation && state == .paused && settings.autoStart { await start() }
    }
  }

  func displayChanged() async {
    refreshDisplays()
    guard state.wantsCapture else { return }
    let selected = settings.displayID == 0 ? CGMainDisplayID() : settings.displayID
    if state == .recording, let capturingDisplay, capturingDisplay == CaptureDisplay(selected) {
      captureLog.info("Screen parameters changed; selected display unchanged")
      return
    }
    recordCaptureEvent(
      state == .recording
        ? "Selected display changed" : "Screen parameters changed during recovery or startup")
    displayRetries = CaptureRetries.delays
    await waitForDisplay()
  }

  // The stream can lose its source before AppKit reports the new display layout.
  private func waitForDisplay() async {
    connectionRetries.recordingEnded(now: ProcessInfo.processInfo.systemUptime)
    guard let delay = displayRetries.popFirst() else {
      errorMessage = "Waiting for a display to connect. Pause and resume to retry now."
      await tearDown(operation: UUID(), state: .waitingForDisplay)
      return
    }
    await scheduleRetry(after: delay, state: .waitingForDisplay)
  }

  private func scheduleRetry(after delay: Int, state: RecorderState) async {
    let operation = UUID()
    errorMessage = nil
    await tearDown(operation: operation, state: state)
    guard generation == operation else { return }
    retry = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(delay))
      guard !Task.isCancelled, let self, self.generation == operation else { return }
      self.retry = nil
      await self.start()
    }
  }

  private func recordCaptureEvent(_ reason: String) {
    recordCaptureEvent(CaptureEvent(reason: reason, activity: engine?.currentActivity))
  }

  private func recordCaptureEvent(_ event: CaptureEvent) {
    lastCaptureEvent = event
    let age = event.callbackAgeSeconds.map { String(format: "%.2f", $0) } ?? "unknown"
    captureLog.notice(
      "\(event.reason, privacy: .public); callback age (s): \(age, privacy: .public); frame: \(event.lastFrameStatus ?? "unknown", privacy: .public)"
    )
  }

  private func captureFailed(_ error: Error) async {
    let nsError = error as NSError
    recordCaptureEvent("Capture error \(nsError.domain) (\(nsError.code))")
    guard hasAccess() else {
      await permissionDenied()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    if nsError.domain == SCStreamErrorDomain {
      switch SCStreamError.Code(rawValue: nsError.code) {
      case .noCaptureSource, .noDisplayList, .noWindowList, .failedToStart:
        await waitForDisplay()
        return
      case .failedApplicationConnectionInterrupted, .failedApplicationConnectionInvalid:
        connectionRetries.recordingEnded(now: now)
        if let delay = connectionRetries.nextDelay() {
          await scheduleRetry(after: delay, state: .reconnecting)
          return
        }
      default: break
      }
    }
    errorMessage = error.localizedDescription
    await tearDown(operation: UUID(), state: .paused)
  }

  private func permissionDenied() async {
    errorMessage = Self.permissionInstructions
    await tearDown(operation: UUID(), state: .permission)
  }

  private static let permissionInstructions =
    "Allow Back to Bug in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."

  func start(requestAccess: Bool = false) async {
    guard state != .starting && state != .recording else { return }
    if !state.wantsCapture {
      displayRetries = CaptureRetries.delays
      connectionRetries = CaptureRetries()
    }
    state = .starting
    errorMessage = nil
    let operation = UUID()
    generation = operation
    await stopping?.value
    guard generation == operation else { return }
    if requestAccess && !hasAccess() { PermissionSetup.begin() }
    if !requestAccess && !hasAccess() {
      await permissionDenied()
      return
    }
    do {
      let content = try await loadContent()
      guard generation == operation else { return }
      displays = content.displays.map { display in
        let screen = NSScreen.screens.first {
          ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            == display.displayID
        }
        return DisplayChoice(
          id: display.displayID, name: screen?.localizedName ?? "Display \(display.displayID)")
      }
      let wantedID = settings.displayID == 0 ? CGMainDisplayID() : settings.displayID
      guard let display = content.displays.first(where: { $0.displayID == wantedID }) else {
        recordCaptureEvent("Selected display unavailable")
        await waitForDisplay()
        return
      }
      capturingDisplay = CaptureDisplay(wantedID)
      let capture = CaptureEngine(
        duration: settings.duration,
        onBufferCleared: { [weak self] event in
          Task { @MainActor in
            guard let self, self.generation == operation else { return }
            self.recordCaptureEvent(event)
          }
        }
      ) { [weak self] error in
        Task { @MainActor in
          guard let self, self.generation == operation else { return }
          await self.captureFailed(error)
        }
      }
      engine = capture
      let excluded = content.applications.filter {
        $0.bundleIdentifier == Bundle.main.bundleIdentifier
      }
      try await capture.start(display: display, applications: excluded, settings: settings)
      guard generation == operation else {
        await capture.stop()
        return
      }
      displayRetries = CaptureRetries.delays
      connectionRetries.recordingStarted(now: ProcessInfo.processInfo.systemUptime)
      state = .recording
      PermissionSetup.finish()
    } catch {
      guard generation == operation else { return }
      await captureFailed(error)
    }
  }

  private func tearDown(operation: UUID, state nextState: RecorderState) async {
    retry?.cancel()
    retry = nil
    generation = operation
    if let capture = engine {
      stopping = Task { await capture.stop() }
    }
    engine = nil
    quietSeconds = nil
    bufferContainsGap = false
    capturingDisplay = nil
    state = nextState
    bufferedSeconds = 0
    await stopping?.value
    if generation == operation { stopping = nil }
  }

  func stop(restart: Bool = false) async {
    let operation = UUID()
    await tearDown(operation: operation, state: restart ? .starting : .paused)
    if restart && generation == operation {
      state = .paused
      await start()
    }
  }

  func toggleRecording() {
    resumeAfterSleep = false
    Task {
      if state.wantsCapture {
        errorMessage = nil
        await stop()
      } else {
        await start()
      }
    }
  }

  func saveReplay() { Task { _ = await saveBufferedReplay() } }

  private func saveBufferedReplay() async -> ControlReport {
    guard state != .permission else { return report(.save, error: Self.permissionInstructions) }
    guard canSave, let capture = engine else {
      let reason =
        isSaving
        ? "A replay is already being saved."
        : state != .recording
          ? "Recording is \(state.label.lowercased())."
          : "Nothing is buffered yet. Try again in a few seconds."
      return report(.save, error: reason)
    }
    guard hasAccess() else {
      await permissionDenied()
      return report(.save, error: "Screen recording permission is required.")
    }
    guard sessionIsUnlocked else {
      recordCaptureEvent("Session locked or inactive")
      resumeAfterSleep = true
      await stop()
      return report(.save, error: "The recording session is locked or inactive.")
    }
    isSaving = true
    defer { isSaving = false }
    errorMessage = nil
    savedMessage = nil
    let folder = URL(fileURLWithPath: settings.folderPath, isDirectory: true)
    do {
      let (snapshot, confirmed, containsGap) = try await capture.snapshot()
      let age = max(0, ProcessInfo.processInfo.systemUptime - confirmed)
      let url = try await Task.detached(priority: .userInitiated) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name =
          "Back to Bug \(formatter.string(from: Date())) \(UUID().uuidString.prefix(6)).mp4"
        let url = folder.appendingPathComponent(name)
        try await ReplayExporter.save(snapshot, to: url)
        return url
      }.value
      savedMessage = "Saved \(replayLengthLabel(snapshot.duration))"
      await refreshClips()
      onSave?()
      return report(
        .save, path: url.path, seconds: snapshot.duration, age: age, containsGap: containsGap)
    } catch {
      errorMessage = error.localizedDescription
      return report(.save, error: error.localizedDescription)
    }
  }

  private func report(
    _ command: RemoteCommand, path: String? = nil, seconds: Double? = nil, age: Double? = nil,
    containsGap: Bool? = nil, error: String? = nil
  ) -> ControlReport {
    ControlReport(
      command: command, status: error == nil ? "ok" : "error",
      state: state.rawValue, bufferedSeconds: bufferedSeconds,
      bufferAgeSeconds: age
        ?? engine?.currentActivity.videoAt.map { max(0, ProcessInfo.processInfo.systemUptime - $0) },
      containsCaptureGap: containsGap ?? bufferContainsGap, lastCaptureEvent: lastCaptureEvent,
      path: path, seconds: seconds,
      error: error)
  }

  private var sessionIsUnlocked: Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?[kCGSessionOnConsoleKey as String] as? Bool == true
      && session?["CGSSessionScreenIsLocked"] as? Bool != true
  }

  func handle(_ command: RemoteCommand) async -> ControlReport {
    guard settings.scriptControlEnabled else {
      return ControlReport(
        command: command, status: "error", error: "Enable Allow script control in Settings first.")
    }
    switch command {
    case .save: return await saveBufferedReplay()
    case .status: break
    case .start:
      if state.wantsCapture { break }
      guard sessionIsUnlocked, CGDisplayIsAsleep(CGMainDisplayID()) == 0
      else {
        return report(
          command, error: "Unlock this Mac and wake its display before starting recording.")
      }
      await start()
      guard state.wantsCapture else {
        return report(command, error: errorMessage ?? "Recording is \(state.label.lowercased()).")
      }
    case .pause:
      resumeAfterSleep = false
      if state == .permission { break }
      await stop()
      guard state == .paused else {
        return report(command, error: "Recording state changed during pause.")
      }
    }
    return report(command)
  }

  func apply(_ value: AppSettings) async -> Bool {
    let shortcutChanged =
      value.shortcutKey != settings.shortcutKey
      || value.shortcutModifiers != settings.shortcutModifiers
    if shortcutChanged || !shortcutAvailable {
      let registered = shortcut.register(key: value.shortcutKey, modifiers: value.shortcutModifiers)
      if shortcutChanged && !registered { return false }
      shortcutAvailable = registered
    }
    let wasRecording = state.wantsCapture
    let requiresRestart =
      settings.duration != value.duration || settings.displayID != value.displayID
      || settings.quality != value.quality || settings.fps != value.fps
      || settings.showsCursor != value.showsCursor || settings.showsClicks != value.showsClicks
    settings = value
    persistSettings(value)
    if requiresRestart && wasRecording {
      await stop(restart: true)
    }
    await refreshClips()
    return true
  }

  func setLoginEnabled(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      loginEnabled = SMAppService.mainApp.status == .enabled
      if enabled && !loginEnabled { SMAppService.openSystemSettingsLoginItems() }
    } catch { errorMessage = "Couldn’t change launch at login: \(error.localizedDescription)" }
  }

  func refreshClips() async {
    let operation = UUID()
    clipsOperation = operation
    let folder = URL(fileURLWithPath: settings.folderPath, isDirectory: true)
    let result = await Task.detached(priority: .utility) {
      let files =
        (try? FileManager.default.contentsOfDirectory(
          at: folder, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
          options: .skipsHiddenFiles)) ?? []
      return files.filter {
        $0.lastPathComponent.hasPrefix("Back to Bug ") && ReplayEdit.isReplayFile($0)
      }
      .compactMap { url -> SavedClip? in
        guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]) else {
          return nil
        }
        return SavedClip(
          url: url, date: values.creationDate ?? .distantPast, bytes: values.fileSize ?? 0)
      }.sorted { $0.date > $1.date }.prefix(3).map { $0 }
    }.value
    guard clipsOperation == operation && folder.path == settings.folderPath else { return }
    clips = result
  }

  func openFolder() {
    let url = URL(fileURLWithPath: settings.folderPath, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      NSWorkspace.shared.open(url)
    } catch { errorMessage = error.localizedDescription }
  }

  func openPermissions() {
    if !hasAccess() { PermissionSetup.begin() }
    NSWorkspace.shared.open(
      URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }

  func shutdown() async {
    timer?.invalidate()
    for observer in observers {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      NotificationCenter.default.removeObserver(observer)
    }
    await stop()
  }
}
