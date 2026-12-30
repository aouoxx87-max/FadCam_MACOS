@testable import CastCore

// Both runners call the production FORMAT admission method, without starting a receiver or decoder job.
@MainActor private func checkScreenFormats() throws {
  struct Mismatch: Error, CustomStringConvertible { let description: String }
  typealias Field = ReceiverSession.Field
  for (profile, long, short, ceiling) in [
    ("720p15", 1280, 720, 15), ("720p30", 1280, 720, 30),
    ("1080p30", 1920, 1080, 30), ("auto", 1920, 1080, 30),
  ] {
    let view = ReceivedVideo()
    let formats = ReceiverSession.ScreenFormats(
      invite: .init(profile: profile, shots: true, mode: "screen-v1"), video: view)
    @MainActor func check(
      _ w: Int, _ h: Int, _ fps: Int, _ expected: Bool, rotation: Int = 0,
      revision: Int? = nil, extra: [String: Field] = [:]
    ) throws {
      let previous = formats.revision, next = revision ?? (previous + 1)
      let lane = formats.decoder, generation = view.version, size = view.size,
        permitted = view.maySave, shown = view.presentedCount
      var payload: [String: Field] = [
        "width": .number(w), "height": .number(h), "fps": .number(fps),
        "revision": .number(next), "rotation": .number(rotation),
      ]
      payload.merge(extra) { _, new in new }
      let accepted = formats.receive(payload, onStale: {}, needIDR: { _ in }, failed: { _ in })
      let whereFailed = "\(profile): \(payload), expected acceptance=\(expected)"
      guard accepted == expected else { throw Mismatch(description: whereFailed) }
      if expected {
        guard formats.revision == next, formats.decoder != nil, formats.decoder !== lane,
          view.version != generation
        else { throw Mismatch(description: "Accepted but not applied: \(whereFailed)") }
      } else {
        guard formats.revision == previous, formats.decoder === lane, view.version == generation,
          view.size == size, view.maySave == permitted, view.presentedCount == shown
        else { throw Mismatch(description: "Rejection changed receiver/display: \(whereFailed)") }
      }
    }

    // Reject without even opening the first lane, then accept the same revision at the minimum.
    try check(2, 2, 0, false)
    try check(2, 2, 1, true)
    for (w, h) in [(long, short), (short, long)] {
      try check(w, h, ceiling, true)
      for fps in (profile == "720p15" ? [16, 30, 31] : [31]) { try check(w, h, fps, false) }
      try check(w, h, 0, false)
      try check(w, h, 1, false, rotation: 90)
      try check(w, h, 1, false, revision: formats.revision)
      try check(w, h, 30, false, extra: ["profile": .text("1080p30")])
      // Rejections did not consume the next revision or replace the live decoder.
      try check(w, h, 1, true)
    }
    for (w, h) in [(long + 2, short), (short, long + 2), (long, short + 2), (short + 2, long),
                   (long - 1, short), (short, long - 1), (long, short - 1), (short - 1, long),
                   (0, 2), (2, 0)] {
      try check(w, h, 1, false)
    }
  }
}

#if FORMAT_CHECK_CLI
  @main private struct FormatCheck {
    @MainActor static func main() throws { try checkScreenFormats() }
  }
#else
  import XCTest

  final class ScreenFormatTests: XCTestCase {
    @MainActor func testNegotiatedFormatAdmission() throws { try checkScreenFormats() }
  }
#endif
