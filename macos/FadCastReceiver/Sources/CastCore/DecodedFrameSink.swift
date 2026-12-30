import CoreVideo
import Foundation

/// Capability handed to exactly one authenticated decoder epoch; it cannot start
/// an epoch. At most one unpresented buffer is retained regardless of decoder rate.
public final class DecodedFrameSink {
  private struct Frame {
    let pixel: CVPixelBuffer
    let crop: CGRect
    let size: CGSize
    let rotation: Int
    let pts: Int64
  }
  private let lock = NSLock(), epoch: UUID
  private weak var view: ReceivedVideo?
  private var pending: Frame?, scheduled = false, alive = true
  @MainActor init(view: ReceivedVideo, epoch: UUID) {
    self.view = view
    self.epoch = epoch
  }
  public func submit(
    _ pixel: CVPixelBuffer, topLeftCrop: CGRect, dimensions: CGSize, rotation: Int, pts: Int64
  ) {
    lock.lock()
    guard alive else {
      lock.unlock()
      return
    }
    pending = Frame(pixel: pixel, crop: topLeftCrop, size: dimensions, rotation: rotation, pts: pts)
    let post = !scheduled
    scheduled = true
    lock.unlock()
    if post { DispatchQueue.main.async { [weak self] in self?.drain() } }
  }
  @MainActor private func drain() {
    lock.lock()
    let f = pending
    pending = nil
    scheduled = false
    lock.unlock()
    if let f {
      view?.accept(
        f.pixel, crop: f.crop, size: f.size, rotation: f.rotation, timestamp: f.pts, epoch: epoch)
    }
  }
  func revoke() {
    lock.lock()
    alive = false
    pending = nil
    lock.unlock()
  }
}
