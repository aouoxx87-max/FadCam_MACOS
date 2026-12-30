import CryptoKit
import Foundation
import Network
import RouteTable
import Security

enum ResumeProof {
  static let label = "EXPORTER-FadCast-Resume-v1"
  static func exporter(_ conn: NWConnection, screen: Bool = false) throws -> Data {
    let label = screen ? "EXPORTER-FadCast-Screen-Resume-v1" : Self.label
    guard
      let m = (conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)?
        .securityProtocolMetadata,
      sec_protocol_metadata_get_negotiated_tls_protocol_version(m) == .TLSv13,
      let negotiated = sec_protocol_metadata_get_negotiated_protocol(m),
      String(cString: negotiated) == "fadcast/1",
      let d = sec_protocol_metadata_create_secret(m, label.utf8.count, label, 32)
    else { throw CastError.denied }
    var a = [UInt8](repeating: 0, count: 32)
    guard fc_export_bytes(d, &a) == 1 else { throw CastError.unavailable }
    return Data(a)
  }
  static func cid(_ key: Data) -> String {
    Data(SHA256.hash(data: PairWire.lp([Data("resume-cid".utf8), key])).prefix(16)).hex
  }
  static func transcript(
    _ sid: String, _ old: Int, _ next: Int, _ phone: Data, _ mac: Data, _ fresh: Data, _ a: Data,
    _ b: Data, _ paused: Bool, _ phoneSeen: Int, _ macSeen: Int
  ) throws -> Data {
    guard next == old + 1, old >= 1,
      [old, next, phoneSeen, macSeen].allSatisfy({ (0...Int(Int32.max)).contains($0) }),
      [phone, mac, fresh, a, b].allSatisfy({ $0.count == 32 })
    else { throw CastError.invalid }
    func nums(_ a: Int, _ b: Int) -> Data {
      var x = UInt32(a).bigEndian
      var y = UInt32(b).bigEndian
      return withUnsafeBytes(of: &x) { Data($0) } + withUnsafeBytes(of: &y) { Data($0) }
    }
    return try PairWire.lp([
      Data("fadcast/fixture-resume/1".utf8), Data(hex: sid, count: 16), nums(old, next), phone, mac,
      fresh, a, b, Data([paused ? 1 : 0]), nums(phoneSeen, macSeen),
    ])
  }
  static func proof(_ key: Data, _ ctx: Data, _ role: String) -> Data {
    Data(
      HMAC<SHA256>.authenticationCode(
        for: PairWire.lp([Data(role.utf8), ctx]), using: SymmetricKey(data: key)))
  }
  static func verify(_ key: Data, _ ctx: Data, _ role: String, _ proof: Data) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(
      proof, authenticating: PairWire.lp([Data(role.utf8), ctx]), using: SymmetricKey(data: key))
  }
}
