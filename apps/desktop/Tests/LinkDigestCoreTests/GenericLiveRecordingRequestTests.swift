import XCTest
@testable import LinkDigestCore

final class GenericLiveRecordingRequestTests: XCTestCase {
  func testDecodeGenericLiveRecordingWithOriginDefaultRefererAndHLSOrFLV() throws {
    let payload: [String: Any] = [
      "kind": "liveRecording",
      "version": 1,
      "requestId": "req-generic-live-1",
      "createdAt": "2026-12-10T15:00:00Z",
      "platform": "generic",
      "pageURL": "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc&token=secret",
      "roomID": "web-qxd-1234abcd",
      "title": "私域直播课",
      "quality": "origin",
      "variants": [
        [
          "quality": "origin",
          "container": "flv",
          "url": "https://cdn.example.test/live/stream.flv?sign=1",
          "label": "FLV · stream",
        ],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    let request = try XCTUnwrap(try LiveRecordingRequest.decode(data))
    XCTAssertEqual(request.platform, .generic)
    XCTAssertEqual(request.referer, "https://qxd.qianyanwy.com.cn/")
    XCTAssertEqual(request.selectedVariant()?.container, .flv)
    XCTAssertNil(request.anchorProfileURL)
  }

  func testSelectPrefersHLSOverFLVForGenericPlatform() {
    let variants = [
      LiveStreamVariant(quality: .origin, container: .flv, url: "https://cdn.example.test/a.flv"),
      LiveStreamVariant(quality: .origin, container: .hls, url: "https://cdn.example.test/a.m3u8"),
    ]
    let selected = LiveRecordingRequest.select(variants: variants, requested: .origin, platform: .generic)
    XCTAssertEqual(selected?.container, .hls)
  }

  func testGenericLiveRecordingRejectsHTTPPageURL() throws {
    let payload: [String: Any] = [
      "kind": "liveRecording",
      "version": 1,
      "requestId": "req-generic-live-2",
      "createdAt": "2026-12-10T15:00:00Z",
      "platform": "generic",
      "pageURL": "http://qxd.qianyanwy.com.cn/live2/",
      "quality": "origin",
      "variants": [
        ["quality": "origin", "container": "hls", "url": "https://cdn.example.test/live/a.m3u8"],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    XCTAssertThrowsError(try LiveRecordingRequest.decode(data))
  }
}
