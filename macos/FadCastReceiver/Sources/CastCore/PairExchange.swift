import Foundation
import Network
import RouteTable
import Security

/// One exchange, on the main queue. No callbacks cross into a replacement connection.
final class PairExchange {
  typealias Field = PairEnvelope.Field
  private let conn: NWConnection, c: Discovery.Claim, local: Data, wire: PairWire, localKnown: Bool
  private let valid: () -> Bool, show: (String) -> Void, finish: (Bool, Bool) -> Void
  private var step = 0, secret = Data(), nonce = Data(), commitment = Data(), choice: Bool?,
    remoteYes = false, ended = false
  init(
    _ conn: NWConnection, _ c: Discovery.Claim, local: Data, known: Bool,
    valid: @escaping () -> Bool, show: @escaping (String) -> Void,
    finish: @escaping (Bool, Bool) -> Void
  ) throws {
    self.conn = conn
    self.c = c
    self.local = local
    localKnown = known
    self.valid = valid
    self.show = show
    self.finish = finish
    wire = try PairWire(ticket: c.ticket, phone: c.pin, mac: local, attempt: c.attempt)
  }
  func start() {
    conn.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        guard self.valid(),
          let meta = self.conn.metadata(definition: NWProtocolTLS.definition)
            as? NWProtocolTLS.Metadata
        else {
          self.close()
          return
        }
        let m = meta.securityProtocolMetadata
        let label = "EXPORTER-FadCast-Pair-v1"
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(m) == .TLSv13,
          let a = sec_protocol_metadata_get_negotiated_protocol(m),
          String(cString: a) == "fadcast/1",
          let bytes = sec_protocol_metadata_create_secret(m, label.utf8.count, label, 32)
        else {
          self.close()
          return
        }
        var key = [UInt8](repeating: 0, count: 32)
        guard fc_export_bytes(bytes, &key) == 1 else {
          self.close()
          return
        }
        self.secret = Data(key)
        self.next()
      case .failed, .cancelled, .waiting: self.close()
      default: break
      }
    }
    conn.pathUpdateHandler = { [weak self] _ in
      guard let self else { return }
      if !self.valid() { self.close() }
    }
    conn.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.close() }
  }
  var lastSequence: Int { step }
  func close(_ success: Bool = false, _ remember: Bool = false) {
    guard !ended else { return }
    ended = true
    secret.removeAll()
    nonce.removeAll()
    if !success { conn.cancel() }
    finish(success, remember)
  }
  func decide(match: Bool, remember: Bool) {
    guard !ended, step == 4, choice == nil else { return }
    guard match, valid() else {
      close()
      return
    }
    choice = remember
    completeIfConfirmed()
  }
  private func completeIfConfirmed() {
    guard remoteYes, let remember = choice else { return }
    reply("PAIR_CONFIRM", ["match": .flag(true), "remember": .flag(remember)]) {
      self.close(true, remember)
    }
  }
  private func read(_ n: Int, _ done: @escaping (Data) throws -> Void) {
    conn.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] data, _, _, error in
      guard let self, !self.ended else { return }
      do {
        guard self.valid(), error == nil, let data, data.count == n else { throw CastError.invalid }
        try done(data)
      } catch { self.close() }
    }
  }
  private func next() {
    step += 1
    read(4) { [weak self] prefix in
      guard let self else { return }
      let size = prefix.reduce(0) { $0 * 256 + Int($1) }
      guard (1...262144).contains(size) else { throw CastError.invalid }
      self.read(size) { try self.handle(PairEnvelope.parse($0)) }
    }
  }
  private func reply(_ kind: String, _ fields: [String: Field], _ then: @escaping () -> Void) {
    do {
      guard valid() else { throw CastError.denied }
      let frame = try PairEnvelope.frame(kind, c.ticket.hex, step, fields)
      conn.send(
        content: frame,
        completion: .contentProcessed { [weak self] error in
          guard let self, !self.ended else { return }
          if error == nil { then() } else { self.close() }
        })
    } catch { close() }
  }
  private func handle(_ e: PairEnvelope) throws {
    let id = c.ticket.hex
    switch step {
    case 1:
      let p = try e.checked("HELLO", id, step, keys: ["attemptId", "role", "keyId", "known"])
      guard p["attemptId"] == .text(c.attempt.hex), p["role"] == .text("phone"),
        p["keyId"] == .text(c.pin.hex), case .flag(let known) = p["known"]
      else { throw CastError.invalid }
      nonce = try Data.random(32)
      reply(
        "HELLO",
        [
          "attemptId": .text(c.attempt.hex), "role": .text("mac"), "keyId": .text(local.hex),
          "known": .flag(localKnown),
        ]
      ) { if known && self.localKnown { self.close(true, false) } else { self.next() } }
    case 2, 3:
      let kind = step == 2 ? "PAIR_COMMIT" : "PAIR_REVEAL"
      let p = try e.checked(kind, id, step, keys: ["value"])
      guard case .text(let value) = p["value"] else { throw CastError.invalid }
      let data = try Data(hex: value, count: 32)
      if step == 2 {
        commitment = data
        reply(kind, ["value": .text(wire.commit("mac", nonce).hex)]) { self.next() }
      } else {
        guard wire.commit("phone", data) == commitment else { throw CastError.denied }
        let digits = try wire.digits(secret, data, nonce)
        reply(kind, ["value": .text(nonce.hex)]) {
          self.next()
          self.show(digits)
        }
      }
    case 4:
      let p = try e.checked("PAIR_CONFIRM", id, step, keys: ["match", "remember"])
      guard p["match"] == .flag(true), case .flag = p["remember"] else { throw CastError.denied }
      remoteYes = true
      completeIfConfirmed()
    default: throw CastError.invalid
    }
  }
}
