import AVFoundation
import ReplayCore
import SwiftUI

private func timestamp(_ seconds: Double) -> String {
  let ticks = Int((seconds * 100).rounded())
  return String(format: "%d:%02d.%02d", ticks / 6000, ticks / 100 % 60, ticks % 100)
}

struct ReplayEditor: View {
  @Bindable var session: EditorSession
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      if let clip = session.edit {
        VStack(spacing: 0) {
          HStack {
            Label(
              clip.crop.size == clip.size ? "Drag on the video to crop" : "Drag to move or resize",
              systemImage: "crop")
            Text("\(Int(clip.pixels.width)) × \(Int(clip.pixels.height))").foregroundStyle(
              .secondary)
            Spacer()
            if clip.crop.size != clip.size {
              Button(session.focus == nil ? "Zoom to crop" : "Show full frame") {
                session.focus = session.focus == nil ? clip.crop : nil
              }
            }
            Button("Reset crop", action: session.resetCrop).disabled(clip.crop.size == clip.size)
          }.padding(.horizontal, 18).padding(.vertical, 10)
          GeometryReader { proxy in
            let rect = previewFrame(video: clip.size, viewport: proxy.size, focus: session.focus)
            PlayerSurface(player: session.player)
              .overlay { CropOverlay(session: session, clip: clip) }
              .frame(width: rect.width, height: rect.height)
              .position(x: rect.midX, y: rect.midY)
              .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: session.focus)
          }
          .padding(12).clipped().contentShape(Rectangle()).background(Color.black)
          .overlay(alignment: .bottom) {
            if let notice = session.notice {
              Text(notice).fontWeight(.medium)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 14).allowsHitTesting(false)
            }
          }
          VStack(spacing: 12) {
            controls(clip)
            TrimStrip(session: session, clip: clip)
              .frame(height: 52).padding(.horizontal, 8)
            HStack {
              Text("\(timestamp(clip.start)) – \(timestamp(clip.end))")
                .monospacedDigit().foregroundStyle(.secondary)
              Button("Reset trim", action: session.resetTrim)
                .disabled(clip.start == 0 && clip.end == clip.duration)
              Spacer()
              if session.exporting {
                ProgressView().controlSize(.small)
                Text("Exporting… Close this window to cancel.")
              } else {
                Text(String(format: "%.2f s", clip.end - clip.start)).monospacedDigit()
                Menu("Copy") {
                  Button("Copy frame") { session.copyFrame() }
                    .keyboardShortcut("c", modifiers: .command)
                    .disabled(!session.canCopyFrame)
                  Button("Copy edited clip path") { session.copyPath() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                }.fixedSize().disabled(session.copyingFrame)
                  .help("Copy a paused frame (⌘C) or export and copy the edited clip path (⇧⌘C)")
                Button("Export copy", action: session.export)
                  .buttonStyle(.borderedProminent).controlSize(.large)
                  .disabled(session.copyingFrame)
                  .keyboardShortcut("s", modifiers: .command)
                  .help("Save an edited MP4 beside the original and show it in Finder (⌘S)")
              }
            }
          }.padding(.horizontal, 18).padding(.vertical, 14)
        }.disabled(session.exporting)
      } else if let error = session.error {
        ContentUnavailableView(
          "Unable to open replay", systemImage: "film", description: Text(error))
      } else {
        ProgressView("Opening replay…")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task { await session.load() }
    .onReceive(session.player.publisher(for: \.rate)) { session.playing = $0 != 0 }
    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification))
    { event in
      if let item = event.object as? AVPlayerItem, item === session.player.currentItem {
        session.playbackEnded()
      }
    }
    .alert(
      "Couldn’t complete the edit",
      isPresented: Binding(
        get: { session.error != nil && session.edit != nil },
        set: { if !$0 { session.error = nil } }
      )
    ) {
      Button("OK") {}
    } message: {
      Text(session.error ?? "")
    }
  }

  private func controls(_ clip: ReplayEdit) -> some View {
    HStack(spacing: 14) {
      Group {
        Button {
          session.step(-1)
        } label: {
          Image(systemName: "backward.frame.fill")
        }
        .help("Previous frame (←)")
        Button(action: session.togglePlayback) {
          Image(systemName: session.playing ? "pause.fill" : "play.fill").frame(width: 20)
        }.help("Play or pause selection (Space)")
        Button {
          session.step(1)
        } label: {
          Image(systemName: "forward.frame.fill")
        }
        .help("Next frame (→)")
      }.buttonStyle(.plain)
      Toggle(isOn: $session.looping) {
        Label("Loop", systemImage: "repeat").labelStyle(.iconOnly)
      }.toggleStyle(.button).help("Loop selection (L)")
      Text(timestamp(session.position)).monospacedDigit()
      Picker("Preview speed", selection: $session.speed) {
        Text("¼×").tag(Float(0.25))
        Text("½×").tag(Float(0.5))
        Text("1×").tag(Float(1))
      }.labelsHidden().pickerStyle(.segmented).frame(width: 128)
        .help("Preview speed only. Exports play at normal speed.")
      Spacer()
      Button("Set start  I") { session.trim(start: true, to: session.position) }
      Button("Set end  O") { session.trim(start: false, to: session.position + clip.frame) }
    }
  }
}

