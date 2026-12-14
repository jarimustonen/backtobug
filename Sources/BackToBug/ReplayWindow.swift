import AVFoundation
import ReplayCore
import SwiftUI

@MainActor
final class ReplayWindow: NSWindow {
  let session: EditorSession

  init(url: URL, model: AppModel) {
    session = EditorSession(url: url, model: model)
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
      styleMask: [.titled, .closable, .resizable, .miniaturizable],
      backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    title = "Trim & Crop — \(url.lastPathComponent)"
    representedURL = url
    contentView = NSHostingView(rootView: ReplayEditor(session: session))
    contentMinSize = CGSize(width: 720, height: 460)
    center()
    if let screen = screen { setFrame(frame.intersection(screen.visibleFrame), display: false) }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if modifiers == .command, event.charactersIgnoringModifiers == "w" {
      performClose(nil)
      return true
    }
    guard modifiers.isEmpty, session.edit != nil, !session.exporting else {
      return super.performKeyEquivalent(with: event)
    }
    switch event.keyCode {
    case 49: if !event.isARepeat { session.togglePlayback() }
    case 123: session.step(-1)
    case 124: session.step(1)
    default:
      switch event.charactersIgnoringModifiers {
      case "i": session.trim(start: true, to: session.position)
      case "o": session.trim(start: false, to: session.position + (session.edit?.frame ?? 0))
      default: return super.performKeyEquivalent(with: event)
      }
    }
    return true
  }
}

@MainActor @Observable
final class EditorSession {
  let url: URL
  let player = AVPlayer()
  private let model: AppModel
  @ObservationIgnored private var timeObserver: Any?
  var edit: ReplayEdit?
  var position = 0.0
  var speed: Float = 1 {
    didSet { if player.rate != 0 { player.rate = speed } }
  }
  var playing = false
  private var exportTask: Task<Void, Never>?
  var exporting: Bool { exportTask != nil }
  var error: String?
  var thumbnails: [CGImage] = []

  init(url: URL, model: AppModel) {
    self.url = url
    self.model = model
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 30),
      queue: .main
    ) { [weak self] time in
      MainActor.assumeIsolated {
        guard let self, self.playing, time.seconds.isFinite else { return }
        self.position = time.seconds
      }
    }
  }

  deinit {
    if let timeObserver { player.removeTimeObserver(timeObserver) }
  }

  func load() async {
    do {
      let clip = try await ReplayEdit(url: url)
      guard !Task.isCancelled else { return }
      let asset = clip.asset
      player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
      edit = clip
      seek(max(0, clip.duration - 3))
      let generator = AVAssetImageGenerator(asset: asset)
      generator.maximumSize = CGSize(width: 200, height: 120)
      for i in 0..<12 {
        guard !Task.isCancelled else { break }
        let time = CMTime(
          seconds: (Double(i) + 0.5) * clip.duration / 12, preferredTimescale: 60000)
        if let result = try? await generator.image(at: time) {
          thumbnails.append(result.image)
        }
      }
    } catch { self.error = error.localizedDescription }
  }

  func seek(_ seconds: Double) {
    guard let edit else { return }
    player.pause()
    playing = false
    player.currentItem?.forwardPlaybackEndTime = .invalid
    position = min(
      edit.duration - edit.frame, max(0, (seconds / edit.frame).rounded() * edit.frame))
    player.seek(
      to: CMTime(seconds: position, preferredTimescale: 60000),
      toleranceBefore: .zero, toleranceAfter: .zero)
  }

  func step(_ count: Int) {
    guard let edit else { return }
    seek((floor(position / edit.frame + 0.0001) + Double(count)) * edit.frame)
  }

  func trim(start: Bool, to seconds: Double) {
    guard var clip = edit else { return }
    let snapped = (seconds / clip.frame).rounded() * clip.frame
    if start { clip.trimStart(to: snapped) } else { clip.trimEnd(to: snapped) }
    edit = clip
    seek(start ? clip.start : clip.end - clip.frame)
  }

  func togglePlayback() {
    guard let edit else { return }
    if playing {
      player.pause()
      playing = false
    } else {
      if position < edit.start || position >= edit.end - edit.frame {
        seek(edit.start)
      }
      player.currentItem?.forwardPlaybackEndTime = CMTime(
        seconds: edit.end, preferredTimescale: 60000)
      player.rate = speed
      playing = true
    }
  }

  func export() {
    guard let edit, !exporting else { return }
    player.pause()
    playing = false
    model.exporting += 1
    exportTask = Task {
      defer {
        exportTask = nil
        model.exporting -= 1
      }
      do {
        let copy = try await edit.export()
        guard !Task.isCancelled else { return }
        NSWorkspace.shared.activateFileViewerSelecting([copy])
        await model.refreshClips()
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }

  func close() {
    player.pause()
    exportTask?.cancel()
  }
}
