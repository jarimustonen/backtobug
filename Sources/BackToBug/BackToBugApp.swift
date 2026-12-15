import AppKit
import Combine
import Network
import SwiftUI

@main
enum BackToBugApp {
  @MainActor static func main() {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if CommandLineClient.handles(arguments) { exit(CommandLineClient.run(arguments)) }
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private var editors: [URL: ReplayWindow] = [:]
  private let model = AppModel()
  private var item: NSStatusItem!
  private let popover = NSPopover()
  private var subscriptions = Set<AnyCancellable>()
  private var savedIndicator = false
  private var saveIndicatorReset: DispatchWorkItem?

  private let socket = ControlSocket(pid: getpid())
  private var listener: NWListener?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.target = self
    item.button?.action = #selector(togglePopover)
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    popover.behavior = .transient
    popover.contentSize = NSSize(width: 400, height: 590)
    popover.contentViewController = NSHostingController(rootView: PanelView(model: model))
    Publishers.CombineLatest3(model.$state, model.$settings, model.$operationError)
      .sink { [weak self] _ in DispatchQueue.main.async { self?.updateStatus() } }
      .store(in: &subscriptions)
    Publishers.CombineLatest(model.$displays, model.$settings)
      .sink { [weak self] _ in DispatchQueue.main.async { self?.resizePopover() } }
      .store(in: &subscriptions)
    model.onSave = { [weak self] in
      guard let self else { return }
      self.saveIndicatorReset?.cancel()
      self.savedIndicator = true
      self.updateStatus()
      let reset = DispatchWorkItem { [weak self] in
        self?.savedIndicator = false
        self?.model.savedMessage = nil
        self?.updateStatus()
      }
      self.saveIndicatorReset = reset
      DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: reset)
    }
    model.onEdit = { [weak self] url in
      self?.openEditor(url)
    }
    model.prepare()
    do {
      listener = try socket?.makeListener(handle: model.handle)
      listener?.stateUpdateHandler = { [weak self] state in
        if case .failed(let error) = state {
          Task { @MainActor in
            self?.model.errorMessage = "Script control unavailable: \(error.localizedDescription)"
          }
        }
      }
      listener?.start(queue: .main)
    } catch { model.errorMessage = "Script control unavailable: \(error.localizedDescription)" }
    updateStatus()
    let returningFromSetup = PermissionSetup.consume()
    if model.state == .permission || returningFromSetup { showPopover() }
  }

  private func openEditor(_ url: URL) {
    popover.performClose(nil)
    let window = editors[url] ?? ReplayWindow(url: url, model: model)
    editors[url] = window
    window.delegate = self
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? ReplayWindow else { return }
    window.session.close()
    editors.removeValue(forKey: window.session.url)
  }

  private func updateStatus() {
    let symbol =
      model.errorMessage != nil
      ? "exclamationmark.circle"
      : savedIndicator
        ? "checkmark.circle"
        : model.state == .recording
          ? "arrow.counterclockwise.circle.fill" : "arrow.counterclockwise.circle"
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Back to Bug")
    image?.isTemplate = true
    item.button?.image = image
    let shortcutHint = model.shortcutAvailable ? " — \(model.settings.shortcutLabel) to save" : ""
    item.button?.toolTip =
      model.errorMessage.map { "Back to Bug — \($0)" }
      ?? (savedIndicator
        ? "Back to Bug — Replay saved"
        : "Back to Bug — \(model.state.label)\(shortcutHint)")
    item.button?.setAccessibilityLabel(
      "Back to Bug, \(model.state.label)")
  }

  @objc private func togglePopover() {
    if NSApp.currentEvent?.type == .rightMouseUp {
      let menu = NSMenu()
      let save = menu.addItem(
        withTitle: "Save replay", action: #selector(saveReplay), keyEquivalent: "")
      save.target = self
      save.isEnabled = model.canSave
      menu.addItem(.separator())
      let open = menu.addItem(
        withTitle: "Open Back to Bug", action: #selector(showPopover), keyEquivalent: "")
      open.target = self
      let quit = menu.addItem(
        withTitle: "Quit Back to Bug", action: #selector(quit), keyEquivalent: "q")
      quit.target = self
      item.menu = menu
      item.button?.performClick(nil)
      item.menu = nil
    } else if popover.isShown {
      popover.performClose(nil)
    } else {
      showPopover()
    }
  }

  private func resizePopover() {
    let size = NSSize(width: 400, height: model.panelHeight)
    if popover.contentSize != size { popover.contentSize = size }
  }

  @objc private func showPopover() {
    guard let button = item.button else { return }
    model.refreshDisplays()
    resizePopover()
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
  }

  @objc private func saveReplay() { model.saveReplay() }
  @objc private func quit() { NSApp.terminate(nil) }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    showPopover()
    return false
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if model.isSaving || model.exporting > 0 {
      let alert = NSAlert()
      alert.messageText = "A replay is still being saved."
      alert.informativeText = "Wait for the save to finish before quitting."
      alert.addButton(withTitle: "Keep saving")
      alert.runModal()
      return .terminateCancel
    }
    Task {
      listener?.cancel()
      if let socket { unlink(socket.path) }
      await model.shutdown()
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}
