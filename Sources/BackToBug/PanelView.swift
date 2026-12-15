import AVFoundation
import Carbon
import ReplayCore
import SwiftUI

private enum Theme {
  static let accent = Color(nsColor: .systemBlue)
  static let link = Color(nsColor: .linkColor)
  static let success = Color(nsColor: .systemGreen)
  static let card = Color(nsColor: .controlBackgroundColor)
  static let border = Color.primary.opacity(0.08)
}

struct PanelView: View {
  @ObservedObject var model: AppModel
  @State private var showsSettings = false

  var body: some View {
    Group {
      if showsSettings {
        SettingsView(model: model) { showsSettings = false }
      } else {
        dashboard
      }
    }
    .frame(width: 400, height: model.panelHeight)
    .background(.regularMaterial)
    .tint(Theme.accent)
    .onAppear {
      model.refreshDisplays()
      Task { await model.refreshClips() }
    }
  }

  private var dashboard: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 10) {
        Image(systemName: "arrow.uturn.backward")
          .font(.system(size: 17, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 32, height: 32)
          .background(Theme.accent.gradient, in: RoundedRectangle(cornerRadius: 9))
          .accessibilityHidden(true)
        Text("Back to Bug").font(.system(size: 16, weight: .semibold))
        Spacer()
        HStack(spacing: 5) {
          Circle().fill(model.state == .recording ? Theme.success : Color.secondary)
            .frame(width: 6, height: 6)
          Text(model.state.label).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(.primary.opacity(0.05), in: Capsule())
      }

      if model.state == .permission {
        permissionCard
      } else if model.recordings.count > 1 {
        displayBuffers
      } else {
        bufferCard
      }

      if let message = model.errorMessage {
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            .accessibilityHidden(true)
          ScrollView {
            Text(message).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
          }.frame(maxHeight: 50)
          Button {
            model.errorMessage = nil
          } label: {
            Image(systemName: "xmark").frame(width: 20, height: 20)
          }
          .buttonStyle(.borderless).accessibilityLabel("Dismiss error")
        }
        .padding(10).background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
      }

      if model.recordings.count == 1 {
        if model.showsDisplaySwitcher { displaySwitcher } else { captureCard }
      }

      VStack(alignment: .leading, spacing: 10) {
        HStack {
          sectionLabel("RECENT REPLAYS")
          Spacer()
          Button("Open folder", action: model.openFolder)
            .font(.system(size: 11)).buttonStyle(.borderless).foregroundStyle(Theme.link)
        }
        if model.clips.isEmpty {
          VStack(spacing: 8) {
            Image(systemName: "play.rectangle.on.rectangle").font(.system(size: 24))
              .foregroundStyle(.secondary).accessibilityHidden(true)
            Text("No saved replays yet").font(.system(size: 12, weight: .medium))
            Text("Save a replay when you find a bug.").font(.system(size: 11))
              .foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            VStack(spacing: 0) {
              ForEach(model.clips) { clip in
                HStack(spacing: 8) {
                  Button {
                    NSWorkspace.shared.open(clip.url)
                  } label: {
                    ReplayLabel(clip: clip).id(clip)
                  }.buttonStyle(.plain)
                    .help("Click to play or drag the MP4 to attach it")
                    .onDrag {
                      guard ReplayEdit.isReplayFile(clip.url) else { return NSItemProvider() }
                      return NSItemProvider(contentsOf: clip.url) ?? NSItemProvider()
                    }
                  Button {
                    model.onEdit?(clip.url)
                  } label: {
                    Image(systemName: "crop").frame(width: 28, height: 30)
                  }.buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel("Trim and crop replay").help("Trim & Crop…")
                  Button {
                    NSWorkspace.shared.activateFileViewerSelecting([clip.url])
                  } label: {
                    Image(systemName: "folder").frame(width: 28, height: 30)
                  }.buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel("Show replay in Finder")
                }.padding(.vertical, 6)
              }
            }
          }.scrollIndicators(.automatic)
        }
      }.frame(maxHeight: .infinity)

      Divider()
      HStack(spacing: 12) {
        Button {
          showsSettings = true
        } label: {
          Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity)
        }.disabled(model.isBusy)
        Text(
          "v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.0")"
        )
        .font(.system(size: 10)).foregroundStyle(.secondary)
        Button {
          NSApp.terminate(nil)
        } label: {
          Label("Quit", systemImage: "power").frame(maxWidth: .infinity)
        }
      }.font(.system(size: 12)).buttonStyle(.bordered).controlSize(.regular)
    }.padding(20)
  }

  private var displayBuffers: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        sectionLabel("REPLAY BUFFERS")
        Spacer()
        Button(
          model.state.wantsCapture ? "Pause & clear all" : "Resume", action: model.toggleRecording
        )
        .buttonStyle(.bordered)
      }
      ScrollView {
        VStack(spacing: 8) {
          ForEach(model.recordings, id: \.id) { recording in
            HStack {
              VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                  Text(model.displayTitle(recording.id)).lineLimit(1).fontWeight(.medium)
                  if recording.id == model.settings.displayID && model.shortcutAvailable {
                    Text(model.settings.shortcutLabel).font(.caption).foregroundStyle(.secondary)
                  }
                }
                Text(displayStatus(recording))
                  .foregroundStyle(.secondary).font(.caption)
              }
              Spacer()
              Button("Save") { Task { await model.saveReplays([recording]) } }
                .disabled(model.isSaving || recording.bufferedSeconds <= 0)
                .keyboardShortcut(
                  recording.id == model.settings.displayID
                    ? KeyboardShortcut("s", modifiers: .command) : nil
                )
                .accessibilityLabel("Save replay from \(model.displayTitle(recording.id))")
            }
          }
        }
      }.frame(height: CGFloat(min(model.recordings.count, 3)) * 42)
      Button {
        Task { await model.saveReplays(model.recordings.filter { $0.bufferedSeconds > 0 }) }
      } label: {
        Label(
          model.isSaving ? "Saving…" : "Save all available replays",
          systemImage: "square.and.arrow.down"
        )
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(model.isSaving || !model.recordings.contains(where: { $0.bufferedSeconds > 0 }))
      if let message = model.savedMessage {
        Text(message).font(.caption).foregroundStyle(.secondary)
      }
    }.font(.system(size: 12)).padding(14).card()
  }

  private func displayStatus(_ recording: DisplayRecording) -> String {
    guard recording.state == .recording else { return recording.state.label }
    if let age = recording.quietSeconds {
      return "\(clock(recording.bufferedSeconds)) · Last video \(age)s ago"
    }
    return
      "\(clock(recording.bufferedSeconds)) · \(recording.bufferContainsGap ? "Gap omitted" : "Recording")"
  }

  private var pauseButton: some View {
    Button(action: model.toggleRecording) {
      Text(model.state.wantsCapture ? "Pause & clear" : "Resume")
    }
    .buttonStyle(.bordered).controlSize(.regular)
    .disabled(model.state == .permission)
    .accessibilityLabel(
      model.state.wantsCapture ? "Pause recording and clear the buffer" : "Resume recording"
    )
    .help(
      model.state.wantsCapture
        ? "Pause recording and clear the buffer" : "Resume recording with a fresh buffer")
  }

  private var captureCard: some View {
    HStack(spacing: 10) {
      Image(systemName: "display").font(.system(size: 19)).foregroundStyle(.secondary)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(model.displayName).font(.system(size: 12, weight: .medium)).lineLimit(1)
          .truncationMode(.middle).help(model.displayName)
        Text(
          "\(model.settings.quality.maximumDimension) px · \(model.settings.fps) fps · No audio"
        )
        .font(.system(size: 11)).foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      pauseButton
    }.padding(12).card()
  }

  private var displaySwitcher: some View {
    VStack(alignment: .leading, spacing: 8) {
      ScrollView {
        VStack(spacing: 4) {
          ForEach(model.displayRows) { row in
            Button {
              Task { await model.selectDisplay(row.id) }
            } label: {
              HStack(spacing: 8) {
                Image(systemName: row.isTarget ? "record.circle.fill" : "circle")
                  .foregroundStyle(row.isTarget ? Theme.accent : Color.secondary)
                  .accessibilityHidden(true)
                Text(row.title).font(.system(size: 12, weight: row.isTarget ? .semibold : .regular))
                  .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let caption = row.caption {
                  Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(Rectangle())
            }
            .buttonStyle(.bordered).controlSize(.regular)
            .overlay(
              RoundedRectangle(cornerRadius: 6)
                .strokeBorder(row.isTarget ? Theme.accent : Color.clear, lineWidth: 2)
            )
            .disabled(model.state == .permission || model.isSaving || model.isSwitchingDisplay)
            .help(row.title)
            .accessibilityLabel(row.title)
            .accessibilityValue(
              row.isTarget ? "Recording target, \(model.state.label.lowercased())" : ""
            )
            .accessibilityAddTraits(row.isTarget ? .isSelected : [])
          }
        }.padding(2)
      }.frame(height: AppModel.switcherRowsHeight(model.displayRows.count))
      if model.targetUnavailable {
        Text("Selected display unavailable. Choose another or wait for it to return.")
          .font(.system(size: 11)).foregroundStyle(.orange)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          Text(
            model.state.wantsCapture
              ? "Switching display clears the buffer." : "Choosing a display starts fresh."
          ).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
          Text(
            "\(model.settings.quality.maximumDimension) px · \(model.settings.fps) fps · No audio"
          ).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        Spacer(minLength: 4)
        pauseButton
      }
    }.padding(12).card()
  }

  private var bufferStatus: String {
    guard model.state == .recording else { return model.state.label }
    if let age = model.quietSeconds {
      return model.bufferedSeconds > 0 ? "Last video \(age)s ago" : "Waiting for video…"
    }
    if model.bufferContainsGap { return "Gap omitted" }
    return model.bufferedSeconds >= Double(model.settings.duration) - 0.1 ? "Ready" : "Filling…"
  }

  private var bufferCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        sectionLabel("REPLAY BUFFER")
        Spacer()
        Text(bufferStatus).font(.system(size: 11)).foregroundStyle(.secondary)
      }
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(clock(model.bufferedSeconds))
          .font(.system(size: 38, weight: .medium, design: .rounded)).monospacedDigit()
        Text("/ \(clock(Double(model.settings.duration)))")
          .font(.system(size: 16, weight: .medium, design: .rounded)).foregroundStyle(.secondary)
        Spacer()
      }
      ProgressView(
        value: min(model.bufferedSeconds, Double(model.settings.duration)),
        total: Double(model.settings.duration)
      )
      .progressViewStyle(.linear)
      .accessibilityLabel("Replay buffer")
      .accessibilityValue("\(Int(model.bufferedSeconds)) of \(model.settings.duration) seconds")
      Button(action: model.saveReplay) {
        HStack(spacing: 8) {
          if model.isSaving {
            ProgressView().controlSize(.small)
          } else {
            Image(systemName: model.savedMessage == nil ? "square.and.arrow.down" : "checkmark")
          }
          Text(saveButtonTitle)
            .fontWeight(.semibold)
          Spacer()
          if model.shortcutAvailable {
            Text(model.settings.shortcutLabel).font(.system(size: 11, weight: .medium))
              .padding(.horizontal, 6).padding(.vertical, 3)
              .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
          }
        }.font(.system(size: 13)).frame(maxWidth: .infinity, minHeight: 26)
      }
      .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canSave)
      .keyboardShortcut("s", modifiers: .command)
      if !model.shortcutAvailable {
        Text("Shortcut unavailable. Choose another in Settings.")
          .font(.system(size: 11)).foregroundStyle(.orange)
      }
    }.padding(16).card()
  }

  private var saveButtonTitle: String {
    if model.isSaving { return "Saving replay…" }
    if let message = model.savedMessage { return message }
    guard model.canSave else { return "Save replay" }
    if model.quietSeconds != nil || model.bufferContainsGap { return "Save buffered replay" }
    return "Save last \(replayLengthLabel(model.bufferedSeconds))"
  }

  private var permissionCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("Enable screen recording", systemImage: "display.badge.checkmark")
        .font(.system(size: 17, weight: .semibold))
      Text(
        "Allow screen access to keep a rolling replay. The replay stays in memory until you save it."
      )
      .font(.system(size: 12)).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Button {
        Task { await model.start(requestAccess: true) }
      } label: {
        Text("Enable screen recording").frame(maxWidth: .infinity, minHeight: 24)
      }.buttonStyle(.borderedProminent).controlSize(.large)
      Button("Open System Settings", action: model.openPermissions)
        .font(.system(size: 11)).buttonStyle(.borderless).foregroundStyle(Theme.link)
    }.padding(16).card()
  }

  private func clock(_ value: Double) -> String {
    let seconds = max(0, Int(value))
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
  }
}

