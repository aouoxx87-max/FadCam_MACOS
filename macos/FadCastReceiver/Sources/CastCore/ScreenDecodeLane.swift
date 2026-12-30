import Foundation

/// Decode off the UI owner. A slow decoder has at most two pending AUs; after a gap
/// discard its reference chain and wait for a fresh IDR. Revocation never waits on VT.
final class ScreenDecodeLane {
  private let q = DispatchQueue(label: "FadCast.ScreenDecode", qos: .userInitiated), lock = NSLock()
  private let decoder: ScreenDecoder, needIDR: () -> Void, failed: () -> Void
  private var items: [Data] = [], scheduled = false, closed = false, reset = false, usingHW = false
  init(
    sink: DecodedFrameSink, width: Int, height: Int, needIDR: @escaping () -> Void,
    failed: @escaping () -> Void
  ) {
    decoder = ScreenDecoder(sink: sink, width: width, height: height)
    self.needIDR = needIDR
    self.failed = failed
  }
  var decoded: Int { decoder.decoded }
  var hardware: Bool {
    lock.lock()
    defer { lock.unlock() }
    return usingHW
  }
  func submit(_ au: Data) {
    lock.lock()
    guard !closed else {
      lock.unlock()
      return
    }
    if items.count >= 2 {
      items.removeAll()
      reset = true
    }
    items.append(au)
    let start = !scheduled
    scheduled = true
    lock.unlock()
    if start { q.async { self.drain() } }
  }
  private func drain() {
    while true {
      lock.lock()
      guard !closed, !items.isEmpty else {
        scheduled = false
        lock.unlock()
        return
      }
      let discontinuity = reset
      reset = false
      let au = items.removeFirst()
      lock.unlock()
      if discontinuity { decoder.close() }
      do {
        if try !decoder.decode(au) { needIDR() }
        let hw = decoder.hardware
        lock.lock()
        usingHW = hw
        lock.unlock()
      } catch {
        close()
        failed()
        return
      }
    }
  }
  func close() {
    lock.lock()
    guard !closed else {
      lock.unlock()
      return
    }
    closed = true
    items.removeAll()
    lock.unlock()
    q.async { self.decoder.close() }
  }
}
