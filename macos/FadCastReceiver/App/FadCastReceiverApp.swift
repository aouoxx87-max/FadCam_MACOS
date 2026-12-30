import AppKit
import CastCore
import SwiftUI

@main struct FadCastReceiverApp: App {
  @StateObject private var receiver = Receiver()
  @Environment(\.openWindow) private var openWindow
  var body: some Scene {
    Window("FadCast Receiver", id: "receiver") {
      Panel(receiver: receiver).frame(minWidth: 420, minHeight: 340)
    }
    MenuBarExtra("FadCast", systemImage: receiver.active ? "display.badge.checkmark" : "display") {
      if let alias = receiver.connectedAlias { Text(alias) }
      Text(receiver.status)
      Button("Show Receiver") {
        openWindow(id: "receiver")
        NSApp.activate(ignoringOtherApps: true)
      }
      if receiver.active { Button("Stop discovery and disconnect") { receiver.stop() } }
      Divider()
      Button("Quit") {
        receiver.stop()
        NSApp.terminate(nil)
      }
    }
  }
}
private struct Panel: View {
  @ObservedObject var receiver: Receiver
  @State private var remember = false
  @State private var editing: String?
  @State private var alias = ""
  @State private var floating = false
  @State private var window: NSWindow?
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Nearby screen sharing").font(.title2)
      Text(receiver.status).accessibilityLabel("Status: \(receiver.status)")
      Text(
        receiver.screenSupported
          ? "Only your accepted phone may share after Android system consent. Screenshots require separate permission for this session."
          : "Screen capture is disabled in this build. Invitations never authorize audio or control."
      ).font(.callout).foregroundStyle(.secondary)
      Button(receiver.active ? "Stop and disconnect" : "Allow nearby discovery") {
        if receiver.active {
          receiver.stop()
        } else {
          remember = false
          receiver.start()
        }
      }
      if let invitation = receiver.invitation {
        Text(invitation)
        HStack {
          Button("Accept invitation") { receiver.decideInvitation(true) }
          Button("Decline") { receiver.decideInvitation(false) }
        }
      }
      if receiver.canPause { Button("Pause and clear window") { receiver.requestPause() } }
      if let code = receiver.digits {
        Text("Compare with the selected phone")
        Text(code).font(.system(.largeTitle, design: .monospaced)).privacySensitive()
        Toggle("Remember this phone", isOn: $remember)
        HStack {
          Button("Numbers match") { receiver.confirm(true, remember: remember) }
          Button("Reject") { receiver.confirm(false, remember: false) }
        }
      }
      VideoPanel(video: receiver.video, backingScale: window?.backingScaleFactor ?? 1)
      Divider()
      Text("Trusted phones").font(.headline)
      ScrollView {
        ForEach(receiver.peers.keys.sorted(), id: \.self) { id in
          HStack {
            Text(receiver.peers[id] ?? "")
            Text(String(id.prefix(8))).font(.caption)
            Spacer()
            Button("Rename") {
              editing = id
              alias = receiver.peers[id] ?? ""
            }
            Button("Forget") { receiver.forget(id) }
          }
        }
      }
      if let id = editing {
        HStack {
          TextField("Local name", text: $alias)
          Button("Save") {
            receiver.rename(id, alias)
            editing = nil
          }
          Button("Cancel") { editing = nil }
        }
      }
      Toggle("Keep window on top", isOn: $floating).onChange(of: floating) { _, _ in level() }
    }.padding().background(
      WindowReader {
        window = $0
        $0.sharingType = .none
        level()
      }
    )
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { n in
      if n.object as? NSWindow === window { receiver.stop() }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification))
    { n in if n.object as? NSWindow === window { window?.level = .normal } }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) {
      n in if n.object as? NSWindow === window { level() }
    }
    .onReceive(
      NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)
    ) { _ in receiver.stop() }
    .onReceive(
      NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
    ) { _ in receiver.stop() }
    .onReceive(
      NSWorkspace.shared.notificationCenter.publisher(
        for: NSWorkspace.sessionDidResignActiveNotification)
    ) { _ in receiver.stop() }
    .onReceive(
      DistributedNotificationCenter.default().publisher(
        for: Notification.Name("com.apple.screenIsLocked"))
    ) { _ in receiver.stop() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) {
      _ in receiver.stop()
    }
  }
  private func level() {
    guard let w = window else { return }
    w.level = floating && !w.styleMask.contains(.fullScreen) ? .floating : .normal
  }
}
private struct VideoPanel: View {
  @ObservedObject var video: ReceivedVideo
  let backingScale: CGFloat
  @State private var zoom: CGFloat = 0
  @State private var problem: String?
  var body: some View {
    if video.size != .zero {
      VStack {
        if zoom == 0 {
          MetalVideoView(video).aspectRatio(video.size, contentMode: .fit)
        } else {
          ScrollView([.horizontal, .vertical]) {
            MetalVideoView(video).frame(
              width: video.size.width * zoom / backingScale,
              height: video.size.height * zoom / backingScale)
          }
        }
        HStack {
          Picker("Zoom", selection: $zoom) {
            Text("Fit").tag(CGFloat(0))
            ForEach([0.5, 1, 1.5, 2], id: \.self) { Text("\(Int($0 * 100))%").tag(CGFloat($0)) }
          }
          Button("Save PNG…") { video.save { problem = $0 } }.disabled(!video.maySave)
        }
        if let problem { Text(problem) }
      }.onTapGesture(count: 2) { zoom = 0 }
    }
  }
}
private struct WindowReader: NSViewRepresentable {
  let found: (NSWindow) -> Void
  final class Reader: NSView {
    var found: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let w = window {
        DispatchQueue.main.async { [weak self, weak w] in
          if let w, self?.window === w { self?.found?(w) }
        }
      }
    }
  }
  func makeNSView(context: Context) -> NSView {
    let v = Reader()
    v.found = found
    return v
  }
  func updateNSView(_ view: NSView, context: Context) {}
}