private struct ReplayLabel: View {
  let clip: SavedClip
  @State private var durationLabel: String?
  @State private var thumbnail: CGImage?

  private var fileSize: String {
    ByteCountFormatter.string(fromByteCount: Int64(clip.bytes), countStyle: .file)
  }

  var body: some View {
    HStack(spacing: 10) {
      ZStack {
        if let thumbnail {
          Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
        } else {
          Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(Theme.link)
        }
      }
      .frame(width: 60, height: 36)
      .background(Theme.accent.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 6))
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(
          clip.date,
          format: .dateTime.month(.abbreviated).day().hour().minute().second()
        )
        .font(.system(size: 12, weight: .medium)).lineLimit(1)
        Text(
          [
            clip.url.deletingPathExtension().lastPathComponent.contains(" edited ")
              ? "Edited copy" : nil,
            clip.url.deletingPathExtension().lastPathComponent.components(separatedBy: " — ")
              .dropFirst().first,
            durationLabel, fileSize,
          ].compactMap { $0 }.joined(separator: " · ")
        )
        .font(.system(size: 11)).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
    }
    .contentShape(Rectangle())
    .task {
      guard let asset = try? ReplayEdit.localAsset(for: clip.url) else { return }
      guard let duration = try? await asset.load(.duration), duration.isNumeric, duration > .zero
      else { return }
      durationLabel = replayLengthLabel(duration.seconds, width: .abbreviated)
      let generator = AVAssetImageGenerator(asset: asset)
      generator.maximumSize = CGSize(width: 160, height: 96)
      generator.appliesPreferredTrackTransform = true
      thumbnail = try? await generator.image(at: CMTimeMultiplyByFloat64(duration, multiplier: 0.9))
        .image
    }
  }
}

