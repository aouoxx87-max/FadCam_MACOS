import CoreBluetooth
import CryptoKit
import Foundation

// Owned exclusively by the receiver's main queue. CoreBluetooth does ATT long reads;
// the claim is explicitly fragmented so that even ATT MTU 23 can write with response.
final class Discovery: NSObject, CBPeripheralManagerDelegate {
  static func uuid(_ n: Int) -> CBUUID {
    CBUUID(string: String(format: "2175fa30-92fe-4d48-9cc8-da36176ea1%02d", n))
  }
  struct Claim {
    let ticket, address, pin, attempt: Data
    let expires: TimeInterval
  }
  private struct Ticket {
    let id, wire: Data
    let central: UUID, until: TimeInterval
    var bytes = Data()
    var receipt: Data?
  }
  private var ticket: Ticket?, manager: CBPeripheralManager?
  private let address: Data, port: UInt16, pin: Data
  let claim: (Claim) -> Bool, failure: (String) -> Void, ready: () -> Void
  var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  init(
    address: Data, port: UInt16, pin: Data, claim: @escaping (Claim) -> Bool,
    ready: @escaping () -> Void, failure: @escaping (String) -> Void
  ) {
    self.address = address
    self.port = port
    self.pin = pin
    self.claim = claim
    self.ready = ready
    self.failure = failure
    super.init()
    manager = CBPeripheralManager(delegate: self, queue: .main)
  }
  func stop() {
    ticket = nil
    manager?.delegate = nil
    manager?.stopAdvertising()
    manager?.removeAllServices()
    manager = nil
  }
  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    guard peripheral.state != .unknown else { return }
    guard peripheral.state == .poweredOn else {
      failure("Bluetooth is off, unavailable or denied. Check Bluetooth privacy settings.")
      return
    }
    let svc = CBMutableService(type: Self.uuid(1), primary: true)
    svc.characteristics = (2...4).map { i in
      CBMutableCharacteristic(
        type: Self.uuid(i), properties: i == 3 ? [.write] : [.read], value: nil,
        permissions: i == 3 ? [.writeable] : [.readable])
    }
    peripheral.add(svc)
  }
  func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
    guard error == nil else {
      failure("Cannot publish the nearby service.")
      return
    }
    p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.uuid(1)]])
  }
  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    if error != nil { failure("Cannot advertise on Bluetooth.") } else { ready() }
  }
  private func newTicket(_ central: UUID) throws -> Ticket {
    let id = try Data.random(16)
    let until = now + 60
    let bytes =
      Data([1]) + id + address + Data([UInt8(port >> 8), UInt8(truncatingIfNeeded: port)]) + pin
      + Data([60])
    return Ticket(id: id, wire: bytes, central: central, until: until)
  }
  func peripheralManager(_ p: CBPeripheralManager, didReceiveRead r: CBATTRequest) {
    do {
      if let t = ticket, now >= t.until { ticket = nil }
      if ticket == nil, r.characteristic.uuid == Self.uuid(2), r.offset == 0 {
        ticket = try newTicket(r.central.identifier)
      }
      guard let t = ticket, t.central == r.central.identifier else { throw CastError.denied }
      let value: Data
      if r.characteristic.uuid == Self.uuid(2), t.receipt == nil {
        value = t.wire
      } else if r.characteristic.uuid == Self.uuid(4), let receipt = t.receipt {
        value = receipt
      } else {
        throw CastError.invalid
      }
      guard r.offset >= 0, r.offset <= value.count else { throw CastError.invalid }
      r.value = Data(value.dropFirst(r.offset))
      p.respond(to: r, withResult: .success)
    } catch { p.respond(to: r, withResult: .unlikelyError) }
  }
  func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    guard let r = requests.first else { return }
    do {
      guard requests.count == 1, r.offset == 0, r.characteristic.uuid == Self.uuid(3),
        var t = ticket, t.central == r.central.identifier, now < t.until, t.receipt == nil,
        let b = r.value, b.count > 19, b.prefix(16) == t.id, b[16] == 0, b[17] == 68,
        Int(b[18]) == t.bytes.count, t.bytes.count + b.count - 19 <= 68
      else { throw CastError.invalid }
      t.bytes.append(b.dropFirst(19))
      if t.bytes.count == 68 {
        let c = Claim(
          ticket: t.id, address: Data(t.bytes[0..<4]), pin: Data(t.bytes[4..<36]),
          attempt: Data(t.bytes[36..<68]), expires: t.until)
        guard claim(c) else { throw CastError.denied }
        t.receipt = t.id + Data(SHA256.hash(data: t.bytes))
      }
      ticket = t
      p.respond(to: r, withResult: .success)
    } catch { p.respond(to: r, withResult: .invalidAttributeValueLength) }
  }
}
