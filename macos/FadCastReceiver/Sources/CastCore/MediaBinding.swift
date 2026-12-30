import CryptoKit
import Foundation

/// A BIND never grants capture, and a valid proof says nothing about the actual selected ICE path.
struct MediaBinding {
  static let label = "EXPORTER-FadCast-Media-v1"
  let digest: Data
  init(
    session: Data, epoch: UInt64, phone: Data, mac: Data, offer: Data, answer: Data,
    phoneFingerprint: Data, macFingerprint: Data, phoneUfrag: String, macUfrag: String,
    profile: String, screenshots: Bool
  ) throws {
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    func valid(_ u: String) -> Bool {
      (4...256).contains(u.utf8.count) && u.utf8.allSatisfy { allowed.contains($0) }
    }
    guard session.count == 16, epoch > 0, epoch <= Int64.max, phone.count == 32, mac.count == 32,
      phoneFingerprint.count == 32, macFingerprint.count == 32,
      (1...240 * 1024).contains(offer.count), (1...240 * 1024).contains(answer.count),
      valid(phoneUfrag), valid(macUfrag), ["auto", "720p30", "1080p30", "720p15"].contains(profile)
    else { throw CastError.invalid }
    var be = epoch.bigEndian
    let fields: [Data] = [
      Data("fadcast/media/1".utf8), session, withUnsafeBytes(of: &be) { Data($0) }, phone, mac,
      Data(SHA256.hash(data: offer)), Data(SHA256.hash(data: answer)), phoneFingerprint,
      macFingerprint, Data(phoneUfrag.utf8), Data(macUfrag.utf8), Data("system-picker".utf8),
      Data(profile.utf8), Data([0, 0, 0, screenshots ? 1 : 0]),
    ]
    digest = Data(SHA256.hash(data: PairWire.lp(fields)))
  }
  func proof(_ exporter: Data, fromPhone: Bool) throws -> Data {
    guard exporter.count == 32 else { throw CastError.invalid }
    return Data(
      HMAC<SHA256>.authenticationCode(for: message(fromPhone), using: SymmetricKey(data: exporter)))
  }
  private func message(_ phone: Bool) -> Data {
    PairWire.lp([Data((phone ? "phone" : "mac").utf8), digest])
  }
  func verify(_ exporter: Data, fromPhone: Bool, digest other: Data, proof: Data) -> Bool {
    exporter.count == 32 && other == digest
      && HMAC<SHA256>.isValidAuthenticationCode(
        proof, authenticating: message(fromPhone), using: SymmetricKey(data: exporter))
  }
}
