import Combine
import Foundation
import Network
import RouteTable
import Security

/// All published state, BLE, NW and user decisions are serialized on the main queue.
@MainActor public final class Receiver: ObservableObject {
  @Published public private(set) var connectedAlias: String?
  public let video = ReceivedVideo()
  public var screenSupported: Bool { ProbeRuntime.screenCompiled }
  @Published public private(set) var status = "Not discoverable"
  @Published public private(set) var active = false
  @Published public private(set) var digits: String?
  @Published public private(set) var peers: [String: String] = [:]
  @Published public private(set) var invitation: String?
  @Published public private(set) var canPause = false
  private var session: ReceiverSession?
  public func decideInvitation(_ accept: Bool) { session?.decide(accept) }
  public func requestPause() { session?.pause() }
  private var monitor: NWPathMonitor?, listener: NWListener?, ble: Discovery?, pair: PairExchange?,
    claim: Discovery.Claim?, current: Discovery.Claim?
  private var generation = UUID(), failures = 0, cooldown: TimeInterval = 0
  private let defaults = UserDefaults.standard
  public init() { peers = defaults.dictionary(forKey: "cast.peers.v1") as? [String: String] ?? [:] }
  public func rename(_ id: String, _ alias: String) {
    guard peers[id] != nil else { return }
    let v = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !v.isEmpty, v.count <= 64 else { return }
    peers[id] = v
    save()
  }
  public func forget(_ id: String) {
    if active { stop() }
    peers.removeValue(forKey: id)
    save()
  }
  private func save() { defaults.set(peers, forKey: "cast.peers.v1") }
  public func stop() { stop("Not discoverable") }
  private func stop(_ message: String) {
    let oldSession = session
    session = nil
    oldSession?.stop()
    invitation = nil
    canPause = false
    generation = UUID()
    connectedAlias = nil
    video.clear()
    active = false
    digits = nil
    current = nil
    claim = nil
    ble?.stop()
    ble = nil
    pair?.close()
    pair = nil
    listener?.cancel()
    listener = nil
    monitor?.cancel()
    monitor = nil
    status = message
  }
  public func confirm(_ match: Bool, remember: Bool) {
    guard digits != nil else { return }
    digits = nil
    status = "Waiting for both confirmations…"
    pair?.decide(match: match, remember: remember)
  }
  public func start() {
    guard !active else { return }
    guard ProcessInfo.processInfo.systemUptime >= cooldown else {
      status = "Too many unsuccessful attempts. Wait five minutes."
      return
    }
    stop("Looking for a direct Wi-Fi interface…")
    active = true
    let run = generation
    let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    self.monitor = monitor
    var selected: Int?
    var source: Data?
    monitor.pathUpdateHandler = { [weak self] path in
      MainActor.assumeIsolated {
        guard let self, self.generation == run else { return }
        let wifi = path.availableInterfaces.filter {
          $0.type == .wifi && path.usesInterfaceType(.wifi)
        }
        guard path.status == .satisfied, wifi.count == 1, let iface = wifi.first else {
          self.stop("No unambiguous active Wi-Fi link. Join the same Wi-Fi or phone hotspot.")
          return
        }
        var addr = [UInt8](repeating: 0, count: 4)
        guard fc_wifi_address(UInt32(iface.index), &addr) == 1 else {
          self.stop("No unique private IPv4 address on Wi-Fi.")
          return
        }
        if let selected {
          if selected != iface.index || source != Data(addr) { self.stop("Wi-Fi route changed.") }
          return
        }
        selected = iface.index
        source = Data(addr)
        do { try self.listen(iface, Data(addr), run) } catch {
          self.stop(
            "Could not initialize local identity or listener. Check Keychain and Local Network permissions."
          )
        }
      }
    }
    monitor.start(queue: .main)
  }
  private func listen(_ iface: NWInterface, _ addr: Data, _ run: UUID) throws {
    let ident = try Identity.open()
    let opts = NWProtocolTLS.Options()
    let o = opts.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(o, .TLSv13)
    sec_protocol_options_set_max_tls_protocol_version(o, .TLSv13)
    sec_protocol_options_add_tls_application_protocol(o, "fadcast/1")
    sec_protocol_options_set_local_identity(o, ident.identity)
    sec_protocol_options_set_peer_authentication_required(o, true)
    sec_protocol_options_set_tls_tickets_enabled(o, false)
    sec_protocol_options_set_tls_resumption_enabled(o, false)  // No resumption/tickets or PSK: no TLS 1.3 0-RTT.
    func direct(_ peer: Data) -> Bool {
      peer.count == 4 && fc_direct_route(UInt32(iface.index), [UInt8](addr), [UInt8](peer)) == 1
    }
    sec_protocol_options_set_verify_block(
      o,
      { [weak self] _, trust, done in
        MainActor.assumeIsolated {
          guard let self, self.generation == run, let c = self.current, direct(c.address),
            ProcessInfo.processInfo.systemUptime < c.expires || self.session?.resumeWindow == true
          else {
            done(false)
            return
          }
          done(Identity.verify(sec_trust_copy_ref(trust).takeRetainedValue(), pin: c.pin))
        }
      }, .main)
    guard let ip = IPv4Address(addr) else { throw CastError.invalid }
    let params = NWParameters(tls: opts)
    params.requiredInterface = iface
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
    params.preferNoProxies = true
    params.includePeerToPeer = false
    let l = try NWListener(using: params)
    listener = l
    l.stateUpdateHandler = { [weak self, weak l] state in
      MainActor.assumeIsolated {
        guard let self, self.generation == run else { return }
        switch state {
        case .ready:
          guard self.current == nil, self.session == nil else { return }
          guard let port = l?.port?.rawValue else {
            self.stop("No listener port.")
            return
          }
          self.ble = Discovery(
            address: addr, port: port, pin: ident.pin,
            claim: { [weak self] c in
              guard let self, self.generation == run, self.pair == nil, direct(c.address) else {
                return false
              }
              self.claim = c
              return true
            }, ready: { [weak self] in self?.status = "Discoverable on nearby Bluetooth" },
            failure: { [weak self] text in self?.stop(text) })
        case .failed, .waiting:
          self.stop(
            "Local listener unavailable. Check Wi-Fi, Local Network permission and firewall.")
        default: break
        }
      }
    }
    l.newConnectionHandler = { [weak self] conn in
      MainActor.assumeIsolated {
        if let self, self.generation == run, let active = self.session, active.resumeWindow,
          let original = self.current, case .hostPort(.ipv4(let remote), _) = conn.endpoint,
          remote.rawValue == original.address, direct(original.address)
        {
          if !active.takeReplacement(conn) { conn.cancel() }
          return
        }
        guard let self, self.generation == run, self.pair == nil, let c = self.claim,
          ProcessInfo.processInfo.systemUptime < c.expires,
          case .hostPort(.ipv4(let remote), _) = conn.endpoint, remote.rawValue == c.address,
          direct(c.address)
        else {
          conn.cancel()
          return
        }
        self.claim = nil
        self.current = c
        self.ble?.stop()
        self.ble = nil
        self.status = "Authenticating selected phone…"
        // Endpoint/interface are locked before starting TLS, then rechecked before each message.
        do {
          self.pair = try PairExchange(
            conn, c, local: ident.pin, known: self.peers[c.pin.hex] != nil,
            valid: { [weak self, weak conn] in
              guard let self, self.generation == run, direct(c.address),
                let path = conn?.currentPath
              else { return false }
              return path.status == .satisfied && path.usesInterfaceType(.wifi)
                && path.availableInterfaces.contains(iface)
            },
            show: { [weak self] code in
              self?.digits = code
              self?.status = "Compare both screens"
            },
            finish: { [weak self] ok, remember in
              guard let self, self.generation == run else { return }
              if ok {
                self.failures = 0
                if remember && self.peers[c.pin.hex] == nil {
                  self.peers[c.pin.hex] = "Phone · " + String(c.pin.hex.suffix(6))
                  self.save()
                }
              } else {
                self.failures += 1
                if self.failures >= 3 {
                  self.cooldown = ProcessInfo.processInfo.systemUptime + 300
                  self.failures = 0
                }
              }
              if ok, let sequence = self.pair?.lastSequence {
                self.digits = nil
                self.connectedAlias =
                  self.peers[c.pin.hex] ?? ("Phone · " + String(c.pin.hex.prefix(8)))
                let live = ReceiverSession(
                  conn: conn, cid: c.ticket.hex, last: sequence, phonePin: c.pin, macPin: ident.pin,
                  video: self.video,
                  valid: { [weak self] connection in
                    guard let self, self.generation == run, direct(c.address),
                      let path = connection.currentPath
                    else { return false }
                    return path.status == .satisfied && path.usesInterfaceType(.wifi)
                      && path.availableInterfaces.contains(iface)
                  },
                  make: { connection, sid, epoch, invitation in
                    try ProbeRuntime(
                      conn: connection, local: addr, iface: iface, claim: c, macPin: ident.pin,
                      sid: sid,
                      epoch: epoch, invitation: invitation)
                  },
                  update: { [weak self] state, i, message in
                    guard let self, self.generation == run else { return }
                    self.status = message
                    self.canPause = state == .bars || state == .screen
                    self.invitation = nil
                    if state == .invited, let i {
                      let peer = self.peers[c.pin.hex] ?? ("Phone · " + String(c.pin.hex.prefix(8)))
                      self.invitation =
                        "\(peer) · \(i.mode == "synthetic-v1" ? "numbered color bars only (no screen)" : "Android system-selected screen") · \(i.profile) · audio off · control off · screenshots \(i.shots ? "allowed" : "off")"
                    }
                  },
                  finished: { [weak self] reason in
                    guard let self, self.generation == run, self.session != nil else { return }
                    self.stop(reason)
                  })
                self.session = live
                live.start()
              } else {
                self.stop("Pairing stopped. Start discovery to retry.")
              }
            })
          self.pair?.start()
        } catch {
          conn.cancel()
          self.stop("Pairing unavailable.")
        }
      }
    }
    l.start(queue: .main)
  }
}
