import XCTest
@testable import LinkDigestApp
@testable import LinkDigestCore

@MainActor
final class GenericLiveAndHLSTests: XCTestCase {
  func testLocalImportMapsGenericLiveRecordingToWebLiveWithoutCreatorIdentity() throws {
    let payload = LiveRecordingIngestPayload(
      fileURL: URL(fileURLWithPath: "/tmp/demo.mp4"),
      platform: .generic,
      anchorName: nil,
      anchorID: nil,
      anchorAvatarURL: nil,
      anchorProfileURL: nil,
      title: "星橙训练营直播",
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc&token=1",
      roomID: "web-qxd-12345678",
      startedAt: Date(timeIntervalSince1970: 1_784_500_000),
      durationSeconds: 120
    )

    XCTAssertEqual(LocalImportController.liveRecordingSourceHost(.generic), "weblive")
    XCTAssertEqual(LocalImportController.liveRecordingSourceLabel(.generic), "网页直播")
    XCTAssertTrue(HistoryPlatformRegistry.isLiveRecordingHost("weblive"))
    XCTAssertEqual(HistoryPlatformRegistry.descriptor(forHost: "weblive")?.displayName, "网页直播")
    XCTAssertNil(LocalImportController.liveRecordingCreatorIdentity(payload))
    XCTAssertEqual(
      LocalImportController.liveRecordingPageURL(payload),
      "https://qxd.qianyanwy.com.cn/live2/"
    )

    let doc = try LocalImportController.liveRecordingDocument(payload, fileName: "demo.mp4")
    XCTAssertEqual(doc.platform, "weblive")
    XCTAssertEqual(doc.method, "live_recording")
    XCTAssertTrue(doc.url.hasPrefix("linkdigest-local://weblive/"))
  }

  func testGenericLiveRecordingRejectsUnsafeStreamURLViaAdmitGate() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-generic-live-gate-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let defaults = UserDefaults(suiteName: "GenericLiveAndHLSTests-\(UUID().uuidString)")!
    let prefs = LiveRecordingPreferences(defaults: defaults, applicationSupportRoot: dir)
    let controller = LiveRecordingController(
      preferences: prefs,
      ffmpegURL: URL(fileURLWithPath: "/usr/bin/true"),
      admitStreamURL: { _ in throw URLError(.unsupportedURL) }
    )

    let request = LiveRecordingRequest(
      requestId: "req-ssrf-1",
      createdAt: "2026-12-10T15:00:00Z",
      platform: .generic,
      pageURL: "https://qxd.qianyanwy.com.cn/live2/",
      roomID: "web-qxd-12345678",
      title: "私域直播",
      quality: .origin,
      variants: [
        LiveStreamVariant(quality: .origin, container: .hls, url: "https://127.0.0.1/live.m3u8"),
      ],
      referer: "https://qxd.qianyanwy.com.cn/"
    )

    let accepted = controller.start(request)
    guard case let .accepted(recordingID) = accepted else {
      return XCTFail("Expected controller to accept request before async gate check")
    }
    for _ in 0..<40 {
      if let item = controller.items.first(where: { $0.id == recordingID }),
         case .failed = item.phase {
        return
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Expected unsafe stream URL to fail recording via SSRF admit gate")
  }
}
