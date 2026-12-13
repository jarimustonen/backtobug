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
    guard session.edit != nil, !session.exporting else {
      return super.performKeyEquivalent(with: event)
    }
    if event.charactersIgnoringModifiers?.lowercased() == "z",
      modifiers == .command || modifiers == [.command, .shift]
    {
      if modifiers.contains(.shift) { session.history.redo() } else { session.history.undo() }
      return true
    }
    guard modifiers.isEmpty else {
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
  var focus: CGRect?
  let history = UndoManager()
  var position = 0.0
  var speed: Float = 1 {
    didSet { if player.rate != 0 { player.rate = speed } }
  }
  var playing = false
  var exporting = false
  var error: String?
  var thumbnails: [CGImage] = []

  init(url: URL, model: AppModel) {
    self.url = url
    self.model = model
    history.levelsOfUndo = 100
    history.groupsByEvent = false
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
      let asset = AVURLAsset(url: url)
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

  func finishCrop(from previous: CGRect) {
    guard let edit, previous != edit.crop else { return }
    registerCrop(previous, focus: focus)
    focus = edit.crop.size == edit.size ? nil : edit.crop
  }

  private func registerChange(_ restore: @escaping (EditorSession) -> Void) {
    let group = !history.isUndoing && !history.isRedoing
    if group { history.beginUndoGrouping() }
    history.registerUndo(withTarget: self, handler: restore)
    if group { history.endUndoGrouping() }
  }

  private func registerCrop(_ crop: CGRect, focus: CGRect?) {
    registerChange { session in
      guard let current = session.edit else { return }
      session.registerCrop(current.crop, focus: session.focus)
      session.edit?.crop = crop
      session.focus = focus
    }
  }

  func resetCrop() {
    guard let edit else { return }
    self.edit?.crop = CGRect(origin: .zero, size: edit.size)
    finishCrop(from: edit.crop)
  }

  func finishTrim(from previous: ReplayEdit) {
    guard let edit, previous.start != edit.start || previous.end != edit.end else { return }
    registerChange { session in
      guard let current = session.edit else { return }
      var restored = previous
      restored.crop = current.crop
      session.edit = restored
      session.finishTrim(from: current)
      session.seek(previous.start != current.start ? previous.start : previous.end - previous.frame)
    }
  }

  func resetTrim() {
    guard let edit else { return }
    self.edit?.trimStart(to: 0)
    self.edit?.trimEnd(to: edit.duration)
    finishTrim(from: edit)
  }

  func trim(start: Bool, to seconds: Double, dragging: Bool = false) {
    guard var clip = edit else { return }
    let previous = clip
    let snapped = (seconds / clip.frame).rounded() * clip.frame
    if start { clip.trimStart(to: snapped) } else { clip.trimEnd(to: snapped) }
    edit = clip
    if !dragging { finishTrim(from: previous) }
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
    exporting = true
    model.exporting += 1
    Task {
      defer {
        exporting = false
        model.exporting -= 1
      }
      do {
        let copy = try await edit.export()
        NSWorkspace.shared.activateFileViewerSelecting([copy])
        await model.refreshClips()
      } catch {
        self.error = error.localizedDescription
      }
    }
  }
}
