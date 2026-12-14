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
    if let visible = screen?.visibleFrame {
      setFrame(Self.initialFrame(in: visible, defaultSize: frame.size), display: false)
    }
  }

  static func initialFrame(in visible: NSRect, defaultSize: NSSize) -> NSRect {
    func margin(_ available: CGFloat, _ preferred: CGFloat) -> CGFloat {
      floor(max(0, min(available * 0.05, (available - preferred) / 2)))
    }
    return visible.insetBy(
      dx: margin(visible.width, defaultSize.width),
      dy: margin(visible.height, defaultSize.height))
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown {
      session.shiftAtMouseDown = event.modifierFlags.contains(.shift)
    }
    super.sendEvent(event)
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
    if event.charactersIgnoringModifiers?.lowercased() == "c",
      modifiers == .command || modifiers == [.command, .shift]
    {
      if !event.isARepeat {
        if modifiers.contains(.shift) { session.copyPath() } else { session.copyFrame() }
      }
      return true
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
      case "l": if !event.isARepeat { session.looping.toggle() }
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
  @ObservationIgnored var shiftAtMouseDown = false
  private let model: AppModel
  private let pasteboard: NSPasteboard
  private var lastExport: (edit: ReplayEdit, url: URL, version: [NSObject])?
  private func fileVersion(at url: URL) -> [NSObject]? {
    let file = URL(fileURLWithPath: url.path)
    guard ReplayEdit.isReplayFile(file),
      let values = try? file.resourceValues(forKeys: [
        .fileResourceIdentifierKey, .generationIdentifierKey,
      ]),
      let id = values.fileResourceIdentifier as? NSObject,
      let generation = values.generationIdentifier as? NSObject
    else { return nil }
    return [id, generation]
  }
  private var loopOverride: Bool?
  private var clearNotice: Task<Void, Never>?
  var notice: String?
  private var frameTask: Task<Void, Never>?
  var copyingFrame: Bool { frameTask != nil }
  var canCopyFrame: Bool { !playing && !exporting && !copyingFrame && edit != nil }
  var looping: Bool {
    get {
      guard let edit else { return false }
      return loopOverride ?? (edit.start > 0 || edit.end < edit.duration)
    }
    set { loopOverride = newValue }
  }
  @ObservationIgnored private var timeObserver: Any?
  var edit: ReplayEdit?
  var focus: CGRect?
  let history = UndoManager()
  var position = 0.0
  var speed: Float = 1 {
    didSet { if player.rate != 0 { player.rate = speed } }
  }
  var playing = false
  private var exportTask: Task<Void, Never>?
  var exporting: Bool { exportTask != nil }
  var error: String?
  var thumbnails: [CGImage] = []

  init(url: URL, model: AppModel, pasteboard: NSPasteboard = .general) {
    self.url = url
    self.model = model
    self.pasteboard = pasteboard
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

  func selectRange(from anchor: Double, to cursor: Double) {
    guard var clip = edit else { return }
    clip.selectRange(from: anchor, to: cursor)
    edit = clip
    seek(cursor < anchor ? clip.start : clip.end - clip.frame)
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
      pause()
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

  private func pause() {
    if playing {
      player.pause()
      let seconds = player.currentTime().seconds
      if seconds.isFinite { position = seconds }
    }
    player.currentItem?.forwardPlaybackEndTime = .invalid
    playing = false
  }

  func playbackEnded() {
    guard let edit, player.currentItem?.forwardPlaybackEndTime.isValid == true else { return }
    if looping {
      seek(edit.start)
      togglePlayback()
    } else {
      seek(edit.end - edit.frame)
    }
  }

  private func showNotice(_ text: String) {
    clearNotice?.cancel()
    notice = text
    clearNotice = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      if !Task.isCancelled { self?.notice = nil }
    }
  }

  private static var latestCopy = UUID()

  private func beginCopy() -> (id: UUID, changeCount: Int) {
    Self.latestCopy = UUID()
    return (Self.latestCopy, pasteboard.changeCount)
  }

  private func copy(
    _ data: Data, type: NSPasteboard.PasteboardType, message: String,
    request: (id: UUID, changeCount: Int)
  ) {
    guard request.id == Self.latestCopy, request.changeCount == pasteboard.changeCount else {
      return
    }
    pasteboard.clearContents()
    if pasteboard.setData(data, forType: type) {
      showNotice(message)
    } else {
      error = "Couldn’t write to the clipboard."
    }
  }

  @discardableResult
  func copyFrame() -> Task<Void, Never>? {
    guard canCopyFrame, player.rate == 0, let edit else { return nil }
    let time = position
    let request = beginCopy()
    frameTask = Task {
      defer { frameTask = nil }
      do {
        let png = try await edit.framePNG(at: time)
        guard !Task.isCancelled, self.edit?.pixels == edit.pixels, position == time, !playing else {
          return
        }
        copy(png, type: .png, message: "Frame copied", request: request)
      } catch { self.error = error.localizedDescription }
    }
    return frameTask
  }

  func export() { saveCopy(copyPath: false) }

  @discardableResult
  func copyPath() -> Task<Void, Never>? { saveCopy(copyPath: true) }

  @discardableResult
  private func saveCopy(copyPath: Bool) -> Task<Void, Never>? {
    guard let edit, !exporting, !copyingFrame else { return nil }
    let request = copyPath ? beginCopy() : nil
    if let request, let lastExport, lastExport.edit.start == edit.start,
      lastExport.edit.end == edit.end, lastExport.edit.pixels == edit.pixels,
      fileVersion(at: lastExport.url) == lastExport.version
    {
      copy(Data(lastExport.url.path.utf8), type: .string, message: "Path copied", request: request)
      return nil
    }
    pause()
    model.exporting += 1
    exportTask = Task {
      defer {
        exportTask = nil
        model.exporting -= 1
      }
      do {
        let output = try await edit.export()
        guard !Task.isCancelled else { return }
        lastExport = fileVersion(at: output).map { (edit, output, $0) }
        if let request {
          copy(Data(output.path.utf8), type: .string, message: "Path copied", request: request)
        } else {
          NSWorkspace.shared.activateFileViewerSelecting([output])
        }
        await model.refreshClips()
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
    return exportTask
  }

  func close() {
    player.pause()
    exportTask?.cancel()
    frameTask?.cancel()
  }
}
