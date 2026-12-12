import AppKit
import Combine
import ReplayCore
import ScreenCaptureKit
import ServiceManagement

enum RecorderState {
  case permission, paused, starting, waitingForDisplay, recording

  var wantsCapture: Bool {
    self == .recording || self == .starting || self == .waitingForDisplay
  }

  var label: String {
    switch self {
    case .permission: return "Set up"
    case .paused: return "Paused"
    case .starting: return "Starting"
    case .waitingForDisplay: return "Waiting for display"
    case .recording: return "Recording"
    }
  }
}

struct DisplayChoice: Identifiable {
  let id: UInt32
  let name: String
}

struct SavedClip: Identifiable {
  let url: URL
  let date: Date
  let bytes: Int
  var id: URL { url }
}

@MainActor
final class AppModel: ObservableObject {
  @Published private(set) var settings = AppSettings.load()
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
  private var nextRecovery: TimeInterval = 0
  private var displayRetry: Task<Void, Never>?
  private var displayAttempts = 0
  private var observers: [NSObjectProtocol] = []
  private let loadContent: () async throws -> SCShareableContent

  init(loadContent: @escaping () async throws -> SCShareableContent = {
    try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
  }) {
    self.loadContent = loadContent
  }

  var isBusy: Bool { state == .starting }
  var canSave: Bool { state == .recording && bufferedSeconds > 0 && !isSaving }
  var displayName: String {
    displays.first(where: {
      $0.id == (settings.displayID == 0 ? CGMainDisplayID() : settings.displayID)
    })?.name ?? (settings.displayID == 0 ? "Main display" : "Selected display unavailable")
  }

  func prepare() {
    shortcut.action = { [weak self] in self?.saveReplay() }
    registerShortcut()
    state = CGPreflightScreenCaptureAccess() ? .paused : .permission
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, let engine = self.engine else { return }
        let statistics = engine.buffer.statistics
        self.bufferedSeconds = statistics.duration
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
    Task {
      await refreshClips()
      if state != .permission && settings.autoStart { await start() }
    }
  }

  func displayChanged() async {
    guard state.wantsCapture else { return }
    displayAttempts = 0
    await waitForDisplay()
  }

  // The stream can lose its source before AppKit reports the new display layout.
  private func waitForDisplay() async {
    let delays = [500, 1000, 2000, 4000, 8000]
    let operation = UUID()
    errorMessage = nil
    await tearDown(operation: operation, state: .waitingForDisplay)
    guard generation == operation else { return }
    guard displayAttempts < delays.count else {
      errorMessage = "Waiting for a display to connect. Pause and resume to retry now."
      return
    }
    let delay = delays[displayAttempts]
    displayAttempts += 1
    displayRetry = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(delay))
      guard !Task.isCancelled, let self, self.generation == operation else { return }
      self.displayRetry = nil
      await self.start()
    }
  }

  private func captureFailed(_ error: Error) async {
    let nsError = error as NSError
    if nsError.domain == SCStreamErrorDomain {
      switch SCStreamError.Code(rawValue: nsError.code) {
      case .noCaptureSource, .noDisplayList, .noWindowList, .failedToStart:
        await waitForDisplay()
        return
      default: break
      }
    }
    let now = ProcessInfo.processInfo.systemUptime
    if error is CaptureStalled, now >= nextRecovery {
      nextRecovery = now + 30
      await stop(restart: true)
      return
    }
    let denied = !CGPreflightScreenCaptureAccess()
    errorMessage = denied
      ? "Allow Back to Bug in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."
      : error.localizedDescription
    await tearDown(operation: UUID(), state: denied ? .permission : .paused)
  }

  func start() async {
    guard state != .starting && state != .recording else { return }
    if state != .waitingForDisplay { displayAttempts = 0 }
    state = .starting
    errorMessage = nil
    let operation = UUID()
    generation = operation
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
        await waitForDisplay()
        return
      }
      let capture = CaptureEngine(duration: settings.duration) { [weak self] error in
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
      displayAttempts = 0
      state = .recording
    } catch {
      guard generation == operation else { return }
      await captureFailed(error)
    }
  }

  private func tearDown(operation: UUID, state nextState: RecorderState) async {
    displayRetry?.cancel()
    displayRetry = nil
    generation = operation
    let capture = engine
    engine = nil
    state = nextState
    bufferedSeconds = 0
    await capture?.stop()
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
      } else { await start() }
    }
  }

  func saveReplay() {
    guard canSave, let capture = engine else { return }
    isSaving = true
    errorMessage = nil
    savedMessage = nil
    let folder = URL(fileURLWithPath: settings.folderPath, isDirectory: true)
    Task {
      defer { isSaving = false }
      do {
        let snapshot = try await capture.snapshot()
        let replay = try await Task.detached(priority: .userInitiated) {
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          let formatter = DateFormatter()
          formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
          let name =
            "Back to Bug \(formatter.string(from: Date())) \(UUID().uuidString.prefix(6)).mp4"
          let url = folder.appendingPathComponent(name)
          try await ReplayExporter.save(snapshot, to: url)
          return url
        }.value
        savedMessage = "Saved \(Int(snapshot.duration.rounded())) seconds"
        onSave?()
        onEdit?(replay)
        await refreshClips()
      } catch { errorMessage = error.localizedDescription }
    }
  }

  func apply(_ value: AppSettings) async {
    let wasRecording = state.wantsCapture
    let requiresRestart =
      settings.duration != value.duration || settings.displayID != value.displayID
      || settings.quality != value.quality || settings.fps != value.fps
      || settings.showsCursor != value.showsCursor || settings.showsClicks != value.showsClicks
    settings = value
    settings.persist()
    registerShortcut()
    if requiresRestart && wasRecording {
      await stop(restart: true)
    }
    await refreshClips()
  }

  func registerShortcut() {
    shortcutAvailable = shortcut.register(
      key: settings.shortcutKey, modifiers: settings.shortcutModifiers)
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
        $0.pathExtension == "mp4" && $0.lastPathComponent.hasPrefix("Back to Bug ")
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
