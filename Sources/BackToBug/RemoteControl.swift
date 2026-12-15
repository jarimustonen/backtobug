import AppKit
import Network
import ReplayCore

enum RemoteCommand: String, Codable {
  case save, start, pause, status
}

enum SaveTarget: Equatable {
  case primary, all
  case display(UInt32)

  var argument: String? {
    switch self {
    case .primary: return nil
    case .all: return "all"
    case .display(let id): return String(id)
    }
  }

  init?(argument: Substring?) {
    guard let argument else {
      self = .primary
      return
    }
    if argument == "all" {
      self = .all
      return
    }
    guard let id = UInt32(argument), id != 0 else { return nil }
    self = .display(id)
  }
}

struct DisplayReport: Codable {
  let id: UInt32
  let name: String
  let isDefault: Bool
  let state: String
  let bufferedSeconds: Double
  var bufferAgeSeconds: Double?
  var containsCaptureGap: Bool
  var lastCaptureEvent: CaptureEvent?
  var path: String?
  var seconds: Double?
  var error: String?
}

struct CaptureEvent: Codable {
  let reason: String
  let date: Date
  let callbackAgeSeconds: Double?
  let lastFrameStatus: String?

  init(reason: String, activity: CaptureActivity?) {
    self.reason = reason
    date = Date()
    callbackAgeSeconds = activity?.callbackAt.map {
      max(0, ProcessInfo.processInfo.systemUptime - $0)
    }
    lastFrameStatus = activity?.frameStatus
  }
}

struct ControlReport: Codable {
  let command: RemoteCommand
  let status: String
  var state: String?
  var bufferedSeconds: Double?
  var bufferAgeSeconds: Double?
  var containsCaptureGap: Bool?
  var lastCaptureEvent: CaptureEvent?
  var path: String?
  var seconds: Double?
  var error: String?
  var displays: [DisplayReport]?
  var date = Date()

  static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }

  static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}

struct ControlSocket {
  let path: String

  init?(pid: pid_t) {
    var directory = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &directory, directory.count)
    guard length > 0, length <= directory.count else { return nil }
    path = (String(cString: directory) as NSString).appendingPathComponent("backtobug-\(pid).sock")
  }

  @MainActor
  func makeListener(handle: @escaping @MainActor (RemoteCommand, SaveTarget) async -> ControlReport)
    throws
    -> NWListener
  {
    unlink(path)
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .unix(path: path)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
      connection.start(queue: .main)
      let idle = Task {
        try await Task.sleep(for: .seconds(5))
        connection.cancel()
      }
      connection.receive(minimumIncompleteLength: 16, maximumLength: 16) {
        data, _, finished, error in
        idle.cancel()
        guard error == nil, finished, let data else {
          connection.cancel()
          return
        }
        let parts = String(decoding: data, as: UTF8.self).split(
          separator: " ", omittingEmptySubsequences: false)
        guard let verb = parts.first, let command = RemoteCommand(rawValue: String(verb)),
          parts.count == 1 || (command == .save && parts.count == 2),
          let target = SaveTarget(argument: parts.dropFirst().first)
        else {
          connection.cancel()
          return
        }
        Task { @MainActor in
          let report = await handle(command, target)
          let response = try? ControlReport.encoder.encode(report)
          connection.send(
            content: response, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { _ in connection.cancel() })
        }
      }
    }
    return listener
  }

  func request(_ command: RemoteCommand, target: SaveTarget = .primary, timeout: Double)
    -> ControlReport?
  {
    let connection = NWConnection(to: .unix(path: path), using: .tcp)
    defer { connection.cancel() }
    let finished = DispatchSemaphore(value: 0)
    var report: ControlReport?
    connection.stateUpdateHandler = { state in
      if case .waiting = state { connection.cancel() }
    }
    connection.start(queue: DispatchQueue(label: "BackToBug.command"))
    connection.send(
      content: Data(
        ([command.rawValue] + [target.argument].compactMap { $0 }).joined(separator: " ").utf8),
      contentContext: .finalMessage,
      isComplete: true,
      completion: .contentProcessed { error in
        if error != nil { connection.cancel() }
      })
    connection.receive(minimumIncompleteLength: 65536, maximumLength: 65536) {
      data, _, end, error in
      if end, error == nil, let data {
        report = try? ControlReport.decoder.decode(ControlReport.self, from: data)
      }
      finished.signal()
    }
    guard finished.wait(timeout: .now() + timeout) == .success, report?.command == command else {
      return nil
    }
    return report
  }
}