private func sectionLabel(_ text: String) -> some View {
  Text(text).font(.system(size: 10, weight: .semibold)).tracking(0.8).foregroundStyle(.secondary)
}

extension View {
  fileprivate func card() -> some View {
    background(Theme.card.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border, lineWidth: 1))
  }
}

struct SettingsView: View {
  @ObservedObject var model: AppModel
  let close: () -> Void
  @State private var draft: AppSettings
  @State private var durationText: String
  @State private var draftLoginEnabled: Bool
  @State private var shortcutRejected = false
  @State private var scrollTarget: String?
  @State private var recordingShortcut = false
  @State private var shortcutMonitor: Any?
  @State private var applying = false

  init(model: AppModel, close: @escaping () -> Void) {
    self.model = model
    self.close = close
    _draft = State(initialValue: model.settings)
    _durationText = State(initialValue: model.settings.duration.formatted(.number.grouping(.never)))
    _draftLoginEnabled = State(initialValue: model.loginEnabled)
  }

  private var validDuration: Int? {
    let scanner = Scanner(string: durationText)
    guard let seconds = scanner.scanInt(), scanner.isAtEnd, (5...600).contains(seconds) else {
      return nil
    }
    return seconds
  }

  var body: some View {
    let duration = validDuration
    let presets = [15, 30, 60, 120, 300]
    let presetSelection = Binding(
      get: { duration },
      set: { if let seconds = $0 { durationText = seconds.formatted(.number.grouping(.never)) } }
    )
    VStack(alignment: .leading, spacing: 16) {
      Text("Settings").font(.system(size: 18, weight: .semibold))
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          VStack(alignment: .leading, spacing: 14) {
            sectionLabel("CAPTURE")
            settingsRow("Replay length") {
              TextField("Seconds", text: $durationText)
                .multilineTextAlignment(.trailing).frame(width: 64).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Replay length in seconds")
              Text("sec").foregroundStyle(.secondary)
            }
            Picker("Replay length presets", selection: presetSelection) {
              ForEach(presets, id: \.self) { seconds in
                Text(seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m").tag(Optional(seconds))
              }
              if !presets.contains(where: { $0 == duration }) {
                Text("Custom").tag(duration)
              }
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
              .accessibilityLabel("Replay length presets")
            if duration == nil {
              Text("Enter a length from 5 to 600 seconds.")
                .font(.system(size: 11)).foregroundStyle(.red)
            }
            Divider()
            settingsRow("Record displays") {
              Menu {
                Button {
                  draft.selectDisplays([], mainID: CGMainDisplayID())
                } label: {
                  if draft.displayID == 0 {
                    Label("Follow main display", systemImage: "checkmark")
                  } else {
                    Text("Follow main display")
                  }
                }
                Divider()
                ForEach(displayChoices, id: \.self) { id in
                  Toggle(
                    model.displayTitle(id),
                    isOn: Binding(
                      get: { draft.recordingDisplayIDs.contains(id) },
                      set: { enabled in
                        var selected = Set(draft.recordingDisplayIDs)
                        if enabled { selected.insert(id) } else { selected.remove(id) }
                        draft.selectDisplays(selected, mainID: CGMainDisplayID())
                      })
                  )
                  .toggleStyle(.automatic)
                  .disabled(draft.recordingDisplayIDs == [id])
                }
                if model.displays.count > 1 {
                  Divider()
                  Button("Select all connected displays") {
                    draft.selectDisplays(
                      Set(draft.recordingDisplayIDs + model.displays.map(\.id)),
                      mainID: CGMainDisplayID())
                  }
                }
              } label: {
                Text(displaySelectionTitle)
              }
              .frame(width: 190)
              .accessibilityLabel("Record displays, \(displaySelectionTitle)")
            }
            if draft.recordingDisplayIDs.count > 1 {
              settingsRow("Default save display") {
                Picker(
                  "Default save display",
                  selection: Binding(
                    get: { draft.displayID }, set: { draft.selectPrimaryDisplay($0) })
                ) {
                  ForEach(draft.recordingDisplayIDs.sorted(), id: \.self) { id in
                    Text(model.displayTitle(id)).tag(id)
                  }
                }.labelsHidden().frame(width: 190)
              }
            }
            settingsRow("Quality") {
              Picker("Quality", selection: $draft.quality) {
                ForEach(CaptureQuality.allCases) {
                  Text("\($0.title) · \($0.maximumDimension) px").tag($0)
                }
              }.labelsHidden().frame(width: 190, alignment: .trailing)
            }
            settingsRow("Frame rate") {
              Picker("Frame rate", selection: $draft.fps) {
                ForEach([15, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
              }.labelsHidden().frame(width: 190, alignment: .trailing)
            }
            Divider()
            settingsRow("Include cursor") {
              Toggle("Include cursor", isOn: $draft.showsCursor).labelsHidden()
            }
            if #available(macOS 15, *) {
              settingsRow("Highlight mouse clicks") {
                Toggle("Highlight mouse clicks", isOn: $draft.showsClicks).labelsHidden()
              }
            }
            Text(
              "Replay buffers share up to 512 MiB. More displays or higher quality can shorten the available replay."
            )
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }.padding(14).card()

          VStack(alignment: .leading, spacing: 12) {
            sectionLabel("SAVE REPLAYS")
            settingsRow("Global shortcut") {
              Button(recordingShortcut ? "Press shortcut…" : draft.shortcutLabel) {
                beginShortcutRecording()
              }.buttonStyle(.bordered)
                .accessibilityLabel(
                  "Global shortcut, \(recordingShortcut ? "press a shortcut" : draft.shortcutLabel)"
                )
                .help("Use Command or Control with a key. Escape cancels.")
            }
            if shortcutRejected {
              Text("Shortcut unavailable. Choose another combination.")
                .font(.system(size: 11)).foregroundStyle(.red)
            }
            Text("Use ⌘ or ⌃ with a key. Esc cancels.")
              .font(.system(size: 11)).foregroundStyle(.secondary)
            Divider()
            settingsRow("Save location") {
              Button("Choose…", action: chooseFolder).buttonStyle(.bordered)
            }
            Label(URL(fileURLWithPath: draft.folderPath).lastPathComponent, systemImage: "folder")
              .lineLimit(1).truncationMode(.middle)
            Text(draft.folderPath).font(.system(size: 11)).foregroundStyle(.secondary)
              .lineLimit(2).truncationMode(.middle).help(draft.folderPath)
          }.padding(14).card().id("shortcut")

          VStack(alignment: .leading, spacing: 14) {
            sectionLabel("GENERAL")
            settingsRow("Start recording when app opens") {
              Toggle("Start recording when app opens", isOn: $draft.autoStart).labelsHidden()
            }
            settingsRow("Allow script control") {
              Toggle("Allow script control", isOn: $draft.scriptControlEnabled).labelsHidden()
            }
            Text("Local programs running as you can start or pause recording and save replays.")
              .font(.system(size: 11)).foregroundStyle(.secondary)
            settingsRow("Launch at login") {
              Toggle("Launch at login", isOn: $draftLoginEnabled).labelsHidden()
            }
          }.padding(14).card()
          Text("Screen video only. Changing capture settings starts a fresh buffer.")
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }.font(.system(size: 12)).toggleStyle(.switch).controlSize(.small)
          .padding(1).disabled(applying)
          .scrollTargetLayout()
      }.scrollIndicators(.automatic)
        .scrollPosition(id: $scrollTarget, anchor: .top)
      Divider()
      HStack {
        Button("Cancel", action: close).buttonStyle(.bordered).disabled(applying)
          .keyboardShortcut(.cancelAction)
        Spacer()
        Button {
          guard let duration else { return }
          draft.duration = duration
          stopShortcutRecording()
          applying = true
          Task {
            guard await model.apply(draft) else {
              applying = false
              shortcutRejected = true
              scrollTarget = "shortcut"
              return
            }
            if draftLoginEnabled != model.loginEnabled {
              model.setLoginEnabled(draftLoginEnabled)
            }
            close()
          }
        } label: {
          HStack(spacing: 6) {
            if applying { ProgressView().controlSize(.small) }
            Text(applying ? "Applying…" : "Save changes").fontWeight(.semibold)
          }
        }.buttonStyle(.borderedProminent)
          .disabled(applying || recordingShortcut || duration == nil)
          .keyboardShortcut(.defaultAction)
      }.controlSize(.large)
    }
    .padding(20)
    .onDisappear { stopShortcutRecording() }
  }

  private var displaySelectionTitle: String {
    if draft.displayID == 0 { return "Follow main display" }
    let selected = draft.recordingDisplayIDs
    if selected.count == 1 { return model.displayTitle(draft.displayID) }
    return Set(selected) == Set(model.displays.map(\.id))
      ? "All \(selected.count) displays" : "\(selected.count) displays"
  }

  private var displayChoices: [UInt32] {
    let connected = model.displays.map(\.id)
    let missing = draft.recordingDisplayIDs.filter { $0 != 0 && !connected.contains($0) }
    return connected + missing
  }

  private func settingsRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    HStack(spacing: 8) {
      Text(title)
      Spacer(minLength: 8)
      content()
    }
  }

  private func chooseFolder() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.message = "Choose where Back to Bug saves your replays."
    panel.directoryURL = URL(fileURLWithPath: draft.folderPath)
    panel.begin { response in
      if response == .OK, let url = panel.url { draft.folderPath = url.path }
    }
  }

  private func beginShortcutRecording() {
    guard !recordingShortcut else { return }
    recordingShortcut = true
    shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      if event.keyCode == 53 {
        stopShortcutRecording()
        return nil
      }
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      guard flags.contains(.command) || flags.contains(.control) else {
        NSSound.beep()
        return nil
      }
      var modifiers: UInt32 = 0
      if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
      if flags.contains(.control) { modifiers |= UInt32(controlKey) }
      if flags.contains(.option) { modifiers |= UInt32(optionKey) }
      if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
      shortcutRejected = false
      draft.shortcutKey = UInt32(event.keyCode)
      draft.shortcutModifiers = modifiers
      stopShortcutRecording()
      return nil
    }
  }

  private func stopShortcutRecording() {
    if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
    shortcutMonitor = nil
    recordingShortcut = false
  }
}
