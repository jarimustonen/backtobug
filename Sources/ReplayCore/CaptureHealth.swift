import Foundation

/// Only ScreenCaptureKit callbacks indicate liveness. The encoder has its own clock.
public struct CaptureHealth {
  private var lastCallback: TimeInterval

  public init(now: TimeInterval) {
    lastCallback = now
  }

  public mutating func receivedFrame(now: TimeInterval) {
    lastCallback = now
  }

  public func isStalled(now: TimeInterval) -> Bool {
    now - lastCallback >= 3
  }
}
