import XCTest

@testable import CastCore

final class PairWireTests: XCTestCase {
  func testNoMediaMessageInPairing() throws {
    let id = String(repeating: "a", count: 32)
    let frame = try PairEnvelope.frame("READY", id, 1, [:])
    let e = try PairEnvelope.parse(Data(frame.dropFirst(4)))
    XCTAssertThrowsError(try e.checked("HELLO", id, 1, keys: []))
    XCTAssertThrowsError(try e.checked("READY", id, 2, keys: []))
  }
}
