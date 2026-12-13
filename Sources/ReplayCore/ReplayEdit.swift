import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Back to Bug records upright, square-pixel video. Crop coordinates start at the top left.
public struct ReplayEdit {
  public let size: CGSize
  public let duration: Double
  public let frame: Double
  public private(set) var start = 0.0
  public private(set) var end: Double
  public var crop: CGRect
  private let asset: AVURLAsset
  private let track: AVAssetTrack
  private let cadence: CMTime

  public init(url: URL) async throws {
    let source = AVURLAsset(url: url)
    guard let video = try await source.loadTracks(withMediaType: .video).first else {
      throw ReplayError.empty
    }
    let seconds = try await source.load(.duration).seconds
    let dimensions = try await video.load(.naturalSize)
    guard seconds.isFinite, seconds > 0, dimensions.width >= 16, dimensions.height >= 16 else {
      throw ReplayError.empty
    }
    asset = source
    track = video
    size = dimensions
    duration = seconds
    end = seconds
    let fps = try await video.load(.nominalFrameRate)
    cadence = CMTime(value: 1, timescale: fps > 0 ? max(1, Int32(fps.rounded())) : 30)
    frame = min(seconds, cadence.seconds)
    crop = CGRect(origin: .zero, size: dimensions)
  }

  public mutating func trimStart(to time: Double) {
    start = max(0, min(time, end - frame))
  }

  public mutating func trimEnd(to time: Double) {
    end = min(duration, max(time, start + frame))
  }

  public mutating func selectRange(from anchor: Double, to cursor: Double) {
    let lower = (min(anchor, cursor) / frame).rounded() * frame
    let upper = (max(anchor, cursor) / frame).rounded() * frame
    start = min(duration - frame, max(0, lower))
    trimEnd(to: upper)
  }

  /// Round inward so neighboring pixels stay outside the encoded frame.
  public var pixels: CGRect {
    let bounds = crop.standardized.intersection(CGRect(origin: .zero, size: size))
    guard !bounds.isNull else { return .zero }
    let x = ceil(bounds.minX)
    let y = ceil(bounds.minY)
    return CGRect(
      x: x, y: y, width: max(0, floor((bounds.maxX - x) / 2) * 2),
      height: max(0, floor((bounds.maxY - y) / 2) * 2))
  }

  public func framePNG(at seconds: Double) async throws -> Data {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let time = CMTime(seconds: min(max(0, seconds), duration - frame), preferredTimescale: 60000)
    let image = try await generator.image(at: time).image
    let data = NSMutableData()
    guard let cropped = image.cropping(to: pixels),
      let destination = CGImageDestinationCreateWithData(
        data, UTType.png.identifier as CFString, 1, nil)
    else { throw ReplayError.export("Couldn’t crop the current frame.") }
    CGImageDestinationAddImage(destination, cropped, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw ReplayError.export("Couldn’t encode the current frame as PNG.")
    }
    return data as Data
  }

  public func export() async throws -> URL {
    let rect = pixels
    guard rect.width >= 16, rect.height >= 16 else {
      throw ReplayError.export("Select an area at least 16 × 16 pixels.")
    }
    let folder = asset.url.deletingLastPathComponent()
    let suffix = UUID().uuidString.prefix(6)
    let name = asset.url.deletingPathExtension().lastPathComponent
    let output = folder.appendingPathComponent("\(name) edited \(suffix).mp4")
    let temporary = folder.appendingPathComponent(".\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard
      let session = AVAssetExportSession(
        asset: asset, presetName: AVAssetExportPresetHighestQuality)
    else {
      throw ReplayError.export("Couldn’t create an MP4 export session.")
    }
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layer.setTransform(CGAffineTransform(translationX: -rect.minX, y: -rect.minY), at: .zero)
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.layerInstructions = [layer]
    instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
    let composition = AVMutableVideoComposition()
    composition.instructions = [instruction]
    composition.renderSize = rect.size
    composition.frameDuration = cadence
    session.videoComposition = composition
    session.timeRange = CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 60000),
      end: CMTime(seconds: end, preferredTimescale: 60000))
    session.outputURL = temporary
    session.outputFileType = .mp4
    await session.export()
    guard session.status == .completed else {
      throw session.error ?? ReplayError.export("The edited clip could not be saved.")
    }
    try FileManager.default.moveItem(at: temporary, to: output)
    return output
  }
}
