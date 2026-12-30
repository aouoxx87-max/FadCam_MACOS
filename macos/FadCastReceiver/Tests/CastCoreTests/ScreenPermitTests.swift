import CoreVideo
import XCTest

@testable import CastCore

final class ScreenPermitTests: XCTestCase {
  @MainActor func testFixtureOrUnknownProfileCannotCreateScreenPolicy() throws {
    XCTAssertThrowsError(
      try ProbeRuntime.screenPolicy(.init(profile: "bars30", shots: false, mode: "synthetic-v1")))
    XCTAssertThrowsError(
      try ProbeRuntime.screenPolicy(.init(profile: "bars30", shots: true, mode: "screen-v1")))
    XCTAssertEqual(
      try ProbeRuntime.screenPolicy(.init(profile: "720p15", shots: true, mode: "screen-v1")), 132)
  }
  @MainActor func testScreenshotNeedsCurrentPermittedFrameAndIsCleared() async throws {
    var pixel: CVPixelBuffer?
    XCTAssertEqual(
      CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
    let p = try XCTUnwrap(pixel)
    CVPixelBufferLockBaseAddress(p, [])
    if let base = CVPixelBufferGetBaseAddress(p) { memset(base, 0, CVPixelBufferGetDataSize(p)) }
    CVPixelBufferUnlockBaseAddress(p, [])
    let v = ReceivedVideo()
    let first = v.beginGrantedEpoch(screenshots: false)
    let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
    first.submit(p, topLeftCrop: rect, dimensions: rect.size, rotation: 0, pts: 1)
    await barrier()
    XCTAssertFalse(v.maySave)
    let next = v.beginGrantedEpoch(screenshots: true)
    XCTAssertFalse(v.maySave)
    next.submit(p, topLeftCrop: rect, dimensions: rect.size, rotation: 0, pts: 2)
    await barrier()
    XCTAssertTrue(v.maySave)
    v.clear()
    next.submit(p, topLeftCrop: rect, dimensions: rect.size, rotation: 0, pts: 3)
    await barrier()
    XCTAssertFalse(v.maySave)
    XCTAssertEqual(v.size, .zero)
  }
  private func barrier() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }
}
