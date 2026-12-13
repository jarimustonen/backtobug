import AppKit
import Foundation

/// Result of one remote request, written to `last-command.json` so that scripts and agents can read it.
struct ControlReport: Codable, Equatable {
  /// Request id passed in the URL (`backtobug://save?id=…`); empty for saves from the shortcut or menu.
  var id: String
  /// `save`, `start`, `pause` or `status`.
  var command: String
  /// `ok` or `error`.
  var status: String
  /// Recorder state after the request: `recording`, `paused`, `starting` or `permission`.
  var state: String?
  var bufferedSeconds: Double?
  var path: String?
  var seconds: Int?
  var error: String?
  var date: Date

  static let ok = "ok"
  static let failed = "error"

  static var fileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Back to Bug", isDirectory: true)
      .appendingPathComponent("last-command.json")
  }

  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }()

  static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  func write() {
    do {
      let url = Self.fileURL
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Self.encoder.encode(self).write(to: url, options: .atomic)
    } catch {
      // The report is a convenience for scripts; a failure to write it must not break the app.
    }
  }

  static func read() -> ControlReport? {
    guard let data = try? Data(contentsOf: fileURL) else { return nil }
    return try? decoder.decode(ControlReport.self, from: data)
  }
}

/// A request received through the `backtobug://` URL scheme.
enum RemoteCommand: String, CaseIterable {
  case save, start, pause, status
}

struct RemoteRequest {
  let command: RemoteCommand
  let id: String

  init?(url: URL) {
    guard url.scheme?.lowercased() == "backtobug",
      let command = url.host.flatMap({ RemoteCommand(rawValue: $0.lowercased()) })
    else { return nil }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    self.command = command
    self.id = String((items.first(where: { $0.name == "id" })?.value ?? "").prefix(64))
  }
}

/// The command-line client: `BackToBug save` asks the running app to save a replay and prints the path.
///
/// Exit codes: 0 done, 2 usage, 3 app not running, 4 the app refused or failed (paused, empty
/// buffer, already saving, no screen recording permission, export failed), 5 no answer in time.
enum CommandLineClient {
  static let usage = """
    Usage: BackToBug save   [--json] [--timeout SECONDS]   save a replay, print the MP4 path
           BackToBug start  [--json] [--timeout SECONDS]   start or resume recording
           BackToBug pause  [--json] [--timeout SECONDS]   pause recording (clears the buffer)
           BackToBug status [--json] [--timeout SECONDS]   print state and buffered seconds
           BackToBug --help

    Talks to the running Back to Bug app. Without arguments the app starts normally.
    --json prints the full report instead of one line.

    Exit codes: 0 done, 2 usage, 3 app not running, 4 refused or failed, 5 timed out.

    The same requests are available as URLs, backtobug://save?id=ID (also start, pause, status).
    The answer is written to ~/Library/Application Support/Back to Bug/last-command.json
    with the same id.
    """

  static func handles(_ arguments: [String]) -> Bool {
    guard let first = arguments.first else { return false }
    return RemoteCommand(rawValue: first) != nil || ["--help", "-h", "help"].contains(first)
  }

  static func run(_ arguments: [String]) -> Int32 {
    guard let first = arguments.first, let command = RemoteCommand(rawValue: first) else {
      print(usage)
      return arguments.first.map { ["--help", "-h", "help"].contains($0) } == true ? 0 : 2
    }
    var json = false
    var timeout = 30.0
    var rest = arguments.dropFirst()
    while let option = rest.popFirst() {
      switch option {
      case "--json": json = true
      case "--timeout":
        guard let value = rest.popFirst(), let seconds = Double(value), seconds > 0 else {
          fputs("--timeout needs a positive number of seconds\n", stderr)
          return 2
        }
        timeout = seconds
      default:
        fputs("Unknown option \(option)\n\(usage)\n", stderr)
        return 2
      }
    }
    let bundleID = Bundle.main.bundleIdentifier ?? "app.backtobug.mac"
    let myPID = ProcessInfo.processInfo.processIdentifier
    guard
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .contains(where: { $0.processIdentifier != myPID })
    else {
      fputs("Back to Bug is not running. Start the app first.\n", stderr)
      return 3
    }
    let id = UUID().uuidString
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // -g: do not bring the app to the front. The client is the app's own binary, so address the app
    // by its bundle path; fall back to the bundle id when run from outside a bundle.
    let target =
      Bundle.main.bundleURL.pathExtension == "app"
      ? ["-a", Bundle.main.bundleURL.path] : ["-b", bundleID]
    open.arguments = ["-g"] + target + ["backtobug://\(command.rawValue)?id=\(id)"]
    do {
      try open.run()
      open.waitUntilExit()
    } catch {
      fputs("Could not send the request: \(error.localizedDescription)\n", stderr)
      return 5
    }
    guard open.terminationStatus == 0 else {
      fputs("Could not send the request (open exited with \(open.terminationStatus))\n", stderr)
      return 5
    }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let report = ControlReport.read(), report.id == id {
        if json, let data = try? ControlReport.encoder.encode(report) {
          print(String(decoding: data, as: UTF8.self))
        } else if report.status == ControlReport.ok {
          print(summary(report))
        } else {
          fputs("\(report.error ?? "The request failed")\n", stderr)
        }
        return report.status == ControlReport.ok ? 0 : 4
      }
      Thread.sleep(forTimeInterval: 0.1)
    }
    fputs("No answer from Back to Bug within \(Int(timeout)) seconds\n", stderr)
    return 5
  }

  private static func summary(_ report: ControlReport) -> String {
    if report.command == "save", let path = report.path { return path }
    let state = report.state ?? "unknown"
    guard let buffered = report.bufferedSeconds else { return state }
    return "\(state), \(Int(buffered.rounded())) s buffered"
  }
}
