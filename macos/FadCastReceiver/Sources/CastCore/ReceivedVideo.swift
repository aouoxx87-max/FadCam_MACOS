import AppKit
import CoreImage
import CoreVideo
import MetalKit
import SwiftUI
import UniformTypeIdentifiers

/// Main-queue presenter. The future authenticated decoder must carry the generation
/// captured when it registered its sink; a stale decode callback cannot reacquire it.
/// No screen capture API, desktop image or test-frame producer is used here.
@MainActor public final class ReceivedVideo: ObservableObject {
  @Published public private(set) var size: CGSize = .zero
  @Published public private(set) var maySave = false
  @Published public private(set) var version: UInt64 = 0
  fileprivate var image: CIImage?
  private(set) var presentedCount = 0
  private var lastPresented: UInt64 = 0
  fileprivate func presented(_ token: UUID, _ rev: UInt64) {
    if token == generation && canReceive && image != nil && rev > lastPresented {
      lastPresented = rev
      presentedCount += 1
    }
  }
  fileprivate var generation = UUID(), canReceive = false, permitted = false,
    lastTimestamp: Int64 = -1
  private weak var sink: DecodedFrameSink?
  private var stale: (() -> Void)?
  private var expiry: DispatchWorkItem?, panel: NSSavePanel?
  public init() {}
  func beginGrantedEpoch(screenshots: Bool, onStale: (() -> Void)? = nil) -> DecodedFrameSink {
    clear()
    canReceive = true
    stale = onStale
    permitted = screenshots
    let s = DecodedFrameSink(view: self, epoch: generation)
    sink = s
    return s
  }
  public func clear() {
    generation = UUID()
    presentedCount = 0
    lastPresented = 0
    sink?.revoke()
    sink = nil
    stale = nil
    canReceive = false
    permitted = false
    maySave = false
    lastTimestamp = -1
    expiry?.cancel()
    expiry = nil
    panel?.cancel(nil)
    panel = nil
    image = nil
    size = .zero
    version &+= 1
  }
  func accept(
    _ pixel: CVPixelBuffer, crop: CGRect, size dimensions: CGSize, rotation: Int, timestamp: Int64,
    epoch: UUID
  ) {
    guard canReceive, epoch == generation, timestamp > lastTimestamp else { return }
    let orientation: Int32
    switch rotation {
    case 0: orientation = 1
    case 90: orientation = 6
    case 180: orientation = 3
    case 270: orientation = 8
    default:
      clear()
      return
    }
    let raw = CIImage(cvPixelBuffer: pixel)
    guard crop.minX >= 0, crop.minY >= 0, crop.width >= 1, crop.height >= 1,
      crop.maxX <= raw.extent.width, crop.maxY <= raw.extent.height, dimensions.width >= 1,
      dimensions.height >= 1, dimensions.width <= crop.width, dimensions.height <= crop.height
    else {
      clear()
      return
    }
    let bottomLeft = CGRect(
      x: crop.minX, y: raw.extent.height - crop.maxY, width: crop.width, height: crop.height)
    let cropped = raw.cropped(to: bottomLeft).transformed(
      by: CGAffineTransform(translationX: -bottomLeft.minX, y: -bottomLeft.minY))
    let rotated = cropped.transformed(
      by: CGAffineTransform(
        scaleX: dimensions.width / crop.width, y: dimensions.height / crop.height)
    ).oriented(forExifOrientation: orientation)
    let rect = rotated.extent
    guard rect.width > 0, rect.height > 0, rect.width <= 8192, rect.height <= 8192 else {
      clear()
      return
    }
    image = rotated.transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    size = rect.size
    lastTimestamp = timestamp
    maySave = permitted
    version &+= 1
    // Loss of decoded media cannot leave the last visible frame or a save panel on screen.
    expiry?.cancel()
    let deadline = DispatchWorkItem { [weak self] in
      guard let self, self.generation == epoch, self.lastTimestamp == timestamp else { return }
      let notify = self.stale
      self.clear()
      notify?()
    }
    expiry = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: deadline)
  }
  public func save(_ failure: @escaping (String) -> Void) {
    guard maySave, image != nil, panel == nil else { return }
    let epoch = generation
    let picker = NSSavePanel()
    panel = picker
    picker.allowedContentTypes = [.png]
    picker.nameFieldStringValue = "FadCast.png"
    picker.begin { [weak self] response in
      guard let self, self.panel === picker else { return }
      self.panel = nil
      guard response == .OK, self.generation == epoch, self.maySave, let frame = self.image,
        let url = picker.url
      else { return }
      do {
        let context = CIContext()
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
          let png = context.pngRepresentation(of: frame, format: .RGBA8, colorSpace: color)
        else { throw CastError.unavailable }
        // Never overwrite, including a race after the save panel closes. Only the received image is encoded.
        try png.write(to: url, options: .withoutOverwriting)
      } catch { failure("Could not save this received frame. Choose a new writable filename.") }
    }
  }
}
@MainActor public struct MetalVideoView: NSViewRepresentable {
  @ObservedObject var video: ReceivedVideo
  public init(_ video: ReceivedVideo) { self.video = video }
  public func makeNSView(context: Context) -> MTKView {
    let v = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
    v.framebufferOnly = false
    v.isPaused = true
    v.enableSetNeedsDisplay = false
    v.clearColor = MTLClearColorMake(0, 0, 0, 1)
    return v
  }
  public func makeCoordinator() -> Renderer { Renderer() }
  public func updateNSView(_ view: MTKView, context: Context) {
    context.coordinator.image = video.image
    let token = video.generation
    let rev = video.version
    context.coordinator.didPresent =
      video.image == nil
      ? nil : { [weak video] in DispatchQueue.main.async { video?.presented(token, rev) } }
    view.delegate = context.coordinator
    view.draw()
  }
  public final class Renderer: NSObject, MTKViewDelegate {
    fileprivate var image: CIImage?
    fileprivate var didPresent: (() -> Void)?
    private var context: CIContext?, queue: MTLCommandQueue?
    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.draw() }
    public func draw(in view: MTKView) {
      guard let device = view.device, let draw = view.currentDrawable else { return }
      if context == nil {
        context = CIContext(mtlDevice: device)
        queue = device.makeCommandQueue()
      }
      guard let cmd = queue?.makeCommandBuffer() else { return }
      let bounds = CGRect(origin: .zero, size: view.drawableSize)
      let black = CIImage(color: .black).cropped(to: bounds)
      var result = black
      if let image {
        let scale = min(bounds.width / image.extent.width, bounds.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        result = scaled.transformed(
          by: CGAffineTransform(
            translationX: (bounds.width - scaled.extent.width) / 2,
            y: (bounds.height - scaled.extent.height) / 2)
        ).composited(over: black)
      }
      guard let color = CGColorSpace(name: CGColorSpace.sRGB) else { return }
      context?.render(
        result, to: draw.texture, commandBuffer: cmd, bounds: bounds, colorSpace: color)
      if let done = didPresent {
        draw.addPresentedHandler { item in if item.presentedTime > 0 { done() } }
      }
      cmd.present(draw)
      cmd.commit()
    }
  }
}
