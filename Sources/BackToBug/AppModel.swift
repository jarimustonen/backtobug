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
  var bufferedSeconds: Double { primary.bufferedSeconds }
  @Published private(set) var displays: [DisplayChoice] = []
  @Published private(set) var clips: [SavedClip] = []
  @Published private(set) var isSaving = false
  @Published private(set) var operationError: String?
  var errorMessage: String? {
    get {
      if let operationError { return operationError }
      return recordings.compactMap { recording in
        recording.errorMessage.map {
          recordings.count == 1 ? $0 : "\(displayTitle(recording.id)): \($0)"
        }
      }.first
    }
    set {
      operationError = newValue
      if newValue == nil { for recording in recordings { recording.errorMessage = nil } }
    }
  }
  @Published var savedMessage: String?
  @Published var shortcutAvailable = true
  @Published var loginEnabled = SMAppService.mainApp.status == .enabled
  let shortcut = Shortcut()
  var onSave: (() -> Void)?
  var onEdit: ((URL) -> Void)?
  var exporting = 0
  private(set) var recordings: [DisplayRecording] = []
  private var primary: DisplayRecording { recordings[0] }
  var quietSeconds: Int? { primary.quietSeconds }
  var bufferContainsGap: Bool { primary.bufferContainsGap }
  private var generation = UUID()
  private var clipsOperation = UUID()
  private var timer: Timer?
  private var resumeAfterSleep = false
  private var observers: [NSObjectProtocol] = []
  private let loadClips: (URL) async -> [SavedClip]
  private let screenChoices: () -> [DisplayChoice]
  private let mainDisplayID: () -> UInt32
  @Published private(set) var isSwitchingDisplay = false
  private let persistSettings: (AppSettings) -> Void
  private let hasAccess: () -> Bool
  private let loadContent: () async throws -> SCShareableContent

  init(
    settings: AppSettings = .load(),
    hasAccess: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
    loadContent: @escaping () async throws -> SCShareableContent = {
      try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    },
    loadClips: @escaping (URL) async -> [SavedClip] = AppModel.recentClips,
    screenChoices: @escaping () -> [DisplayChoice] = AppModel.currentScreens,
    mainDisplayID: @escaping () -> UInt32 = { CGMainDisplayID() },
    persistSettings: @escaping (AppSettings) -> Void = { $0.persist() }
  ) {
    self.loadClips = loadClips
    self.screenChoices = screenChoices
    self.mainDisplayID = mainDisplayID
    self.persistSettings = persistSettings
    self.settings = settings
    self.hasAccess = hasAccess
    self.loadContent = loadContent
    configureRecordings(settings)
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

  var showsDisplaySwitcher: Bool { recordings.count == 1 && (displays.count > 1 || targetUnavailable) }

  /// One click on a display button: switch there now, or start there when paused.
  func selectDisplay(_ id: UInt32) async {
    guard recordings.count == 1, state != .permission, !isSavingOrSwitching,
      displays.contains(where: { $0.id == id })
    else { return }
    let current = settings.displayID == 0 ? mainDisplayID() : settings.displayID
    let wasCapturing = state.wantsCapture
    if id == current && wasCapturing { return }
    isSwitchingDisplay = true
    defer { isSwitchingDisplay = false }
    if id != current {
      var next = settings
      next.displayID = id
      let operation = UUID()
      guard await apply(next, operation: operation), generation == operation else { return }
    }
    if !wasCapturing && state == .paused { await start() }
  }

  private var isSavingOrSwitching: Bool { isSaving || isSwitchingDisplay }

  var isBusy: Bool { state == .starting }
  var canSave: Bool { primary.state == .recording && bufferedSeconds > 0 && !isSaving }
  var displayName: String { displayTitle(primary.sourceID) }

  func prepare() {
    shortcut.action = { [weak self] in self?.saveReplay() }
    shortcutAvailable = shortcut.register(
      key: settings.shortcutKey, modifiers: settings.shortcutModifiers)
    refreshDisplays()
    if !hasAccess() { for recording in recordings { recording.clear(state: .permission) } }
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        for recording in self.recordings { recording.refreshStatistics() }
        if self.state == .recording { self.objectWillChange.send() }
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
              for recording in self.recordings { recording.recordCaptureEvent(name.rawValue) }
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

  @discardableResult
  private func configureRecordings(_ value: AppSettings, replace: Bool = false) -> [Task<
    Void, Never
  >] {
    let ids = value.recordingDisplayIDs
    let limit = ReplayBuffer.defaultByteLimit / ids.count
    let previous = recordings
    recordings = ids.map { id in
      if !replace, let existing = previous.first(where: { $0.followsSameDisplay(as: id) }) {
        existing.configure(id: id, byteLimit: limit)
        return existing
      }
      let recording = DisplayRecording(
        id: id, settings: value, byteLimit: limit,
        hasAccess: hasAccess, loadContent: loadContent)
      recording.changed = { [weak self, weak recording] in
        guard let self, let recording, self.recordings.contains(where: { $0 === recording }) else {
          return
        }
        self.updateState()
      }
      recording.permissionDenied = { [weak self] in self?.permissionDenied() }
      return recording
    }
    let removed = previous.filter { old in !recordings.contains(where: { $0 === old }) }
    let stops = removed.compactMap { $0.clear() }
    updateState()
    return stops
  }

  private func updateState() {
    let states = recordings.map(\.state)
    state =
      [.recording, .starting, .reconnecting, .waitingForDisplay, .permission]
      .first(where: states.contains) ?? .paused
  }

  func displayChanged() async {
    refreshDisplays()
    let operation = generation
    for recording in recordings {
      guard generation == operation else { return }
      await recording.displayChanged()
    }
  }

  private static let permissionInstructions =
    "Allow Back to Bug in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."

  private func permissionDenied() {
    generation = UUID()
    for recording in recordings { recording.clear(state: .permission) }
    errorMessage = Self.permissionInstructions
  }

  func start(requestAccess: Bool = false) async {
    operationError = nil
    if requestAccess && !hasAccess() {
      PermissionSetup.begin()
      let operation = generation
      await primary.beginStart(requestAccess: true)?.value
      guard generation == operation, hasAccess() else { return }
    }
    await startRecordings(recordings)
  }

  private func startRecordings(_ targets: [DisplayRecording], after stops: [Task<Void, Never>] = [])
    async
  {
    let starts = targets.compactMap { $0.beginStart(manual: true, after: stops) }
    for task in starts { await task.value }
  }

  func stop() async {
    generation = UUID()
    let stops = recordings.compactMap { $0.clear() }
    for stop in stops { await stop.value }
  }

  func toggleRecording() {
    resumeAfterSleep = false
    Task {
      if state.wantsCapture {
        operationError = nil
        await stop()
      } else {
        await start()
      }
    }
  }

  func displayTitle(_ id: UInt32) -> String {
    DisplaySwitcher.titles(displays)[id == 0 ? mainDisplayID() : id]
      ?? (id == 0 ? "Main display" : "Display \(id)")
  }

  func saveReplay() { Task { _ = await saveReplays([primary]) } }

  private func displayReport(_ recording: DisplayRecording) -> DisplayReport {
    DisplayReport(
      id: recording.sourceID,
      name: displayTitle(recording.sourceID), isDefault: recording === primary,
      state: recording.state.rawValue, bufferedSeconds: recording.bufferedSeconds,
      bufferAgeSeconds: recording.engine?.currentActivity.videoAt.map {
        max(0, ProcessInfo.processInfo.systemUptime - $0)
      },
      containsCaptureGap: recording.bufferContainsGap, lastCaptureEvent: recording.lastCaptureEvent,
      error: recording.errorMessage)
  }

  @discardableResult
  func saveReplays(_ targets: [DisplayRecording], all: Bool = false) async -> ControlReport {
    guard state != .permission else { return report(.save, error: Self.permissionInstructions) }
    guard !isSaving else { return report(.save, error: "A replay is already being saved.") }
    guard hasAccess() else {
      permissionDenied()
      return report(.save, error: Self.permissionInstructions)
    }
    guard sessionIsUnlocked else {
      if state.wantsCapture {
        for recording in recordings { recording.recordCaptureEvent("Session locked or inactive") }
        resumeAfterSleep = true
        await stop()
      }
      return report(.save, error: "The recording session is locked or inactive.")
    }
    isSaving = true
    defer { isSaving = false }
    operationError = nil
    savedMessage = nil
    let folder = URL(fileURLWithPath: settings.folderPath, isDirectory: true)
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let prefix = "Back to Bug \(formatter.string(from: Date())) \(UUID().uuidString.prefix(6))"
    let exports = targets.map { recording in
      let info = displayReport(recording)
      let capture = recordings.contains(where: { $0 === recording }) ? recording.engine : nil
      let label = info.name.components(
        separatedBy: CharacterSet(charactersIn: "/:").union(.controlCharacters)
      ).joined(separator: "-")
      let suffix =
        recordings.count > 1 ? " \(info.id) — \(String(label.unicodeScalars.prefix(40)))" : ""
      let url = folder.appendingPathComponent(prefix + suffix + ".mp4")
      return Task {
        var output = info
        guard info.state == RecorderState.recording.rawValue, let capture else {
          output.error = info.error ?? "Recording is \(recording.state.label.lowercased())."
          return output
        }
        do {
          let (snapshot, confirmed, gap) = try await capture.snapshot()
          output.bufferAgeSeconds = max(0, ProcessInfo.processInfo.systemUptime - confirmed)
          output.containsCaptureGap = gap
          try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await ReplayExporter.save(snapshot, to: url)
          }.value
          output.path = url.path
          output.seconds = snapshot.duration
        } catch { output.error = error.localizedDescription }
        return output
      }
    }
    var results: [DisplayReport] = []
    for export in exports { results.append(await export.value) }
    let saved = results.filter { $0.path != nil }
    if let duration = saved.first?.seconds {
      savedMessage =
        saved.count == 1 ? "Saved \(replayLengthLabel(duration))" : "Saved \(saved.count) replays"
      await refreshClips()
      onSave?()
    }
    let failures = results.compactMap { result in
      result.error.map { results.count == 1 ? $0 : "\(result.name): \($0)" }
    }
    let error =
      results.isEmpty
      ? "Nothing is buffered yet." : (failures.isEmpty ? nil : failures.joined(separator: "\n"))
    operationError = error
    var response = report(.save, display: results.first, error: error)
    if all || results.count > 1 {
      response.path = nil
      response.seconds = nil
    }
    response.displays = results
    return response
  }

  private func report(_ command: RemoteCommand, display: DisplayReport? = nil, error: String? = nil)
    -> ControlReport
  {
    let info = display ?? displayReport(primary)
    return ControlReport(
      command: command, status: error == nil ? "ok" : "error",
      state: info.state, bufferedSeconds: info.bufferedSeconds,
      bufferAgeSeconds: info.bufferAgeSeconds, containsCaptureGap: info.containsCaptureGap,
      lastCaptureEvent: info.lastCaptureEvent, path: info.path, seconds: info.seconds,
      error: error, displays: command == .save ? nil : recordings.map(displayReport))
  }

  private var sessionIsUnlocked: Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?[kCGSessionOnConsoleKey as String] as? Bool == true
      && session?["CGSSessionScreenIsLocked"] as? Bool != true
  }

  func handle(_ command: RemoteCommand, target: SaveTarget = .primary) async -> ControlReport {
    guard settings.scriptControlEnabled else {
      return ControlReport(
        command: command, status: "error", error: "Enable Allow script control in Settings first.")
    }
    switch command {
    case .save:
      switch target {
      case .primary: return await saveReplays([primary])
      case .all: return await saveReplays(recordings, all: true)
      case .display(let id):
        guard
          let recording = recordings.first(where: { $0.sourceID == id }
          )
        else {
          return report(
            .save,
            error: "Display \(id) is not selected for recording. Check status for display IDs.")
        }
        return await saveReplays([recording])
      }
    case .status: break
    case .start:
      let inactive = recordings.filter {
        !$0.state.wantsCapture || $0.waitingWithoutRetry
      }
      if inactive.isEmpty { break }
      guard sessionIsUnlocked, CGDisplayIsAsleep(CGMainDisplayID()) == 0
      else {
        return report(
          command, error: "Unlock this Mac and wake its display before starting recording.")
      }
      operationError = nil
      await startRecordings(inactive)
      if let failed = recordings.first(where: { !$0.state.wantsCapture }) {
        return report(
          command, error: errorMessage ?? "\(displayTitle(failed.id)): \(failed.state.label).")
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

  func apply(_ value: AppSettings, operation: UUID = UUID()) async -> Bool {
    let shortcutChanged =
      value.shortcutKey != settings.shortcutKey
      || value.shortcutModifiers != settings.shortcutModifiers
    if shortcutChanged || !shortcutAvailable {
      let registered = shortcut.register(key: value.shortcutKey, modifiers: value.shortcutModifiers)
      if shortcutChanged && !registered { return false }
      shortcutAvailable = registered
    }
    let wasRecording = state.wantsCapture
    let captureChanged =
      settings.duration != value.duration
      || settings.quality != value.quality || settings.fps != value.fps
      || settings.showsCursor != value.showsCursor || settings.showsClicks != value.showsClicks
    let targetsChanged = settings.recordingDisplayIDs != value.recordingDisplayIDs
    settings = value
    persistSettings(value)
    if captureChanged || targetsChanged {
      generation = operation
      let previous = recordings
      let stops = configureRecordings(value, replace: captureChanged)
      let added = recordings.filter { target in !previous.contains(where: { $0 === target }) }
      if wasRecording {
        await startRecordings(added, after: stops)
      } else if !hasAccess() {
        permissionDenied()
      }
      for stop in stops { await stop.value }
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
    let result = await loadClips(folder)
    guard clipsOperation == operation && folder.path == settings.folderPath else { return }
    clips = result
  }

  nonisolated static func recentClips(in folder: URL) async -> [SavedClip] {
    await Task.detached(priority: .utility) {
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