/// Fit the selection with room to drag its edges. Keep the video centered on
/// axes where it fits, and pan only as far as the source allows on other axes.
func previewFrame(video: CGSize, viewport: CGSize, focus: CGRect?) -> CGRect {
  guard viewport.width > 0, viewport.height > 0 else { return .zero }
  let fit = min(viewport.width / video.width, viewport.height / video.height)
  let crop = focus ?? CGRect(origin: .zero, size: video)
  let zoom = 0.8 * min(viewport.width / crop.width, viewport.height / crop.height)
  let scale = min(6 * fit, max(fit, zoom))
  func origin(_ length: CGFloat, _ available: CGFloat, _ center: CGFloat) -> CGFloat {
    let spare = available - length * scale
    if spare >= 0 { return spare / 2 }
    return max(spare, min(0, available / 2 - center * scale))
  }
  return CGRect(
    x: origin(video.width, viewport.width, crop.midX),
    y: origin(video.height, viewport.height, crop.midY),
    width: video.width * scale, height: video.height * scale)
}

private struct PlayerSurface: NSViewRepresentable {
  let player: AVPlayer

  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    view.layer = AVPlayerLayer(player: player)
    view.wantsLayer = true
    return view
  }

  func updateNSView(_ view: NSView, context: Context) {}
}

private struct TrimStrip: View {
  let session: EditorSession
  let clip: ReplayEdit
  private enum DragTarget {
    case range
    case start(CGFloat)
    case end(CGFloat)
    case playhead
  }
  @State private var target: DragTarget?
  @State private var initial: ReplayEdit?
  private let handleWidth: CGFloat = 14

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      let start = width * clip.start / clip.duration
      let end = width * clip.end / clip.duration
      let height = geometry.size.height
      ZStack(alignment: .leading) {
        HStack(spacing: 0) {
          ForEach(0..<12, id: \.self) { i in
            Color.black.opacity(0.7).overlay {
              if i < session.thumbnails.count {
                Image(decorative: session.thumbnails[i], scale: 1)
                  .resizable().scaledToFill()
              }
            }.clipped()
          }
        }
        Color.black.opacity(0.62).frame(width: start)
        Color.black.opacity(0.62).frame(width: width - end).offset(x: end)
      }
      .frame(width: width, height: height)
      .clipShape(RoundedRectangle(cornerRadius: 3))
      .overlay(alignment: .leading) {
        selection(width: end - start, height: height)
          .offset(x: start - handleWidth)
      }
      .overlay(alignment: .leading) {
        Rectangle().fill(.white).frame(width: 2, height: height + 8)
          .shadow(radius: 2).offset(x: width * session.position / clip.duration - 1)
      }
      .contentShape(Rectangle().inset(by: -handleWidth))
      .gesture(
        DragGesture(minimumDistance: 0).onChanged { drag in
          guard width > 0 else { return }
          let x = drag.startLocation.x
          if target == nil {
            initial = clip
            if session.shiftAtMouseDown {
              target = .range
            } else if x <= start + 3 && x >= start - handleWidth - 2 {
              target = .start(x - start)
            } else if x >= end - 3 && x <= end + handleWidth + 2 {
              target = .end(x - end)
            } else {
              target = .playhead
            }
          }
          let secondsPerPoint = clip.duration / width
          switch target {
          case .range:
            if abs(drag.translation.width) >= 2 {
              session.selectRange(from: x * secondsPerPoint, to: drag.location.x * secondsPerPoint)
            }
          case .start(let offset):
            session.trim(
              start: true, to: (drag.location.x - offset) * secondsPerPoint, dragging: true)
          case .end(let offset):
            session.trim(
              start: false, to: (drag.location.x - offset) * secondsPerPoint, dragging: true)
          default: session.seek(drag.location.x * secondsPerPoint)
          }
        }.onEnded { _ in
          if let initial {
            session.finishTrim(from: initial)
            if case .range = target, let edit = session.edit,
              edit.start != initial.start || edit.end != initial.end
            {
              session.seek(edit.start)
            }
          }
          initial = nil
          target = nil
        })
    }
    .help("Shift-drag to select a range. Drag to scrub, or adjust the yellow handles to trim.")
  }

  private func selection(width: CGFloat, height: CGFloat) -> some View {
    let bounds = CGRect(x: 0, y: 0, width: width + 2 * handleWidth, height: height)
    return Path { path in
      path.addRoundedRect(in: bounds, cornerSize: CGSize(width: 5, height: 5), style: .continuous)
      path.addRoundedRect(
        in: bounds.insetBy(dx: handleWidth, dy: 2), cornerSize: CGSize(width: 2, height: 2))
    }
    .fill(.yellow, style: FillStyle(eoFill: true))
    .frame(width: bounds.width, height: height)
    .overlay(alignment: .leading) { grip }
    .overlay(alignment: .trailing) { grip }
  }

  private var grip: some View {
    Capsule().fill(.black.opacity(0.7)).frame(width: 2.5, height: 16)
      .frame(width: handleWidth)
  }
}
