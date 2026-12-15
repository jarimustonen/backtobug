import AppKit
import ReplayCore
import ScreenCaptureKit
import os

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

@MainActor
final class DisplayRecording {
  private(set) var id: UInt32
  private let settings: AppSettings
  private var byteLimit: Int
  private let hasAccess: () -> Bool
  private let loadContent: () async throws -> SCShareableContent
  var changed: () -> Void = {}
  var permissionDenied: () -> Void = {}
  private(set) var state: RecorderState = .paused { didSet { changed() } }
  var errorMessage: String?
  private(set) var engine: CaptureEngine?
  private(set) var lastCaptureEvent: CaptureEvent?
  private(set) var bufferedSeconds = 0.0
  private(set) var quietSeconds: Int?
  private(set) var bufferContainsGap = false
  private var capturingDisplay: CaptureDisplay?
  private var generation = UUID()
  private var retry: Task<Void, Never>?
  private var stopping: Task<Void, Never>?
  private var displayRetries = CaptureRetries.delays
  private var connectionRetries = CaptureRetries()
  private let captureLog = Logger(subsystem: "app.backtobug.mac", category: "capture")

  init(
    id: UInt32, settings: AppSettings, byteLimit: Int, hasAccess: @escaping () -> Bool,
    loadContent: @escaping () async throws -> SCShareableContent
  ) {
    self.id = id
    self.settings = settings
    self.byteLimit = byteLimit
    self.hasAccess = hasAccess
    self.loadContent = loadContent
  }

  var sourceID: UInt32 { engine?.displayID ?? (id == 0 ? CGMainDisplayID() : id) }

  var waitingWithoutRetry: Bool {
    state == .waitingForDisplay && retry == nil && displayRetries.isEmpty
  }

  func followsSameDisplay(as newID: UInt32) -> Bool {
    guard id == 0 || newID == 0 else { return id == newID }
    return sourceID == (newID == 0 ? CGMainDisplayID() : newID)
  }

  func configure(id: UInt32, byteLimit limit: Int) {
    self.id = id
    byteLimit = limit
    engine?.buffer.setByteLimit(limit)
  }

  func refreshStatistics() {
    guard let engine else { return }
    let statistics = engine.buffer.statistics
    bufferedSeconds = statistics.duration
    let activity = engine.currentActivity
    bufferContainsGap = activity.containsGap(since: statistics.start)
    let age =
      ProcessInfo.processInfo.systemUptime
      - (activity.videoAt ?? activity.callbackAt ?? activity.startedAt)
    let quiet = age >= CaptureTimeline.quietInterval ? Int(age) : nil
    if quietSeconds == nil && quiet != nil { recordCaptureEvent("Waiting for screen updates") }
    quietSeconds = quiet
  }

  func displayChanged() async {
    guard state.wantsCapture else { return }
    let selected = id == 0 ? CGMainDisplayID() : id
    if state == .recording, let capturingDisplay, capturingDisplay == CaptureDisplay(selected) {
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
      await clear(state: .waitingForDisplay, error: "Waiting for a display to connect.")?.value
      return
    }
    await scheduleRetry(after: delay, state: .waitingForDisplay)
  }

  private func scheduleRetry(after delay: Int, state: RecorderState) async {
    let operation = UUID()
    await clear(operation: operation, state: state)?.value
    guard generation == operation else { return }
    retry = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(delay))
      guard !Task.isCancelled, let self, self.generation == operation else { return }
      self.retry = nil
      await self.beginStart()?.value
    }
  }

  func recordCaptureEvent(_ reason: String) {
    recordCaptureEvent(CaptureEvent(reason: reason, activity: engine?.currentActivity))
  }

  private func recordCaptureEvent(_ event: CaptureEvent) {
    lastCaptureEvent = event
    let age = event.callbackAgeSeconds.map { String(format: "%.2f", $0) } ?? "unknown"
    captureLog.notice(
      "Display \(self.id): \(event.reason, privacy: .public); callback age (s): \(age, privacy: .public); frame: \(event.lastFrameStatus ?? "unknown", privacy: .public)"
    )
  }

  private func captureFailed(_ error: Error) async {
    let nsError = error as NSError
    recordCaptureEvent("Capture error \(nsError.domain) (\(nsError.code))")
    guard hasAccess() else {
      permissionDenied()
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
    await clear(error: error.localizedDescription)?.value
  }

  func beginStart(
    requestAccess: Bool = false, manual: Bool = false, after stops: [Task<Void, Never>] = []
  ) -> Task<
    Void, Never
  >? {
    guard state != .starting && state != .recording else { return nil }
    if !state.wantsCapture || (manual && waitingWithoutRetry) {
      displayRetries = CaptureRetries.delays
      connectionRetries = CaptureRetries()
    }
    let operation = UUID()
    generation = operation
    errorMessage = nil
    state = .starting
    return Task {
      for stop in stops { await stop.value }
      await startCapture(operation: operation, requestAccess: requestAccess)
    }
  }

  private func startCapture(operation: UUID, requestAccess: Bool) async {
    await stopping?.value
    guard generation == operation else { return }
    if !requestAccess && !hasAccess() {
      permissionDenied()
      return
    }
    do {
      let content = try await loadContent()
      guard generation == operation else { return }
      let wantedID = id == 0 ? CGMainDisplayID() : id
      guard let display = content.displays.first(where: { $0.displayID == wantedID }) else {
        recordCaptureEvent("Selected display unavailable")
        await waitForDisplay()
        return
      }
      capturingDisplay = CaptureDisplay(wantedID)
      let capture = CaptureEngine(
        displayID: display.displayID, duration: settings.duration, byteLimit: byteLimit,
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

  @discardableResult
  func clear(
    operation: UUID = UUID(), state nextState: RecorderState = .paused, error: String? = nil
  ) -> Task<
    Void, Never
  >? {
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
    bufferedSeconds = 0
    errorMessage = error
    state = nextState
    return stopping
  }

}
