import Foundation
import XCTest

@testable import CastCore

final class SharedVectorsTests: XCTestCase {
  func testSharedPairAndMediaBindingBytes() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let data = try Data(contentsOf: root.appendingPathComponent("protocol/cast/v1/vectors.json"))
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    func str(_ k: String) throws -> String { try XCTUnwrap(obj[k] as? String) }
    func bytes(_ k: String) throws -> Data {
      let s = try str(k)
      return try Data(hex: s, count: s.count / 2)
    }
    let p = try PairWire(
      ticket: bytes("ticket"), phone: bytes("phone"), mac: bytes("mac"), attempt: bytes("attempt"))
    XCTAssertEqual(try p.commit("phone", bytes("phoneNonce")), try bytes("phoneCommit"))
    XCTAssertEqual(try p.commit("mac", bytes("macNonce")), try bytes("macCommit"))
    XCTAssertEqual(
      try p.digits(bytes("pairExporter"), bytes("phoneNonce"), bytes("macNonce")), try str("digits")
    )
    func binding(_ epoch: UInt64, _ save: Bool) throws -> MediaBinding {
      try MediaBinding(
        session: bytes("session"), epoch: epoch, phone: bytes("phone"), mac: bytes("mac"),
        offer: Data(str("offer").utf8), answer: Data(str("answer").utf8),
        phoneFingerprint: bytes("phoneFingerprint"), macFingerprint: bytes("macFingerprint"),
        phoneUfrag: str("phoneUfrag"), macUfrag: str("macUfrag"), profile: str("profile"),
        screenshots: save)
    }
    let m = try binding(1, true)
    let d = try bytes("mediaDigest")
    let k = try bytes("mediaExporter")
    let proof = try bytes("phoneProof")
    XCTAssertEqual(m.digest, d)
    XCTAssertEqual(try m.proof(k, fromPhone: false), try bytes("macProof"))
    XCTAssertTrue(m.verify(k, fromPhone: true, digest: d, proof: proof))
    XCTAssertFalse(m.verify(k, fromPhone: false, digest: d, proof: proof))
    XCTAssertFalse(try binding(2, true).verify(k, fromPhone: true, digest: d, proof: proof))
    XCTAssertFalse(try binding(1, false).verify(k, fromPhone: true, digest: d, proof: proof))
  }
  func testResumeProofPreservesPauseAndDirection() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let data = try Data(
      contentsOf: root.appendingPathComponent("protocol/cast/v1/resume-vectors.json"))
    let v = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    func b(_ k: String) throws -> Data {
      let s = try XCTUnwrap(v[k] as? String)
      return try Data(hex: s, count: s.count / 2)
    }
    func context(_ p: Bool) throws -> Data {
      try ResumeProof.transcript(
        b("sid").hex, 7, 8, b("phone"), b("mac"), b("newExporter"), b("phoneNonce"), b("macNonce"),
        p, 25, 26)
    }
    let key = try b("oldKey")
    let ctx = try context(true)
    for role in ["phone", "mac", "complete", "rotate"] {
      XCTAssertEqual(ResumeProof.proof(key, ctx, role), try b(role + "Proof"))
    }
    XCTAssertFalse(try ResumeProof.verify(key, context(false), "mac", b("macProof")))
  }
  func testWrongScopeAndLengthCannotEnterPairing() throws {
    let id = "fixture"
    let good = Data(
      (try PairEnvelope.frame(
        "PAIR_CONFIRM", id, 4, ["match": .flag(true), "remember": .flag(false)])).dropFirst(4))
    let e = try PairEnvelope.parse(good)
    XCTAssertThrowsError(try e.checked("PAIR_CONFIRM", "other", 4, keys: ["match", "remember"]))
    XCTAssertThrowsError(try e.checked("PAIR_CONFIRM", id, 3, keys: ["match", "remember"]))
    XCTAssertThrowsError(try PairEnvelope.parse(Data(repeating: 0, count: 262145)))
    XCTAssertThrowsError(try PairEnvelope.parse(Data(good.dropLast())))
  }
}
