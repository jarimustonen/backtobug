import AppKit
import Foundation

/// Result of one save request, written to `last-save.json` so that scripts and agents can read it.
struct SaveReport: Codable, Equatable {
  /// Request id passed in the URL (`backtobug://save?id=…`); empty for saves from the shortcut or menu.
  var id: String
  /// `saved` or `error`.
  var status: String
  var path: String?
  var seconds: Int?
  var error: String?
  var date: Date

  static let saved = "saved"
  static let failed = "error"

  static var fileURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Back to Bug", isDirectory: true)
      .appendingPathComponent("last-save.json")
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
      // The report is a convenience for scripts; a failure to write it must not break saving.
    }
  }

  static func read() -> SaveReport? {
    guard let data = try? Data(contentsOf: fileURL) else { return nil }
    return try? decoder.decode(SaveReport.self, from: data)
  }
}

/// A request received through the `backtobug://` URL scheme.
enum RemoteCommand {
  case save(id: String)

  init?(url: URL) {
    guard url.scheme?.lowercased() == "backtobug", url.host?.lowercased() == "save" else {
      return nil
    }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let id = items.first(where: { $0.name == "id" })?.value ?? ""
    self = .save(id: String(id.prefix(64)))
  }
}

/// The command-line client: `BackToBug save` asks the running app to save a replay and prints the path.
///
/// Exit codes: 0 saved, 2 usage, 3 app not running, 4 the app could not save (paused, empty buffer,
/// already saving, export failed), 5 no answer before the timeout.
enum CommandLineClient {
  static let usage = """
    Usage: BackToBug save [--json] [--timeout SECONDS]
           BackToBug --help

    Asks the running Back to Bug app to save a replay, as the shortcut does.
    Prints the path of the saved MP4 on stdout, or with --json the full report.
    Without arguments the app starts normally.

    Exit codes: 0 saved, 2 usage, 3 app not running, 4 could not save, 5 timed out.

    The same request is available as the URL backtobug://save?id=ID, whose result is written
    to ~/Library/Application Support/Back to Bug/last-save.json with the same id.
    """

  static let commands: Set<String> = ["save", "--help", "-h", "help"]

  static func handles(_ arguments: [String]) -> Bool {
    guard let first = arguments.first else { return false }
    return commands.contains(first)
  }

  static func run(_ arguments: [String]) -> Int32 {
    guard arguments.first == "save" else {
      print(usage)
      return arguments.first == "--help" || arguments.first == "-h" || arguments.first == "help"
        ? 0 : 2
    }
    var json = false
    var timeout = 30.0
    var rest = arguments.dropFirst()[...]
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
    open.arguments = ["-g"] + target + ["backtobug://save?id=\(id)"]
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
      if let report = SaveReport.read(), report.id == id {
        if json, let data = try? SaveReport.encoder.encode(report) {
          print(String(decoding: data, as: UTF8.self))
        } else if report.status == SaveReport.saved, let path = report.path {
          print(path)
        } else {
          fputs("\(report.error ?? "Could not save a replay")\n", stderr)
        }
        return report.status == SaveReport.saved ? 0 : 4
      }
      Thread.sleep(forTimeInterval: 0.1)
    }
    fputs("No answer from Back to Bug within \(Int(timeout)) seconds\n", stderr)
    return 5
  }
}
