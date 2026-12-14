import ReplayCore
import SwiftUI

struct CropOverlay: View {
  let session: EditorSession
  let clip: ReplayEdit
  @State private var initial: CGRect?

  var body: some View {
    GeometryReader { proxy in
      let scale = proxy.size.width / clip.size.width
      let rect = clip.crop.applying(CGAffineTransform(scaleX: scale, y: scale))
      ZStack {
        if clip.crop.size != clip.size {
          Path { path in
            path.addRect(CGRect(origin: .zero, size: proxy.size))
            path.addRect(rect)
          }.fill(.black.opacity(0.65), style: FillStyle(eoFill: true))
          Rectangle().stroke(.white, lineWidth: 1.5)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
          ForEach(0..<9, id: \.self) { i in
            if i != 4 {
              Circle().fill(.white).frame(width: 9, height: 9).shadow(radius: 2)
                .position(
                  x: rect.minX + CGFloat(i % 3) * rect.width / 2,
                  y: rect.minY + CGFloat(i / 3) * rect.height / 2)
            }
          }
        }
        Color.clear
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 2).onChanged { drag in
          guard scale > 0 else { return }
          if initial == nil { initial = clip.crop }
          guard let initial else { return }
          let start = CGPoint(x: drag.startLocation.x / scale, y: drag.startLocation.y / scale)
          let point = CGPoint(x: drag.location.x / scale, y: drag.location.y / scale)
          let next = selection(initial, from: start, to: point, tolerance: 9 / scale)
          if next.width >= 17 && next.height >= 17 { session.edit?.crop = next }
        }.onEnded { _ in
          if let initial { session.finishCrop(from: initial) }
          initial = nil
        })
    }
  }

  private func selection(
    _ rect: CGRect, from start: CGPoint, to point: CGPoint,
    tolerance: CGFloat
  ) -> CGRect {
    let bounds = CGRect(origin: .zero, size: clip.size)
    let x = min(max(point.x, 0), bounds.width)
    let y = min(max(point.y, 0), bounds.height)
    if rect == bounds || !rect.insetBy(dx: -tolerance, dy: -tolerance).contains(start) {
      return CGRect(x: start.x, y: start.y, width: x - start.x, height: y - start.y)
        .standardized.intersection(bounds)
    }
    var left = rect.minX
    var right = rect.maxX
    var top = rect.minY
    var bottom = rect.maxY
    let horizontal = min(tolerance, rect.width / 3)
    let vertical = min(tolerance, rect.height / 3)
    if start.x <= left + horizontal {
      left = min(x, right - 17)
    } else if start.x >= right - horizontal {
      right = max(x, left + 17)
    }
    if start.y <= top + vertical {
      top = min(y, bottom - 17)
    } else if start.y >= bottom - vertical {
      bottom = max(y, top + 17)
    }
    if rect.insetBy(dx: horizontal, dy: vertical).contains(start) {
      return CGRect(
        x: min(max(0, rect.minX + point.x - start.x), bounds.width - rect.width),
        y: min(max(0, rect.minY + point.y - start.y), bounds.height - rect.height),
        width: rect.width, height: rect.height)
    }
    return CGRect(x: left, y: top, width: right - left, height: bottom - top)
  }
}
