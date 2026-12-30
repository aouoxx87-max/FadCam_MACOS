import CryptoKit
import Foundation
import Security

enum CastError: Error { case invalid, denied, unavailable, expired }
extension Data {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
  static func random(_ n: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: n)
    guard SecRandomCopyBytes(kSecRandomDefault, n, &bytes) == errSecSuccess else {
      throw CastError.unavailable
    }
    return Data(bytes)
  }
  init(hex text: String, count: Int) throws {
    guard text.utf8.count == 2 * count,
      text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw CastError.invalid }
    self.init()
    var i = text.startIndex
    while i != text.endIndex {
      let j = text.index(i, offsetBy: 2)
      append(UInt8(text[i..<j], radix: 16)!)
      i = j
    }
  }
}
struct PairWire {
  static func lp(_ fields: [Data]) -> Data {
    var out = Data()
    for f in fields {
      var size = UInt32(f.count).bigEndian
      withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
      out.append(f)
    }
    return out
  }
  let context: Data
  init(ticket: Data, phone: Data, mac: Data, attempt: Data) throws {
    guard ticket.count == 16, phone.count == 32, mac.count == 32, attempt.count == 32 else {
      throw CastError.invalid
    }
    context = Self.lp([
      Data("fadcast/1".utf8), ticket, phone, mac, Data("phone".utf8), Data("mac".utf8), attempt,
    ])
  }
  func commit(_ role: String, _ nonce: Data) -> Data {
    Data(SHA256.hash(data: Self.lp([context, Data(role.utf8), nonce])))
  }
  func digits(_ key: Data, _ phone: Data, _ mac: Data) throws -> String {
    guard key.count == 32, phone.count == 32, mac.count == 32 else { throw CastError.invalid }
    let tag = HMAC<SHA256>.authenticationCode(
      for: Self.lp([context, phone, mac]), using: SymmetricKey(data: key))
    let n = tag.prefix(8).reduce(0) { ($0 * 256 + Int($1)) % 1_000_000 }
    return String(format: "%06d", n)
  }
}
// P1 pairing is a lockstep exchange. Session/media controls are never decoded here.
struct PairEnvelope: Codable {
  let v: Int, type: String, connectionId: String, sessionId: String?, epoch: Int, seq: Int,
    requestId: String, payload: [String: Field]
  enum Field: Codable, Equatable {
    case text(String)
    case flag(Bool)
    init(from d: Decoder) throws {
      let c = try d.singleValueContainer()
      if let b = try? c.decode(Bool.self) {
        self = .flag(b)
      } else {
        self = .text(try c.decode(String.self))
      }
    }
    func encode(to e: Encoder) throws {
      var c = e.singleValueContainer()
      switch self {
      case .text(let s): try c.encode(s)
      case .flag(let b): try c.encode(b)
      }
    }
  }
  func checked(_ type: String, _ connection: String, _ seq: Int, keys: Set<String>) throws
    -> [String: Field]
  {
    guard v == 1, self.type == type, connectionId == connection, self.seq == seq, sessionId == nil,
      epoch == 0, requestId == "\(connection):\(seq)", Set(payload.keys) == keys
    else { throw CastError.invalid }
    return payload
  }
  static func frame(_ type: String, _ id: String, _ seq: Int, _ payload: [String: Field]) throws
    -> Data
  {
    let e = Self(
      v: 1, type: type, connectionId: id, sessionId: nil, epoch: 0, seq: seq,
      requestId: "\(id):\(seq)", payload: payload)
    var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(e)) as! [String: Any]
    obj["sessionId"] = NSNull()
    return PairWire.lp([try JSONSerialization.data(withJSONObject: obj)])
  }
  static func parse(_ data: Data) throws -> Self {
    guard data.count <= 262144,
      let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      o["sessionId"] is NSNull,
      Set(o.keys) == [
        "v", "type", "connectionId", "sessionId", "epoch", "seq", "requestId", "payload",
      ]
    else { throw CastError.invalid }
    return try JSONDecoder().decode(Self.self, from: data)
  }
}
