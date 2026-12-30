import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Real-screen decoder. Format revisions, clean aperture and RTP clock belong to this one epoch.
final class ScreenDecoder {
  private let sink: DecodedFrameSink, w: Int, h: Int
  private var vt: VTDecompressionSession?, format: CMVideoFormatDescription?, params: [Data] = [],
    last: UInt32?, ticks: Int64 = 0
  private var clean = CGRect.zero
  private let lock = NSLock()
  private var count = 0
  private(set) var hardware = false
  var decoded: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }
  init(sink: DecodedFrameSink, width: Int, height: Int) {
    self.sink = sink
    w = width
    h = height
  }
  func close() {
    if let vt {
      VTDecompressionSessionWaitForAsynchronousFrames(vt)
      VTDecompressionSessionInvalidate(vt)
    }
    vt = nil
    format = nil
  }
  deinit { close() }
  // False means no matching key/config yet: request a new IDR, never broaden to a different resolution.
  func decode(_ packet: Data) throws -> Bool {
    guard (9...2_097_156).contains(packet.count) else { throw CastError.invalid }
    let bytes = [UInt8](packet)
    let timestamp = bytes[0..<4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    var ranges: [(Int, Int)] = []
    var i = 4
    while i + 3 <= bytes.count {
      if i + 4 <= bytes.count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0
        && bytes[i + 3] == 1
      {
        ranges.append((i, i + 4))
        i += 4
      } else if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
        ranges.append((i, i + 3))
        i += 3
      } else {
        i += 1
      }
      guard ranges.count < 257 else { throw CastError.invalid }
    }
    var sps: Data?
    var pps: Data?
    var avcc = Data()
    var idr = false
    for n in ranges.indices {
      let end = n + 1 < ranges.count ? ranges[n + 1].0 : bytes.count
      guard end - ranges[n].1 >= 2 else { throw CastError.invalid }
      let u = Data(bytes[ranges[n].1..<end])
      switch u[u.startIndex] & 31 {
      case 7: sps = u
      case 8: pps = u
      case 5, 1:
        if u[u.startIndex] & 31 == 5 { idr = true }
        var len = UInt32(u.count).bigEndian
        withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
        avcc.append(u)
      case 6, 9: break
      default: throw CastError.invalid
      }
    }
    guard !avcc.isEmpty else { return false }
    if idr {
      guard let sps, let pps, (5...4096).contains(sps.count), sps[1] == 66, sps[3] <= 40,
        pps.count <= 4096
      else { throw CastError.invalid }
      if format == nil || params != [sps, pps] {
        close()
        try sps.withUnsafeBytes { a in
          try pps.withUnsafeBytes { b in
            let p = [
              a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!,
            ]
            guard
              CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: p,
                parameterSetSizes: [a.count, b.count], nalUnitHeaderLength: 4,
                formatDescriptionOut: &format) == noErr
            else { throw CastError.invalid }
          }
        }
        guard let f = format else { throw CastError.invalid }
        let d = CMVideoFormatDescriptionGetDimensions(f)
        clean = CMVideoFormatDescriptionGetCleanAperture(f, originIsAtTopLeft: true)
        guard clean.width == CGFloat(w), clean.height == CGFloat(h), d.width >= w, d.height >= h,
          d.width <= w + 15, d.height <= h + 15
        else {
          format = nil
          return false
        }
        var cb = VTDecompressionOutputCallbackRecord(
          decompressionOutputCallback: { r, _, status, _, p, t, _ in
            guard let r, status == noErr, let p else { return }
            let s = Unmanaged<ScreenDecoder>.fromOpaque(r).takeUnretainedValue()
            let extent = CGRect(
              x: 0, y: 0, width: CVPixelBufferGetWidth(p), height: CVPixelBufferGetHeight(p))
            guard extent.contains(s.clean) else { return }
            s.lock.lock()
            s.count += 1
            s.lock.unlock()
            s.sink.submit(
              p, topLeftCrop: s.clean, dimensions: CGSize(width: s.w, height: s.h), rotation: 0,
              pts: t.value)
          }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let spec =
          [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        guard
          VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: f, decoderSpecification: spec,
            imageBufferAttributes: nil, outputCallback: &cb, decompressionSessionOut: &vt) == noErr,
          let vt
        else { throw CastError.unavailable }
        var value: CFTypeRef?
        VTSessionCopyProperty(
          vt, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
          allocator: kCFAllocatorDefault, valueOut: &value)
        hardware = (value as? Bool) ?? false
        params = [sps, pps]
      }
    }
    guard let vt, let format else { return false }
    if let last {
      let step = timestamp &- last
      guard step > 0, step < UInt32.max / 2 else { return false }
      ticks += Int64(step)
    }
    last = timestamp
    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
        dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let block
    else { throw CastError.unavailable }
    let status = avcc.withUnsafeBytes {
      CMBlockBufferReplaceDataBytes(
        with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count)
    }
    guard status == noErr else { throw CastError.invalid }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMTime(value: ticks, timescale: 90000),
      decodeTimeStamp: .invalid)
    var size = avcc.count
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
      let sample,
      VTDecompressionSessionDecodeFrame(
        vt, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil) == noErr
    else { throw CastError.invalid }
    return true
  }
}
