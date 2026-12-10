import Foundation
import XCTest
import LinkDigestCore
import LinkDigestAdapters
import LinkDigestMCPKit
import LinkDigestPersistence
@testable import LinkDigestApp

@MainActor
final class MCPWorkbenchAndWebCaptureTests: XCTestCase {
  private struct DummyFetcher: WebPageFetcher {
    func fetch(url: URL) async throws -> WebPageFetchResult {
      .init(url: url, html: "<article>fixture</article>", contentType: "text/html")
    }
  }

  func testMCPBatchReadCreateNoteSavedAfterAndWorkbenchRoundTrip() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("mcp-workbench-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let repository = try GRDBHistoryRepository.open(at: .init(applicationSupportRoot: root))
    let history = HistoryApplicationService(repository: repository)

    let oldMs: Int64 = 1_760_000_000_000 // 2025-10-09
    let newMs: Int64 = 1_796_900_000_000 // 2026-12-10

    func capture(_ slug: String, _ url: String, _ title: String, _ text: String, at ms: Int64) throws -> TaskID {
      try repository.acceptCapture(.init(document: CapturedDocument(
        createdAt: "2026-12-10T00:00:00Z", idempotencyKey: "mcp-wb-\(slug)", origin: .manualLink,
        url: url, title: title, platform: "web", method: "fixture",
        text: text, completeness: "complete", capturedAt: "2026-12-10T00:00:00Z", sourceLabel: "fixture"
      ), receivedAtMilliseconds: ms)).taskID
    }

    let oldItem = try capture("old", "https://example.test/old", "旧文章", "这是去年的内容", at: oldMs)
    let freshItem = try capture("fresh", "https://example.test/fresh", "流量策略拆解", "今天复盘的核心流量打法", at: newMs)
    try history.annotationStore?.saveNote(taskID: freshItem, body: "我自己的批注", updatedAtMilliseconds: newMs)

    let topicID = UUID()
    try history.insertTopicCandidates([
      TopicCandidate(
        id: topicID,
        dayStartMilliseconds: newMs,
        title: "2027 流量定位反常识写法",
        summary: "拆解小账号如何用垂直人设破圈",
        materialTaskIDs: [freshItem],
        isOutOfBounds: false,
        verdict: .pending,
        createdAtMilliseconds: newMs
      ),
    ])

    let suite = "mcp-wb-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let socket = "/tmp/mcpwb-\(UUID().uuidString.prefix(10)).sock"
    let controller = MCPController(defaults: defaults, socketPath: socket)
    defer {
      controller.enabled = false
      defaults.removePersistentDomain(forName: suite)
      try? repository.database.close()
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(atPath: socket + ".lock")
    }

    let historyModel = HistoryViewModel()
    historyModel.configure(history: history, isReadOnly: false, unavailableCode: nil)
    let manual = ManualLinkViewModel(captureService: .init(fetcher: DummyFetcher()))
    manual.configure(
      history: history,
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { newMs },
      captureSink: { _ in }
    )
    controller.configure(history: history, historyModel: historyModel, manual: manual, writable: true)
    controller.allowsChanges = true
    controller.allowsProcessing = true
    controller.enabled = true

    func call(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
      let request = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
      let data = await controller.handle(request)
      return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // 1. jizuo_search saved_after 过滤
    let recentOnly = try await call("jizuo_search", ["saved_after": "2026-12-01"])
    let recentIDs = (recentOnly["items"] as? [[String: Any]])?.compactMap { $0["task_id"] as? String } ?? []
    XCTAssertTrue(recentIDs.contains(freshItem.rawValue))
    XCTAssertFalse(recentIDs.contains(oldItem.rawValue))

    // 2. jizuo_batch_read
    let batch = try await call("jizuo_batch_read", [
      "task_ids": [freshItem.rawValue, TaskID().rawValue],
      "layers": ["note", "body_excerpt"],
      "max_chars": 500,
    ])
    let batchItems = try XCTUnwrap(batch["items"] as? [[String: Any]])
    XCTAssertEqual(batchItems.count, 2)
    XCTAssertEqual(batchItems[0]["status"] as? String, "ok")
    XCTAssertEqual(batchItems[0]["note"] as? String, "我自己的批注")
    XCTAssertEqual(batchItems[0]["body_excerpt"] as? String, "今天复盘的核心流量打法")
    XCTAssertEqual(batchItems[1]["status"] as? String, "not_found")

    // 3. jizuo_create_note
    let createdNote = try await call("jizuo_create_note", [
      "title": "AI 整理的直播复盘",
      "body": "# 核心结论\n\n先定定位，再铺内容矩阵。",
      "tags": ["复盘", "流量"],
    ])
    XCTAssertNil(createdNote["error"])
    XCTAssertEqual(createdNote["ownership"] as? String, "自有")
    let noteTaskID = try XCTUnwrap(createdNote["task_id"] as? String)
    XCTAssertFalse(noteTaskID.isEmpty)

    // 4. jizuo_pieces_manage & jizuo_pieces
    let createdPiece = try await call("jizuo_pieces_manage", [
      "action": "create",
      "spark": "为什么大多数账号做不起来流量闭环",
      "task_ids": [freshItem.rawValue],
    ])
    XCTAssertNil(createdPiece["error"])
    let pieceID = try XCTUnwrap(createdPiece["piece_id"] as? String)
    XCTAssertEqual(createdPiece["material_count"] as? Int, 1)

    let wroteDraft = try await call("jizuo_pieces_manage", [
      "action": "write_draft",
      "piece_id": pieceID,
      "title": "账号流量闭环拆解",
      "body": "第一段先抛反常识数据，说明 80% 账号死在没有承接页，再展开拆解三步打法与案例。",
    ])
    XCTAssertNil(wroteDraft["error"])

    let appended = try await call("jizuo_pieces_manage", [
      "action": "write_draft",
      "piece_id": pieceID,
      "body": "结尾补上实操清单。",
      "mode": "append",
    ])
    XCTAssertNil(appended["error"])

    let pieceDetail = try await call("jizuo_pieces", ["piece_id": pieceID])
    XCTAssertEqual(pieceDetail["piece_id"] as? String, pieceID)
    XCTAssertEqual((pieceDetail["materials"] as? [[String: Any]])?.count, 1)
    XCTAssertTrue((pieceDetail["draft_body"] as? String)?.contains("结尾补上实操清单") == true)

    let staged = try await call("jizuo_pieces_manage", [
      "action": "set_stage",
      "piece_id": pieceID,
      "stage": "polish",
    ])
    XCTAssertEqual(staged["stage"] as? String, "polish")

    // 5. jizuo_methods_manage & jizuo_methods（含质检拦截）
    let rejectedMethod = try await call("jizuo_methods_manage", [
      "action": "add",
      "body": "要写得非常有深度有共鸣",
    ])
    XCTAssertEqual(rejectedMethod["error"] as? String, "method_rejected")

    let addedMethod = try await call("jizuo_methods_manage", [
      "action": "add",
      "body": "开头第一句先抛一个反常识的真实数字，再用 30 秒讲清背后的因果。",
    ])
    XCTAssertNil(addedMethod["error"])
    let methodID = try XCTUnwrap(addedMethod["method_id"] as? String)

    let methodsBefore = try await call("jizuo_methods", ["enabled_only": true])
    XCTAssertEqual((methodsBefore["items"] as? [[String: Any]])?.count, 1)

    _ = try await call("jizuo_methods_manage", [
      "action": "set_enabled",
      "method_id": methodID,
      "enabled": false,
    ])
    let methodsAfter = try await call("jizuo_methods", ["enabled_only": true])
    XCTAssertEqual((methodsAfter["items"] as? [[String: Any]])?.count, 0)

    // 6. jizuo_topics
    let topics = try await call("jizuo_topics", ["verdict": "pending"])
    let topicItems = try XCTUnwrap(topics["items"] as? [[String: Any]])
    XCTAssertEqual(topicItems.count, 1)
    XCTAssertEqual(topicItems[0]["title"] as? String, "2027 流量定位反常识写法")
  }

  func testGenericWebCaptureControllerPureURLProbeAndLiveRequest() throws {
    XCTAssertEqual(
      GenericWebCaptureController.normalizedNavigationURL("qxd.qianyanwy.com.cn/live2/")?.absoluteString,
      "https://qxd.qianyanwy.com.cn/live2/"
    )
    XCTAssertNil(GenericWebCaptureController.normalizedNavigationURL("javascript:alert(1)"))

    let probeJSON = """
    {
      "pageURL": "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc",
      "title": "Day1 流量策略",
      "urls": [
        "https://cdn.example.test/live/old.m3u8?sign=1",
        "https://cdn.example.test/live/active.m3u8?sign=2",
        "https://cdn.example.test/vod/replay.mp4?sign=3"
      ],
      "hasWebRTC": true
    }
    """
    let parsed = GenericWebCaptureController.parseProbeJSON(probeJSON, fallbackURL: "https://fallback.test")
    XCTAssertEqual(parsed.title, "Day1 流量策略")
    XCTAssertEqual(parsed.streams.count, 3)
    XCTAssertEqual(parsed.streams.first?.kind, .directFile)
    XCTAssertFalse(parsed.hasWebRTC)

    let request = try XCTUnwrap(GenericWebCaptureController.makeLiveRecordingRequest(
      pageURL: parsed.pageURL,
      title: parsed.title,
      streams: parsed.streams,
      selectedID: "https://cdn.example.test/live/active.m3u8?sign=2"
    ))
    XCTAssertEqual(request.platform, .generic)
    XCTAssertEqual(request.referer, "https://qxd.qianyanwy.com.cn/")
    XCTAssertEqual(request.selectedVariant()?.url, "https://cdn.example.test/live/active.m3u8?sign=2")
    XCTAssertEqual(request.variants.count, 2) // 只收 HLS/FLV，不含 MP4
  }
}