enum CommandLineClient {
  static let usage = """
    Usage: BackToBug save [--display ID | --all] [--json] [--timeout SECONDS]
           BackToBug start  [--json] [--timeout SECONDS]   start or resume recording
           BackToBug pause  [--json] [--timeout SECONDS]   pause recording (clears the buffer)
           BackToBug status [--json] [--timeout SECONDS]   list recorded displays, IDs and buffered seconds
           BackToBug --help

    Talks to the running Back to Bug app. Without arguments the app starts normally.
    save prints one MP4 path per saved display. Without a selector it saves the default display.
    --json prints the full report. A partial save prints the completed paths and exits 4.

    Exit codes: 0 done, 2 usage, 3 app not running, 4 refused or failed, 5 timed out.
    """

  static func handles(_ arguments: [String]) -> Bool {
    guard let first = arguments.first else { return false }
    return first != "-settings" && !first.hasPrefix("-psn_")
      && !first.hasPrefix("-NS") && !first.hasPrefix("-Apple")
  }

  static func run(_ arguments: [String]) -> Int32 {
    guard let first = arguments.first, let command = RemoteCommand(rawValue: first) else {
      print(usage)
      return arguments.first.map { ["--help", "-h", "help"].contains($0) } == true ? 0 : 2
    }
    var json = false
    var target = SaveTarget.primary
    var timeout = 30.0
    var rest = arguments.dropFirst()
    while let option = rest.popFirst() {
      switch option {
      case "--json": json = true
      case "--all", "--display":
        guard command == .save, target == .primary else {
          fputs("Use one display selector with save.\n", stderr)
          return 2
        }
        if option == "--all" {
          target = .all
        } else {
          guard let value = rest.popFirst(), let id = UInt32(value), id != 0 else {
            fputs("--display requires a numeric ID from status.\n", stderr)
            return 2
          }
          target = .display(id)
        }
      case "--timeout":
        guard let value = rest.popFirst(), let seconds = Double(value), seconds.isFinite,
          seconds > 0, seconds <= 86400
        else {
          fputs("--timeout must be greater than zero and at most 86400 seconds\n", stderr)
          return 2
        }
        timeout = seconds
      default:
        fputs("Unknown option \(option)\n\(usage)\n", stderr)
        return 2
      }
    }
    let bundleID = Bundle.main.bundleIdentifier ?? "app.backtobug.mac"
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
      .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
    guard let app = apps.first else {
      fputs("Back to Bug is not running. Start the app first.\n", stderr)
      return 3
    }
    guard apps.count == 1 else {
      fputs("Multiple copies of Back to Bug are running. Quit the extra copies first.\n", stderr)
      return 4
    }
    guard let socket = ControlSocket(pid: app.processIdentifier),
      let report = socket.request(command, target: target, timeout: timeout)
    else {
      fputs(
        "No reply from Back to Bug. Check that the running version supports script control.\n",
        stderr)
      return 5
    }
    if json, let data = try? ControlReport.encoder.encode(report) {
      print(String(decoding: data, as: UTF8.self))
    } else {
      if target == .all {
        for display in report.displays ?? [] { if let path = display.path { print(path) } }
      } else if let path = report.path {
        print(path)
      } else if report.error == nil, let state = report.state, let buffered = report.bufferedSeconds
      {
        let age = report.bufferAgeSeconds.flatMap {
          $0 >= CaptureTimeline.quietInterval ? ", last video \(Int($0)) s ago" : nil
        }
        print("\(state), \(Int(buffered.rounded())) s buffered\(age ?? "")")
        if command == .status {
          for display in report.displays ?? [] {
            print(
              "\(display.id)  \(display.name)\(display.isDefault ? " (default)" : ""): \(display.state), \(Int(display.bufferedSeconds.rounded())) s buffered"
            )
          }
        }
      }
      if let error = report.error { fputs("\(error)\n", stderr) }
    }
    return report.status == "ok" ? 0 : 4
  }
}
