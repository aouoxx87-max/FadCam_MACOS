import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes only the probe's bounded, self-contained 96×64 IDR access units; never captures the Mac display.
final class ProbeDecoder {
  private let sink: DecodedFrameSink
  private var session: VTDecompressionSession?, format: CMVideoFormatDescription?,
    params: [Data] = [], counter: Int64 = 0
  init(_ sink: DecodedFrameSink) { self.sink = sink }
  func close() {
    if let session {
      VTDecompressionSessionWaitForAsynchronousFrames(session)
      VTDecompressionSessionInvalidate(session)
    }
    session = nil
    format = nil
  }
  deinit { close() }
  func decode(_ data: Data) throws {
    guard (1...524288).contains(data.count) else { throw CastError.invalid }
    let b = [UInt8](data)
    var starts: [(Int, Int)] = []
    var i = 0
    while i + 3 <= b.count {
      if i + 4 <= b.count && b[i..<i + 4].elementsEqual([0, 0, 0, 1]) {
        starts.append((i, i + 4))
        i += 4
      } else if b[i..<i + 3].elementsEqual([0, 0, 1]) {
        starts.append((i, i + 3))
        i += 3
      } else {
        i += 1
      }
      guard starts.count <= 64 else { throw CastError.invalid }
    }
    var sps: Data?
    var pps: Data?
    var avcc = Data()
    for n in starts.indices {
      let end = n + 1 < starts.count ? starts[n + 1].0 : b.count
      guard end > starts[n].1 else { throw CastError.invalid }
      let u = Data(b[starts[n].1..<end])
      switch u[u.startIndex] & 31 {
      case 7: sps = u
      case 8: pps = u
      case 5:
        var len = UInt32(u.count).bigEndian
        withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
        avcc.append(u)
      default: break
      }
    }
    guard let sps, let pps, !avcc.isEmpty, sps.count <= 1024, pps.count <= 1024 else {
      throw CastError.invalid
    }
    if session == nil || params != [sps, pps] {
      close()
      try sps.withUnsafeBytes { a in
        try pps.withUnsafeBytes { b in
          let ps = [
            a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!,
          ]
          let sizes = [a.count, b.count]
          guard
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
              allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: ps,
              parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
              == noErr
          else { throw CastError.invalid }
        }
      }
      guard let f = format else { throw CastError.invalid }
      let dim = CMVideoFormatDescriptionGetDimensions(f)
      guard dim.width == 96, dim.height == 64 else { throw CastError.denied }
      var cb = VTDecompressionOutputCallbackRecord(
        decompressionOutputCallback: { ref, _, err, _, img, pts, _ in
          guard let ref, err == noErr, let img else { return }
          let selfRef = Unmanaged<ProbeDecoder>.fromOpaque(ref).takeUnretainedValue()
          let w = CVPixelBufferGetWidth(img)
          let h = CVPixelBufferGetHeight(img)
          guard w == 96, h == 64 else { return }
          selfRef.sink.submit(
            img, topLeftCrop: CGRect(x: 0, y: 0, width: w, height: h),
            dimensions: CGSize(width: w, height: h), rotation: 0, pts: pts.value)
        }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
      guard
        VTDecompressionSessionCreate(
          allocator: kCFAllocatorDefault, formatDescription: f, decoderSpecification: nil,
          imageBufferAttributes: nil, outputCallback: &cb, decompressionSessionOut: &session)
          == noErr
      else { throw CastError.unavailable }
      params = [sps, pps]
    }
    guard let session, let format else { throw CastError.unavailable }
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
    counter += 1
    var info = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: CMTime(value: counter, timescale: 30), decodeTimeStamp: .invalid)
    var len = avcc.count
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &info,
        sampleSizeEntryCount: 1, sampleSizeArray: &len, sampleBufferOut: &sample) == noErr,
      let sample,
      VTDecompressionSessionDecodeFrame(
        session, sampleBuffer: sample, flags: [], frameRefcon: nil, infoFlagsOut: nil) == noErr
    else { throw CastError.invalid }
  }
}
