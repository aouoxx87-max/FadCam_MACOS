import Foundation
import Network

@MainActor final class ReceiverSession {
  enum Phase {
    case paired, invited, accepted, connecting, awaitingGrant, screen, bars, paused, reconnecting,
      ended
  }
  struct Invite { let profile: String, shots: Bool, mode: String }
  private var conn: NWConnection, cid: String
  private let phonePin: Data, macPin: Data, check: (NWConnection) -> Bool, video: ReceivedVideo,
    make: (NWConnection, String, Int, Invite) throws -> ProbeRuntime,
    update: (Phase, Invite?, String) -> Void,
    finished: (String) -> Void
  private var rx: Int, tx: Int, sid: String?, epoch = 1, invite: Invite?, phase: Phase = .paired,
    timer: Timer?, deadline: TimeInterval = 0, lastRx: TimeInterval = 0
  private var probe: ProbeRuntime?, decoder: ProbeDecoder?, peerPort = false, offer = false,
    answer = false, localBind = false, peerBind = false, localReady = false, peerReady = false
  private var screenFormats: ScreenFormats?, lastPresented = 0,
    lastFeedback: TimeInterval = 0, lastCount = 0, lastKey: TimeInterval = 0, actualKbps = 0,
    actualRTT = 0, actualLoss = 0, actualEncoded = 0, delayUs = -1
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  init(
    conn: NWConnection, cid: String, last: Int, phonePin: Data, macPin: Data, video: ReceivedVideo,
    valid: @escaping (NWConnection) -> Bool,
    make: @escaping (NWConnection, String, Int, Invite) throws -> ProbeRuntime,
    update: @escaping (Phase, Invite?, String) -> Void, finished: @escaping (String) -> Void
  ) {
    self.conn = conn
    self.cid = cid
    rx = last
    tx = last
    self.video = video
    self.check = valid
    self.phonePin = phonePin
    self.macPin = macPin
    self.make = make
    self.update = update
    self.finished = finished
  }
  private func valid() -> Bool { check(conn) }
  private var recoveryLimit: TimeInterval = 0, lastAU: TimeInterval = 0
  private var key: Data?, fresh: Data?, ctx: Data?, wasPaused = false, oldEpoch = 0, oldRx = 0,
    oldTx = 0, replacement = false
  var resumeWindow: Bool { phase == .reconnecting && now < deadline }
  func start() {
    move(.paired, "Authenticated. Waiting for the phone’s invitation.", 60)
    watchConnection(conn)
    readHeader()
    let t = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    timer = t
    RunLoop.main.add(t, forMode: .common)
  }
  private func watchConnection(_ c: NWConnection) {
    c.stateUpdateHandler = { [weak self, weak c] st in
      MainActor.assumeIsolated {
        guard let self, let c, self.conn === c, self.phase != .ended else { return }
        switch st {
        case .ready:
          if self.phase == .reconnecting && self.replacement {
            do {
              guard self.valid(), self.now < self.deadline else { throw CastError.expired }
              let k = try ResumeProof.exporter(c, screen: self.invite?.mode == "screen-v1")
              self.fresh = k
              self.cid = ResumeProof.cid(k)
              self.rx = 0
              self.tx = 0
              self.epoch = self.oldEpoch + 1
              self.readHeader()
            } catch { self.finish("Fresh TLS binding unavailable.", notify: false) }
          }
        case .failed, .cancelled, .waiting: self.transportLost()
        default: break
        }
      }
    }
    c.pathUpdateHandler = { [weak self, weak c] _ in
      MainActor.assumeIsolated {
        guard let self, let c, self.conn === c, self.phase != .reconnecting else { return }
        if !self.valid() { self.transportLost() }
      }
    }
  }
  private func transportLost() {
    if phase == .ended { return }
    if phase == .reconnecting {
      if replacement {
        replacement = false
        conn.stateUpdateHandler = nil
        conn.pathUpdateHandler = nil
        conn.cancel()
        fresh = nil
        ctx = nil
      }
      return
    }
    guard phase == .bars || phase == .screen || phase == .paused, key != nil else {
      finish("Authenticated connection lost.", notify: false)
      return
    }
    wasPaused = phase == .paused
    oldEpoch = epoch
    oldRx = rx
    oldTx = tx
    clearMedia()
    conn.stateUpdateHandler = nil
    conn.pathUpdateHandler = nil
    conn.cancel()
    move(.reconnecting, "Cleared video. Waiting briefly for the same authenticated phone.", 10)
    deadline = min(deadline, lastRx + 12)
    recoveryLimit = deadline
  }
  func takeReplacement(_ c: NWConnection) -> Bool {
    guard resumeWindow, !replacement else { return false }
    conn = c
    replacement = true
    watchConnection(c)
    c.start(queue: .main)
    return true
  }
  func decide(_ accept: Bool) {
    guard phase == .invited, let i = invite else { return }
    guard accept else {
      finish("Invitation declined.", type: "REJECT")
      return
    }
    move(.accepted, "Accepted. Waiting for the phone to start this invitation.", 60)
    write("ACCEPT", ["mode": i.mode, "profile": i.profile, "screenshots": i.shots])
  }
  func pause() {
    guard phase == .bars || phase == .screen else { return }
    if phase == .screen {
      video.clear()
      screenFormats?.decoder?.close()
      screenFormats = nil
      if let probe { _ = try? probe.call(19, capacity: 0) }
    } else {
      clearMedia()
    }
    move(.paused, "Paused locally. Only the phone may resume.")
    write("PAUSE_REQUEST", [:])
  }
  func stop() { finish("Stopped locally.") }
  private func move(_ p: Phase, _ text: String, _ seconds: TimeInterval = 0) {
    phase = p
    deadline = seconds > 0 ? now + seconds : 0
    update(p, invite, text)
  }
  private func clearMedia() {
    video.clear()
    screenFormats?.decoder?.close()
    screenFormats = nil
    decoder?.close()
    decoder = nil
    probe?.close()
    probe = nil
  }
  private func finish(_ reason: String, type: String = "STOP", notify: Bool = true) {
    guard phase != .ended else { return }
    phase = .ended
    key = nil
    fresh = nil
    ctx = nil
    replacement = false
    timer?.invalidate()
    timer = nil
    clearMedia()
    if notify && sid != nil && valid() {
      write(type, ["reason": type], closing: true)
    } else {
      conn.cancel()
    }
    finished(reason)
  }
  private func write(_ type: String, _ payload: [String: Any], closing: Bool = false) {
    guard let sid, valid() else {
      if !closing { finish("Route unavailable.", notify: false) }
      return
    }
    tx += 1
    do {
      let json = try JSONSerialization.data(withJSONObject: [
        "v": 1, "type": type, "connectionId": cid, "sessionId": sid, "epoch": epoch, "seq": tx,
        "requestId": "\(cid):mac:\(tx)", "payload": payload,
      ])
      guard json.count <= 262144 else { throw CastError.invalid }
      let c = conn
      c.send(
        content: PairWire.lp([json]),
        completion: .contentProcessed { [weak self] err in
          MainActor.assumeIsolated {
            if closing {
              c.cancel()
            } else if err != nil, self?.conn === c {
              self?.transportLost()
            }
          }
        })
      if closing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { c.cancel() } }
    } catch {
      conn.cancel()
      if !closing { finish("Invalid signal.", notify: false) }
    }
  }
  private func read(_ n: Int, _ cb: @escaping (Data) throws -> Void) {
    let c = conn
    c.receive(minimumIncompleteLength: n, maximumLength: n) {
      [weak self, weak c] data, _, _, error in
      MainActor.assumeIsolated {
        guard let self, let c, self.conn === c, self.phase != .ended else { return }
        guard self.valid(), error == nil, let data, data.count == n else {
          self.transportLost()
          return
        }
        do {
          try cb(data)
        } catch { self.finish("Invalid message or local link lost.", notify: false) }
      }
    }
  }
  private func readHeader() {
    read(4) { [weak self] h in
      guard let self else { return }
      let n = h.reduce(0) { $0 * 256 + Int($1) }
      guard (1...262144).contains(n) else { throw CastError.invalid }
      self.read(n) { [weak self] data in
        guard let self else { return }
        try self.handle(data)
        if self.phase != .ended { self.readHeader() }
      }
    }
  }
  private struct Envelope: Decodable {
    let v: Int, type: String, connectionId: String, sessionId: String, epoch: Int, seq: Int,
      requestId: String, payload: [String: Field]
  }
  enum Field: Decodable, Equatable {
    case text(String)
    case flag(Bool)
    case number(Int)
    init(from d: Decoder) throws {
      let c = try d.singleValueContainer()
      if let b = try? c.decode(Bool.self) {
        self = .flag(b)
      } else if let i = try? c.decode(Int.self) {
        self = .number(i)
      } else {
        self = .text(try c.decode(String.self))
      }
    }
  }
  /// One grant's FORMAT stream. Its ceiling comes from the accepted invitation, not the packet.
  @MainActor final class ScreenFormats {
    private let invite: Invite, video: ReceivedVideo
    private(set) var revision = 0
    private(set) var decoder: ScreenDecodeLane?

    init(invite: Invite, video: ReceivedVideo) {
      self.invite = invite
      self.video = video
    }

    func receive(
      _ p: [String: Field], onStale: @escaping () -> Void,
      needIDR: @escaping (Int) -> Void, failed: @escaping (Int) -> Void
    ) -> Bool {
      let longSide: Int, shortSide: Int, maxFPS: Int
      switch invite.profile {
      case "720p15": (longSide, shortSide, maxFPS) = (1280, 720, 15)
      case "720p30": (longSide, shortSide, maxFPS) = (1280, 720, 30)
      case "auto", "1080p30": (longSide, shortSide, maxFPS) = (1920, 1080, 30)
      default: return false
      }
      guard invite.mode == "screen-v1", p.count == 5, case .number(let rev) = p["revision"],
        rev > revision, case .number(let w) = p["width"], case .number(let h) = p["height"],
        case .number(let fps) = p["fps"], (1...maxFPS).contains(fps), p["rotation"] == .number(0),
        (2...shortSide).contains(min(w, h)), max(w, h) <= longSide, w % 2 == 0, h % 2 == 0
      else { return false }

      revision = rev
      decoder?.close()
      decoder = ScreenDecodeLane(
        sink: video.beginGrantedEpoch(screenshots: invite.shots, onStale: onStale),
        width: w, height: h, needIDR: { needIDR(rev) }, failed: { failed(rev) })
      return true
    }
  }

  private func handle(_ data: Data) throws {
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      Set(raw.keys) == [
        "v", "type", "connectionId", "sessionId", "epoch", "seq", "requestId", "payload",
      ]
    else { throw CastError.invalid }
    let e = try JSONDecoder().decode(Envelope.self, from: data)
    guard e.v == 1, e.connectionId == cid, e.epoch > 0, e.epoch <= epoch, e.seq == rx + 1,
      e.requestId == "\(cid):phone:\(e.seq)", e.sessionId.utf8.count == 32,
      (try? Data(hex: e.sessionId, count: 16)) != nil,
      sid == nil ? e.type == "INVITE" : sid == e.sessionId
    else { throw CastError.denied }
    if e.epoch < epoch {
      rx = e.seq
      return
    }
    // Do not consume the current sequence or refresh liveness for a rejected screen format.
    if e.type == "FORMAT" {
      if phase != .paused {
        guard phase == .screen, let screenFormats else { throw CastError.denied }
        let openedEpoch = epoch
        guard screenFormats.receive(
          e.payload, onStale: { [weak self] in self?.pause() },
          needIDR: { [weak self] rev in
            DispatchQueue.main.async {
              guard let self, self.epoch == openedEpoch, self.phase == .screen,
                self.screenFormats?.revision == rev, self.now - self.lastKey > 0.4
              else { return }
              self.lastKey = self.now
              self.write("REQUEST_IDR", [:])
            }
          },
          failed: { [weak self] rev in
            DispatchQueue.main.async {
              guard let self, self.epoch == openedEpoch, self.phase == .screen,
                self.screenFormats?.revision == rev
              else { return }
              self.finish("AVC decode failed; screen cleared.")
            }
          })
        else { return }
        lastCount = 0
        lastPresented = 0
        lastFeedback = now
        lastAU = now
      }
      rx = e.seq
      lastRx = now
      return
    }
    rx = e.seq
    lastRx = now
    let p = e.payload
    func keys(_ list: String...) throws {
      guard Set(p.keys) == Set(list) else { throw CastError.invalid }
    }
    func text(_ k: String) throws -> String {
      guard case .text(let s) = p[k] else { throw CastError.invalid }
      return s
    }
    if phase == .reconnecting
      && !["RESUME_SESSION", "RESUME_CONFIRM", "STOP", "CANCEL"].contains(e.type)
    {
      throw CastError.denied
    }
    switch e.type {
    case "RESUME_SESSION":
      try keys("nonce", "oldEpoch", "lastSeq", "paused")
      guard resumeWindow, replacement, ctx == nil, let key, let fresh, let sid,
        p["oldEpoch"] == .number(oldEpoch), case .number(let seen) = p["lastSeq"], seen >= 0,
        seen <= oldTx, case .flag(let hold) = p["paused"]
      else { throw CastError.denied }
      wasPaused = wasPaused || hold
      let a = try Data(hex: text("nonce"), count: 32)
      let b = try Data.random(32)
      var transcript = try ResumeProof.transcript(
        sid, oldEpoch, epoch, phonePin, macPin, fresh, a, b, wasPaused, seen, oldRx)
      if let invite, invite.mode == "screen-v1" {
        transcript = PairWire.lp([
          Data("fadcast/screen-resume/1".utf8), transcript,
          Data([try ProbeRuntime.screenPolicy(invite)]),
        ])
      }
      ctx = transcript
      write(
        "RESUME_CHALLENGE",
        [
          "nonce": b.hex, "paused": wasPaused, "lastSeq": oldRx,
          "proof": ResumeProof.proof(key, transcript, "mac").hex,
        ])
    case "RESUME_CONFIRM":
      try keys("proof")
      guard resumeWindow, replacement, let key, let ctx,
        ResumeProof.verify(key, ctx, "phone", try Data(hex: text("proof"), count: 32))
      else { throw CastError.denied }
      write("RESUMED", ["proof": ResumeProof.proof(key, ctx, "complete").hex])
      self.key = ResumeProof.proof(key, ctx, "rotate")
      self.fresh = nil
      self.ctx = nil
      replacement = false
      if wasPaused {
        recoveryLimit = 0
        move(.paused, "Reauthenticated; still paused.")
      } else {
        move(.accepted, "Reauthenticated; waiting for a newly bound media epoch.", 10)
      }

    case "INVITE":
      try keys("mode", "profile", "scope", "screenshots", "audio", "record", "control")
      let m = try text("mode")
      let q = try text("profile")
      guard phase == .paired, case .flag(let shots) = p["screenshots"], p["audio"] == .flag(false),
        p["record"] == .flag(false), p["control"] == .flag(false)
      else { throw CastError.denied }
      sid = e.sessionId
      if m == "synthetic-v1" {
        guard ProbeRuntime.compiled, q == "bars30", p["scope"] == .text("fixture"), !shots else {
          finish("Synthetic verification mode unavailable.", type: "REJECT")
          return
        }
      } else {
        guard ProbeRuntime.screenCompiled else {
          finish("Screen receiver is disabled in this build.", type: "REJECT")
          return
        }
        guard m == "screen-v1", ["auto", "1080p30", "720p30", "720p15"].contains(q),
          p["scope"] == .text("system-picker")
        else { throw CastError.denied }
      }
      invite = Invite(profile: q, shots: shots, mode: m)
      move(.invited, "Incoming silent invitation", 60)
    case "PING":
      try keys()
      write("PONG", [:])
    case "STOP", "CANCEL":
      try keys("reason")
      let r = try text("reason")
      finish(
        r == "MEDIA_UNAVAILABLE"
          ? "Phone could not start a confined sender. No screen was shared."
          : "Phone ended this invitation.", notify: false)
    case "START_SCREEN", "START_FIXTURE":
      try keys()
      guard phase == .accepted, let invite,
        e.type == "START_SCREEN"
          ? invite.mode == "screen-v1" && ProbeRuntime.screenCompiled
          : invite.mode == "synthetic-v1" && ProbeRuntime.compiled, let sid
      else {
        throw CastError.denied
      }
      if key == nil { key = try ResumeProof.exporter(conn, screen: invite.mode == "screen-v1") }
      let pr = try make(conn, sid, epoch, invite)
      probe = pr
      peerPort = false
      offer = false
      answer = false
      localBind = false
      peerBind = false
      localReady = false
      peerReady = false
      move(.connecting, "Negotiating the selected local UDP endpoints…", 10)
      write("PORT", ["proof": try pr.call(1, capacity: 34).hex])
    case "PORT":
      try keys("proof")
      guard phase == .connecting, !peerPort, let probe else { throw CastError.invalid }
      _ = try probe.call(2, Data(hex: text("proof"), count: 34), capacity: 0)
      peerPort = true
    case "OFFER":
      try keys("sdp")
      guard phase == .connecting, peerPort, !offer, let probe else { throw CastError.invalid }
      _ = try probe.call(4, Data(text("sdp").utf8), capacity: 0)
      offer = true
    case "BIND":
      try keys("proof")
      guard phase == .connecting, localBind, !peerBind, let probe else { throw CastError.invalid }
      _ = try probe.call(6, Data(hex: text("proof"), count: 32), capacity: 0)
      peerBind = true
    case "READY":
      try keys("proof")
      guard phase == .connecting, peerBind, !peerReady, let probe else { throw CastError.invalid }
      _ = try probe.call(8, Data(hex: text("proof"), count: 32), capacity: 0)
      peerReady = true
    case "CAPTURE_GRANTED":
      try keys("proof")
      guard let invite, invite.mode == "screen-v1", let pr = probe,
        phase == .awaitingGrant || phase == .connecting && localReady && peerReady
      else { throw CastError.denied }
      let ack = try pr.call(13, Data(hex: text("proof"), count: 32), capacity: 32)
      guard ack.count == 32 else { throw CastError.denied }
      recoveryLimit = 0
      lastAU = now
      lastFeedback = now
      lastCount = 0
      screenFormats = ScreenFormats(invite: invite, video: video)
      write("CAPTURE_ACK", ["proof": ack.hex])
      move(.screen, "System-authorized silent screen share. Waiting for an IDR.")
    case "STATS":
      try keys("kbps", "loss256", "rttMs", "targetFps", "encodedFps", "outputDelayUs")
      guard case .number(let enc) = p["encodedFps"], (0...240).contains(enc),
        case .number(let delay) = p["outputDelayUs"], (-1...2_000_000).contains(delay),
        phase == .screen || phase == .paused, case .number(let kbps) = p["kbps"],
        (0...100000).contains(kbps), case .number(let loss) = p["loss256"],
        (0...255).contains(loss), case .number(let rtt) = p["rttMs"], (0...60000).contains(rtt)
      else { throw CastError.invalid }
      actualKbps = kbps
      actualRTT = rtt
      actualLoss = loss
      actualEncoded = enc
      delayUs = delay
    case "PAUSE":
      try keys()
      guard phase == .bars || phase == .screen || phase == .paused else { throw CastError.invalid }
      clearMedia()
      move(.paused, "Paused; old frames and decoder discarded.")
      if invite?.mode == "screen-v1" { write("PAUSED_ACK", [:]) }
    case "NEXT_EPOCH":
      try keys("next")
      guard phase == .paused, p["next"] == .number(epoch + 1), epoch < 4096 else {
        throw CastError.denied
      }
      epoch += 1
      move(.accepted, "Phone authorized a fresh media epoch.", 10)
    default: throw CastError.invalid
    }
  }
  private func tick() {
    if phase == .ended { return }
    if recoveryLimit > 0 && now >= recoveryLimit {
      finish("Recovery deadline expired.", notify: false)
      return
    }
    if phase == .reconnecting {
      if now >= deadline { finish("Recovery deadline expired.", notify: false) }
      return
    }
    if (sid != nil && now - lastRx > 6.5) || !valid() {
      transportLost()
      return
    }
    if deadline > 0 && now >= deadline {
      finish("Session expired or route changed.")
      return
    }
    guard let p = probe else { return }
    do {
      if phase == .connecting && offer && !answer {
        let b = try p.call(3)
        if !b.isEmpty {
          guard let s = String(data: b, encoding: .utf8) else { throw CastError.invalid }
          answer = true
          write("ANSWER", ["sdp": s])
          localBind = true
          write("BIND", ["proof": try p.call(5, capacity: 32).hex])
        }
      }
      if phase == .connecting && peerBind && !localReady {
        let b = try p.call(7, capacity: 32)
        if b.count == 32 {
          localReady = true
          write("READY", ["proof": b.hex])
        }
      }
      if phase == .connecting && localReady && peerReady {
        if invite?.mode == "screen-v1" {
          move(
            .awaitingGrant, "Encrypted receiver ready. Awaiting Android system authorization.", 60)
        } else {
          recoveryLimit = 0
          lastAU = now
          decoder = ProbeDecoder(video.beginGrantedEpoch(screenshots: false))
          move(.bars, "Receiving synthetic bars only. No screen, audio or saving.")
        }
      }
      if phase == .screen {
        for _ in 0..<3 {
          let au: Data
          do { au = try p.call(16, capacity: 2_097_156) } catch {
            transportLost()
            return
          }
          if au.isEmpty { break }
          if let dec = screenFormats?.decoder {
            dec.submit(au)
            lastAU = now
          } else if now - lastKey > 0.4 {
            lastKey = now
            write("REQUEST_IDR", [:])
          }
        }
        if now - lastAU > 3 {
          pause()
          return
        }
        if now - lastFeedback >= 1, let dec = screenFormats?.decoder {
          let count = dec.decoded
          let fps = max(0, min(240, Int(Double(max(0, count - lastCount)) / (now - lastFeedback))))
          let displayed = video.presentedCount
          let shown = max(
            0, min(240, Int(Double(max(0, displayed - lastPresented)) / (now - lastFeedback))))
          lastPresented = displayed
          lastCount = count
          lastFeedback = now
          write("DISPLAY_FEEDBACK", ["decodedFps": fps, "presentedFps": shown])
          update(
            .screen, invite,
            "Silent screen · \(Int(video.size.width))×\(Int(video.size.height)) · \(actualEncoded) encoded / \(fps) decoded / \(shown) presented fps · \(actualKbps) kbps · RTT \(actualRTT) ms · loss \(actualLoss*100/256)% · \(dec.hardware ? "hardware":"software")"
          )
        }
      }
      if phase == .bars {
        let au: Data
        do { au = try p.call(10, capacity: 524288) } catch {
          pause()
          return
        }
        if !au.isEmpty {
          try decoder?.decode(au)
          lastAU = now
        } else if now - lastAU > 2 {
          pause()
        }
      }
    } catch { finish("Confined verification media refused or decode failed.") }
  }
}
