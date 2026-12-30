import Foundation
import Network
import RouteTable
import Security

#if FADCAST_SCREEN_INTERNAL && FADCAST_PION_PROBE
  #error("Choose exactly one internal media target")
#endif
#if FADCAST_SCREEN_INTERNAL
  import FadCastScreen
  private let mediaABI = FCScreenABI
  private let mediaReserve = FCScreenReserve
  private let mediaOp = FCScreenOp
  private let mediaClose = FCScreenClose
#elseif FADCAST_PION_PROBE
  import FadCastProbe
  private let mediaABI = FCProbeABI
  private let mediaReserve = FCProbeReserve
  private let mediaOp = FCProbeOp
  private let mediaClose = FCProbeClose
#endif

/// The normal target does not link or load a Pion framework. The probe uses only
/// the real TLS metadata and the local interface selected by the BLE listener.
final class ProbeRuntime {
  static var compiled: Bool {
    #if FADCAST_PION_PROBE
      true
    #else
      false
    #endif
  }
  static var screenCompiled: Bool {
    #if FADCAST_SCREEN_INTERNAL
      true
    #else
      false
    #endif
  }
  static func screenPolicy(_ invite: ReceiverSession.Invite) throws -> UInt8 {
    guard invite.mode == "screen-v1",
      let q = ["auto": UInt8(1), "720p30": 2, "1080p30": 3, "720p15": 4][invite.profile]
    else { throw CastError.invalid }
    return q | (invite.shots ? 128 : 0)
  }
  private var handle: UInt64 = 0
  init(
    conn: NWConnection, local: Data, iface: NWInterface, claim: Discovery.Claim, macPin: Data,
    sid: String, epoch: Int, invitation: ReceiverSession.Invite
  ) throws {
    #if FADCAST_SCREEN_INTERNAL || FADCAST_PION_PROBE
      let screen = invitation.mode == "screen-v1"
      guard screen ? Self.screenCompiled : Self.compiled,
        mediaABI() == (screen ? 0x4643_5302 : 0x4643_5001),
        let meta = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
        fc_direct_route(UInt32(iface.index), [UInt8](local), [UInt8](claim.address)) == 1
      else { throw CastError.denied }
      let bits = fc_wifi_prefix(UInt32(iface.index), [UInt8](local))
      guard bits >= 1, bits <= 30 else { throw CastError.denied }
      let label = screen ? "EXPORTER-FadCast-Screen-v1" : "EXPORTER-FadCast-Probe-v1"
      guard
        let data = sec_protocol_metadata_create_secret(
          meta.securityProtocolMetadata, label.utf8.count, label, 32)
      else { throw CastError.unavailable }
      var key = [UInt8](repeating: 0, count: 32)
      guard fc_export_bytes(data, &key) == 1 else { throw CastError.unavailable }
      let policy: UInt8
      if screen {
        policy = try Self.screenPolicy(invitation)
      } else {
        guard !invitation.shots, invitation.profile == "bars30" else { throw CastError.denied }
        policy = 0
      }
      var cfg = Data([screen ? 2 : 1, 1, UInt8(bits), policy]) + local + claim.address
      var idx = UInt32(iface.index).bigEndian
      var e = UInt64(epoch).bigEndian
      withUnsafeBytes(of: &idx) { cfg.append(contentsOf: $0) }
      cfg.append(Data(repeating: 0, count: 8))
      withUnsafeBytes(of: &e) { cfg.append(contentsOf: $0) }
      cfg.append(try Data(hex: sid, count: 16))
      cfg.append(claim.pin)
      cfg.append(macPin)
      cfg.append(contentsOf: key)
      defer {
        cfg.resetBytes(in: 0..<cfg.count)
        key.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
      }
      guard cfg.count == 144 else { throw CastError.invalid }
      handle = cfg.withUnsafeMutableBytes { mediaReserve($0.baseAddress, $0.count) }
      guard handle != 0 else { throw CastError.unavailable }
    #else
      throw CastError.unavailable
    #endif
  }
  func call(_ cmd: UInt32, _ bytes: Data = Data(), capacity: Int = 65536) throws -> Data {
    #if FADCAST_SCREEN_INTERNAL || FADCAST_PION_PROBE
      guard handle != 0, bytes.count <= 65536,
        (0...(cmd == 16 && Self.screenCompiled ? 2_097_156 : 524288)).contains(capacity)
      else {
        throw CastError.invalid
      }
      var b = bytes
      var out = Data(count: capacity)
      let n = b.withUnsafeMutableBytes { input in
        out.withUnsafeMutableBytes { output in
          mediaOp(handle, cmd, input.baseAddress, input.count, output.baseAddress, output.count)
        }
      }
      guard n >= 0 else { throw CastError.denied }
      out.count = Int(n)
      return out
    #else
      throw CastError.unavailable
    #endif
  }
  func close() {
    #if FADCAST_SCREEN_INTERNAL || FADCAST_PION_PROBE
      if handle != 0 {
        mediaClose(handle)
        handle = 0
      }
    #endif
  }
  deinit { close() }
}
