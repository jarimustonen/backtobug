import Foundation

/// A callback confirms video only up to the time it arrived.
public struct CaptureTimeline {
  public static let quietInterval: TimeInterval = 3
  private var lastConfirmation: TimeInterval?
  private var position: TimeInterval = 0
  public private(set) var omittedGap = false

  public init() {}

  public mutating func nextFrame(confirmedAt time: TimeInterval, frameInterval: TimeInterval)
    -> TimeInterval?
  {
    if let previous = lastConfirmation {
      let gap = time - previous
      guard gap > 0 else { return nil }
      omittedGap = gap >= Self.quietInterval
      position += omittedGap ? frameInterval : gap
    }
    lastConfirmation = time
    return position
  }
}
