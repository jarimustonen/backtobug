import ReplayCore
import ScreenCaptureKit
import os

struct CaptureActivity {
  let startedAt = ProcessInfo.processInfo.systemUptime
  var callbackAt: TimeInterval?
  var frameStatus: String?
  var videoAt: TimeInterval?
  var lastGap: CMTime?

  func containsGap(since start: CMTime?) -> Bool {
    guard let start, let lastGap else { return false }
    return start < lastGap
  }
}

extension SCFrameStatus {
  fileprivate var diagnosticName: String {
    switch self {
    case .complete: return "complete"
    case .idle: return "idle"
    case .blank: return "blank"
    case .suspended: return "suspended"
    case .stopped: return "stopped"
    case .started: return "started"
    @unknown default: return "unknown"
    }
  }
}

// Encoder state belongs to the capture queue; stream lifecycle belongs to the main actor.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  let displayID: UInt32
  let buffer: ReplayBuffer
  private let onBufferCleared: @Sendable (CaptureEvent) -> Void
  private let onFailure: @Sendable (Error) -> Void
  private let queue = DispatchQueue(label: "app.backtobug.capture", qos: .userInitiated)
  @MainActor private var stream: SCStream?
  @MainActor private var stopped = false
  private var encoder: VideoEncoder?
  private var timer: DispatchSourceTimer?
  private var image: CVPixelBuffer?
  private var timeline = CaptureTimeline()
  private var frameInterval = 1.0 / 30
  private let activity = OSAllocatedUnfairLock(initialState: CaptureActivity())
  var currentActivity: CaptureActivity { activity.withLock { $0 } }
  private var failed = false

  init(
    displayID: UInt32, duration: Int, byteLimit: Int,
    onBufferCleared: @escaping @Sendable (CaptureEvent) -> Void,
    onFailure: @escaping @Sendable (Error) -> Void
  ) {
    self.displayID = displayID
    buffer = ReplayBuffer(duration: Double(duration), byteLimit: byteLimit)
    self.onBufferCleared = onBufferCleared
    self.onFailure = onFailure
    super.init()
  }

  @MainActor func start(
    display: SCDisplay, applications: [SCRunningApplication], settings: AppSettings
  ) async throws {
    let filter = SCContentFilter(
      display: display, excludingApplications: applications, exceptingWindows: [])
    let nativeWidth = filter.contentRect.width * CGFloat(filter.pointPixelScale)
    let nativeHeight = filter.contentRect.height * CGFloat(filter.pointPixelScale)
    let scale = min(1, CGFloat(settings.quality.maximumDimension) / max(nativeWidth, nativeHeight))
    let width = max(2, Int(nativeWidth * scale) / 2 * 2)
    let height = max(2, Int(nativeHeight * scale) / 2 * 2)
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      queue.async { [self] in
        do {
          encoder = try VideoEncoder(
            width: width, height: height, fps: settings.fps, bitrate: settings.quality.bitrate
          ) { [weak self] result in
            switch result {
            case .success(let sample): self?.buffer.append(sample)
            case .failure(let error): self?.onFailure(error)
            }
          }
          continuation.resume()
        } catch { continuation.resume(throwing: error) }
      }
    }
    guard !stopped else { throw CancellationError() }
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(settings.fps))
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    // The encoder and the cached image can hold surfaces while a replay is flushed.
    configuration.queueDepth = 8
    configuration.showsCursor = settings.showsCursor
    if #available(macOS 15, *) { configuration.showMouseClicks = settings.showsClicks }
    configuration.capturesAudio = false
    configuration.colorSpaceName = CGColorSpace.sRGB
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    self.stream = stream
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    guard !stopped else {
      try? await stream.stopCapture()
      throw CancellationError()
    }
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        guard !failed else {
          continuation.resume()
          return
        }
        frameInterval = 1 / Double(settings.fps)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
          deadline: .now(), repeating: .nanoseconds(1_000_000_000 / settings.fps),
          leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.encodeLatestFrame() }
        self.timer = timer
        timer.resume()
        continuation.resume()
      }
    }
  }

  private func encodeLatestFrame() {
    guard !failed, let image, let confirmed = currentActivity.videoAt,
      let time = timeline.nextFrame(confirmedAt: confirmed, frameInterval: frameInterval)
    else { return }
    do {
      let pts = CMTime(seconds: time, preferredTimescale: 1_000_000_000)
      try encoder?.encode(image, at: pts)
      if timeline.omittedGap { activity.withLock { $0.lastGap = pts } }
    } catch {
      failed = true
      onFailure(error)
    }
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard !failed, type == .screen,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let rawStatus = attachments.first?[.status] as? Int,
      let status = SCFrameStatus(rawValue: rawStatus)
    else { return }
    let now = ProcessInfo.processInfo.systemUptime
    let surface = status == .complete ? sample.imageBuffer : nil
    if let surface { image = surface }
    let confirmed = surface != nil || (status == .idle && image != nil)
    let clear = status == .blank || status == .suspended || status == .stopped
    activity.withLock {
      $0.callbackAt = now
      $0.frameStatus = status.diagnosticName
      if clear { $0.videoAt = nil } else if confirmed { $0.videoAt = now }
    }
    if clear, image != nil {
      onBufferCleared(
        CaptureEvent(reason: "ScreenCaptureKit cleared the frame", activity: currentActivity))
      image = nil
      do { try encoder?.beginNewSequence() } catch { onFailure(error) }
      buffer.reset()
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) { onFailure(error) }

  func snapshot() async throws -> (ReplaySnapshot, TimeInterval, Bool) {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        do {
          guard !failed, let confirmed = currentActivity.videoAt else { throw ReplayError.empty }
          encodeLatestFrame()
          try encoder?.flush()
          let snapshot = try buffer.snapshot()
          continuation.resume(
            returning: (snapshot, confirmed, currentActivity.containsGap(since: snapshot.start)))
        } catch { continuation.resume(throwing: error) }
      }
    }
  }

  @MainActor func stop() async {
    stopped = true
    let stream = self.stream
    self.stream = nil
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        timer?.cancel()
        timer = nil
        image = nil
        failed = true
        encoder?.invalidate()
        encoder = nil
        buffer.reset()
        continuation.resume()
      }
    }
    try? await stream?.stopCapture()
  }
}
