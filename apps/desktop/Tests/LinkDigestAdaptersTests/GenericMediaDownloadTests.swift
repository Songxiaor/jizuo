import Foundation
import XCTest
@testable import LinkDigestAdapters
@testable import LinkDigestCore

final class GenericMediaDownloadTests: XCTestCase {
  private final class CapturingResourceFetcher: SafeResourceFetching, @unchecked Sendable {
    var capturedHeaders: [String: String] = [:]
    let responseBody: Data
    let contentType: String

    init(responseBody: Data, contentType: String = "video/mp4") {
      self.responseBody = responseBody
      self.contentType = contentType
    }

    func fetchResource(_ request: SafeResourceRequest) async throws -> SafeResourceResponse {
      capturedHeaders = request.headers
      return SafeResourceResponse(
        url: request.url,
        statusCode: 200,
        contentType: contentType,
        body: responseBody
      )
    }
  }

  private static var minimalMP4Bytes: Data {
    // 最小合法 ISO BMFF ftyp box（size=20, type="ftyp", major="isom"）
    Data([
      0x00, 0x00, 0x00, 0x14,
      0x66, 0x74, 0x79, 0x70,
      0x69, 0x73, 0x6F, 0x6D,
      0x00, 0x00, 0x02, 0x00,
      0x69, 0x73, 0x6F, 0x6D,
    ])
  }

  func testOriginRefererStripsPathQueryAndFragment() {
    let origin = VideoMediaDownloader.originReferer(
      from: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/playback/playback?uuid=123&token=secret"
    )
    XCTAssertEqual(origin?.referer, "https://qxd.qianyanwy.com.cn/")
    XCTAssertEqual(origin?.origin, "https://qxd.qianyanwy.com.cn")
    XCTAssertNil(VideoMediaDownloader.originReferer(from: "https://user:pass@example.com/a"))
  }

  func testGenericDownloadSendsOriginRefererWithoutCookies() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-generic-ref-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let fetcher = CapturingResourceFetcher(responseBody: Self.minimalMP4Bytes)
    let store = LocalMediaStore(applicationSupportRoot: tempRoot)
    let downloader = VideoMediaDownloader(resources: fetcher, store: store)

    let media = CaptureMedia(
      platform: "generic",
      videoURL: "https://cdn.example.test/replay/course.mp4?sign=abc"
    )
    let result = try await downloader.downloadAndStoreResult(
      media: media,
      taskID: TaskID(),
      snapshotID: nil,
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/playback/playback?uuid=123"
    )

    XCTAssertEqual(fetcher.capturedHeaders["Referer"], "https://qxd.qianyanwy.com.cn/")
    XCTAssertEqual(fetcher.capturedHeaders["Origin"], "https://qxd.qianyanwy.com.cn")
    XCTAssertNil(fetcher.capturedHeaders["Cookie"])
    XCTAssertTrue(result.asset.relativePath.hasSuffix(".mp4"))
  }

  func testStoreDetailedFromFileStreamsAndDeduplicatesIdempotently() throws {
    let tempRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-store-file-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let sourceFile = tempRoot.appendingPathComponent("sample.mp4")
    try Self.minimalMP4Bytes.write(to: sourceFile)

    let ext = try LocalMediaStore.validatedContainer(fileAt: sourceFile, contentType: "video/mp4")
    XCTAssertEqual(ext, "mp4")

    let store = LocalMediaStore(applicationSupportRoot: tempRoot)
    let first = try store.storeDetailed(fileAt: sourceFile, preferredExtension: "mp4")
    let second = try store.storeDetailed(fileAt: sourceFile, preferredExtension: "mp4")
    XCTAssertTrue(first.didCreateFile)
    XCTAssertFalse(second.didCreateFile)
    XCTAssertEqual(first.sha256, second.sha256)
    XCTAssertEqual(first.relativePath, second.relativePath)
  }

  func testHLSDownloaderRejectsLoopbackSSRFURL() async throws {
    guard let ffmpeg = HLSStreamDownloader.defaultFFmpegExecutable() else {
      throw XCTSkip("ffmpeg not installed on this machine")
    }
    let output = FileManager.default.temporaryDirectory
      .appendingPathComponent("ssrf-test-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: output) }

    do {
      _ = try await HLSStreamDownloader.downloadToMP4(
        from: try XCTUnwrap(URL(string: "https://127.0.0.1/live.m3u8")),
        to: output,
        userAgent: "TestUA",
        referer: "https://example.com/",
        byteLimit: 10 * 1024 * 1024,
        ffmpegURL: ffmpeg
      )
      XCTFail("Expected loopback HLS URL to be rejected by SSRF guard")
    } catch let error as MediaDownloadError {
      XCTAssertEqual(error, .unsafeURL)
    }
  }

  func testEndToEndFFmpegHLSRemuxIntoLocalMediaStore() async throws {
    guard let ffmpeg = HLSStreamDownloader.defaultFFmpegExecutable() else {
      throw XCTSkip("ffmpeg not installed on this machine")
    }
    let workspace = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-hls-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }

    // 生成一个真实的 1 秒合成 HLS (.m3u8 + .ts) 流，实测 ffmpeg 无损转封装 + 落库全链路。
    let playlistURL = workspace.appendingPathComponent("index.m3u8")
    let generator = Process()
    generator.executableURL = ffmpeg
    generator.arguments = [
      "-hide_banner", "-nostdin", "-y", "-loglevel", "quiet",
      "-f", "lavfi", "-i", "color=c=black:s=160x90:d=1:r=10",
      "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
      "-t", "1",
      "-c:v", "libx264", "-pix_fmt", "yuv420p",
      "-c:a", "aac", "-b:a", "64k",
      "-f", "hls", "-hls_time", "1", "-hls_list_size", "0",
      playlistURL.path,
    ]
    try generator.run()
    generator.waitUntilExit()
    XCTAssertEqual(generator.terminationStatus, 0, "ffmpeg failed to synthesize HLS test fixture")

    let outputMP4 = workspace.appendingPathComponent("remuxed.mp4")
    let bytes = try await HLSStreamDownloader.downloadToMP4(
      from: playlistURL,
      to: outputMP4,
      userAgent: "TestUA",
      referer: nil,
      byteLimit: 50 * 1024 * 1024,
      ffmpegURL: ffmpeg,
      admitURL: { _ in }
    )
    XCTAssertGreaterThan(bytes, 0)
    let ext = try LocalMediaStore.validatedContainer(fileAt: outputMP4, contentType: "video/mp4")
    XCTAssertEqual(ext, "mp4")

    let store = LocalMediaStore(applicationSupportRoot: workspace.appendingPathComponent("app-support"))
    let stored = try store.storeDetailed(fileAt: outputMP4, preferredExtension: ext)
    XCTAssertTrue(stored.didCreateFile)
    XCTAssertTrue(FileManager.default.fileExists(atPath: stored.fileURL.path))
    XCTAssertEqual(stored.sha256.count, 64)
  }
}
