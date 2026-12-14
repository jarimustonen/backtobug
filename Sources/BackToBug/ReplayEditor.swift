import AVFoundation
import ReplayCore
import SwiftUI

private func timestamp(_ seconds: Double) -> String {
  let ticks = Int((seconds * 100).rounded())
  return String(format: "%d:%02d.%02d", ticks / 6000, ticks / 100 % 60, ticks % 100)
}

struct ReplayEditor: View {
  @Bindable var session: EditorSession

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
            Button("Reset crop") {
              session.edit?.crop = CGRect(origin: .zero, size: clip.size)
            }.disabled(clip.crop.size == clip.size)
          }.padding(.horizontal, 18).padding(.vertical, 10)
          GeometryReader { proxy in
            let rect = AVMakeRect(
              aspectRatio: clip.size, insideRect: CGRect(origin: .zero, size: proxy.size))
            PlayerSurface(player: session.player)
              .overlay { CropOverlay(session: session, clip: clip) }
              .frame(width: rect.width, height: rect.height)
              .position(x: rect.midX, y: rect.midY)
          }.padding(12).background(Color.black)
          VStack(spacing: 12) {
            controls(clip)
            TrimStrip(session: session, clip: clip)
              .frame(height: 52).padding(.horizontal, 8)
            HStack {
              Text("\(timestamp(clip.start)) – \(timestamp(clip.end))")
                .monospacedDigit().foregroundStyle(.secondary)
              Button("Reset trim") {
                session.edit?.trimStart(to: 0)
                session.edit?.trimEnd(to: clip.duration)
              }.disabled(clip.start == 0 && clip.end == clip.duration)
              Spacer()
              if session.exporting {
                ProgressView().controlSize(.small)
                Text("Exporting… Close this window to cancel.")
              } else {
                Text(String(format: "%.2f s", clip.end - clip.start)).monospacedDigit()
                Button("Export copy", action: session.export)
                  .buttonStyle(.borderedProminent).controlSize(.large)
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
      if let item = event.object as? AVPlayerItem, item === session.player.currentItem,
        let clip = session.edit
      {
        session.seek(clip.end - clip.frame)
      }
    }
    .alert(
      "Couldn’t export clip",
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
    case start(CGFloat)
    case end(CGFloat)
    case playhead
  }
  @State private var target: DragTarget?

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
        }.clipShape(RoundedRectangle(cornerRadius: 5))
        Color.black.opacity(0.62).frame(width: start)
        Color.black.opacity(0.62).frame(width: width - end).offset(x: end)
        Rectangle().strokeBorder(.yellow, lineWidth: 2)
          .frame(width: end - start).offset(x: start)
        Rectangle().fill(.white).frame(width: 2, height: height + 8)
          .shadow(radius: 2).offset(x: width * session.position / clip.duration - 1)
        handle.offset(x: start - 14)
        handle.offset(x: end)
      }
      .frame(height: height)
      .contentShape(Rectangle().inset(by: -14))
      .gesture(
        DragGesture(minimumDistance: 0).onChanged { drag in
          let x = drag.startLocation.x
          if target == nil {
            if x <= start + 3 && x >= start - 16 {
              target = .start(x - start)
            } else if x >= end - 3 && x <= end + 16 {
              target = .end(x - end)
            } else {
              target = .playhead
            }
          }
          let secondsPerPoint = clip.duration / width
          switch target {
          case .start(let offset):
            session.trim(start: true, to: (drag.location.x - offset) * secondsPerPoint)
          case .end(let offset):
            session.trim(start: false, to: (drag.location.x - offset) * secondsPerPoint)
          default: session.seek(drag.location.x * secondsPerPoint)
          }
        }.onEnded { _ in target = nil })
    }
    .help("Drag the yellow handles to trim, or scrub the filmstrip and press I or O.")
  }

  private var handle: some View {
    RoundedRectangle(cornerRadius: 4).fill(.yellow).frame(width: 14)
      .overlay { Capsule().fill(.black.opacity(0.7)).frame(width: 3, height: 18) }
  }
}
