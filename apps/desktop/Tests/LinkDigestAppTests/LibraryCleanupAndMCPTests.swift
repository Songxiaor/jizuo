import Foundation
import XCTest
import LinkDigestCore
import LinkDigestAdapters
import LinkDigestMCPKit
import LinkDigestPersistence
import LinkDigestTransport
@testable import LinkDigestApp

@MainActor
final class LibraryCleanupAndMCPTests: XCTestCase {
  func testMCPCleanupAuditMergeAndTrashRoundTrip() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-cleanup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let repository = try GRDBHistoryRepository.open(at: .init(applicationSupportRoot: root))
    let history = HistoryApplicationService(repository: repository)

    func capture(
      key: String,
      url: String,
      title: String,
      text: String,
      at ms: Int64
    ) throws -> TaskID {
      try repository.acceptCapture(.init(document: CapturedDocument(
        createdAt: "2026-12-10T00:00:00Z",
        idempotencyKey: key,
        origin: .manualLink,
        url: url,
        title: title,
        platform: "web",
        method: "fixture",
        text: text,
        completeness: "complete",
        capturedAt: "2026-12-10T00:00:00Z",
        sourceLabel: "fixture"
      ), receivedAtMilliseconds: ms)).taskID
    }

    // 1. 同一小红书作品，不同入口路径和 xsec_token
    let xhsKeep = try capture(
      key: "xhs-1",
      url: "https://www.xiaohongshu.com/explore/67a1b2c3d4e5f60718293a4b?xsec_token=TOKEN_A",
      title: "本地知识库去重设计方案",
      text: "这是第一份采集到的正文，字数比较长，方便验证主条保留逻辑与资产合并效果。",
      at: 1_000
    )
    let xhsDup = try capture(
      key: "xhs-2",
      url: "https://www.xiaohongshu.com/search_result/67a1b2c3d4e5f60718293a4b?xsec_token=TOKEN_B",
      title: "本地知识库去重设计方案",
      text: "短一点的重复正文。",
      at: 2_000
    )
    // 给主条加已有标签，给副条加独有标签、合集、收藏和个人笔记，检验合并无损
    _ = try history.addTags(["知识库"], to: xhsKeep)
    _ = try history.addTags(["知识库", "实操方法"], to: xhsDup)
    try history.setFavorite(true, for: xhsDup)
    let collection = try repository.createCollection(name: "架构方法论")
    _ = try repository.addTasks([xhsDup], toCollection: collection.id)
    try repository.saveNote(taskID: xhsKeep, body: "主条原有笔记", updatedAtMilliseconds: 1_500)
    try repository.saveNote(taskID: xhsDup, body: "副条补充的关键批注", updatedAtMilliseconds: 2_500)

    // 2. 同来源同标题重复
    let xPost1 = try capture(
      key: "x-1",
      url: "https://x.com/alice/status/200001",
      title: "2027年自媒体内容工作台搭建指南",
      text: "第一条推文正文内容足够长用于测试同来源同标题去重逻辑。",
      at: 3_000
    )
    let xPost2 = try capture(
      key: "x-2",
      url: "https://x.com/bob/status/200002",
      title: "2027年自媒体内容工作台搭建指南",
      text: "第二条转发的推文正文，和第一条不同但同来源同标题。",
      at: 4_000
    )

    // 3. 登录页废页
    let loginJunk = try capture(
      key: "junk-1",
      url: "https://qxd.qianyanwy.com.cn/live2/room?uuid=123",
      title: "直播Live",
      text: "登录手机号 请输入手机号 验证码 请输入验证码 获取验证码确认 取消 OK",
      at: 5_000
    )

    let suite = "mcp-cleanup-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let socket = "/tmp/mcpcl-\(UUID().uuidString.prefix(10)).sock"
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
    let manual = ManualLinkViewModel(captureService: .init(fetcher: CleanupFixtureFetcher()))
    manual.configure(
      history: history,
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 6_000 },
      captureSink: { _ in }
    )
    controller.configure(history: history, historyModel: historyModel, manual: manual, writable: true)
    controller.enabled = true

    func call(_ name: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
      let request = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
      let data = await controller.handle(request)
      return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // 默认 allowsChanges=false：只读扫描允许，写入合并与移入回收站必须拒绝
    controller.allowsChanges = false
    let audit = try await call("jizuo_audit_duplicates", ["include_semantic": false])
    XCTAssertNil(audit["error"])
    XCTAssertEqual(audit["scanned_count"] as? Int, 5)
    XCTAssertEqual(audit["duplicate_group_count"] as? Int, 2)
    XCTAssertEqual(audit["junk_count"] as? Int, 1)

    let deniedMerge = try await call("jizuo_merge_duplicates", [
      "keep_task_id": xhsKeep.rawValue,
      "remove_task_ids": [xhsDup.rawValue],
    ])
    XCTAssertEqual(deniedMerge["error"] as? String, "permission_required")

    let deniedTrash = try await call("jizuo_move_to_trash", ["task_ids": [loginJunk.rawValue]])
    XCTAssertEqual(deniedTrash["error"] as? String, "permission_required")

    // 打开 allowsChanges：合并重复并验证资产无损迁移 + 可从回收站恢复
    controller.allowsChanges = true
    let merged = try await call("jizuo_merge_duplicates", [
      "keep_task_id": xhsKeep.rawValue,
      "remove_task_ids": [xhsDup.rawValue],
    ])
    XCTAssertNil(merged["error"])
    XCTAssertEqual(merged["keep_task_id"] as? String, xhsKeep.rawValue)
    XCTAssertEqual(merged["trashed_task_ids"] as? [String], [xhsDup.rawValue])
    XCTAssertEqual(merged["merged_tags"] as? Int, 1)
    XCTAssertEqual(merged["merged_collections"] as? Int, 1)
    XCTAssertEqual(merged["merged_notes"] as? Int, 1)
    XCTAssertEqual(merged["recoverable_in_trash"] as? Bool, true)

    let keptDetail = try history.detail(taskID: xhsKeep)
    XCTAssertTrue(keptDetail.isFavorite)
    XCTAssertTrue(keptDetail.tags.contains { $0.name == "知识库" })
    XCTAssertTrue(keptDetail.tags.contains { $0.name == "实操方法" })
    let keptCollections = try repository.collections(containing: xhsKeep)
    XCTAssertTrue(keptCollections.contains { $0.id == collection.id })
    let keptNote = try XCTUnwrap(try repository.loadNote(taskID: xhsKeep))
    XCTAssertTrue(keptNote.contains("主条原有笔记"))
    XCTAssertTrue(keptNote.contains("副条补充的关键批注"))

    // 清理剩余重复和登录页废页
    let trashed = try await call("jizuo_move_to_trash", [
      "task_ids": [xPost2.rawValue, loginJunk.rawValue],
      "reason": "清理重复与登录页废页",
    ])
    XCTAssertNil(trashed["error"])
    XCTAssertEqual(trashed["count"] as? Int, 2)
    XCTAssertEqual(trashed["recoverable_in_trash"] as? Bool, true)

    // 再次扫描应全清零
    let afterAudit = try await call("jizuo_audit_duplicates", ["include_semantic": false])
    XCTAssertEqual(afterAudit["duplicate_group_count"] as? Int, 0)
    XCTAssertEqual(afterAudit["junk_count"] as? Int, 0)

    // 验证副条确实在回收站且可恢复（绝非硬删）
    let restored = try history.restoreFromTrash(taskIDs: [xhsDup])
    XCTAssertEqual(restored, [xhsDup])
    XCTAssertEqual(try history.detail(taskID: xhsDup).task.id, xhsDup)
    _ = xPost1
  }

  func testDuplicateAIReviewCodecRedactsSensitiveContentAndParsesSafely() {
    let keep = LibraryAuditRecord(
      taskID: TaskID(),
      canonicalURL: "https://example.com/1",
      host: "example.com",
      title: "普通文章标题A",
      bodySHA256: "h1",
      characterCount: 500,
      completeness: "complete",
      bodyHead: "正常文章正文片段",
      createdAtMilliseconds: 100,
      isFavorite: false,
      hasSummary: true,
      hasTranscript: false,
      hasNote: false,
      mediaSHA256: nil,
      hasMedia: false,
      tagCount: 1
    )
    let dup = LibraryAuditRecord(
      taskID: TaskID(),
      canonicalURL: "https://example.com/1?utm_source=x",
      host: "example.com",
      title: "普通文章标题A",
      bodySHA256: "h2",
      characterCount: 300,
      completeness: "complete",
      bodyHead: "正常文章正文片段二",
      createdAtMilliseconds: 200,
      isFavorite: false,
      hasSummary: false,
      hasTranscript: false,
      hasNote: false,
      mediaSHA256: nil,
      hasMedia: false,
      tagCount: 0
    )
    let secretA = LibraryAuditRecord(
      taskID: TaskID(),
      canonicalURL: "https://example.com/secret-1",
      host: "example.com",
      title: "服务器私钥备忘",
      bodySHA256: "s1",
      characterCount: 200,
      completeness: "complete",
      bodyHead: "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw",
      createdAtMilliseconds: 300,
      isFavorite: false,
      hasSummary: false,
      hasTranscript: false,
      hasNote: false,
      mediaSHA256: nil,
      hasMedia: false,
      tagCount: 0
    )
    let secretB = LibraryAuditRecord(
      taskID: TaskID(),
      canonicalURL: "https://example.com/secret-2",
      host: "example.com",
      title: "服务器私钥备忘",
      bodySHA256: "s2",
      characterCount: 200,
      completeness: "complete",
      bodyHead: "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw",
      createdAtMilliseconds: 400,
      isFavorite: false,
      hasSummary: false,
      hasTranscript: false,
      hasNote: false,
      mediaSHA256: nil,
      hasMedia: false,
      tagCount: 0
    )

    let safeGroup = DuplicateGroup(
      id: "url:safe",
      reason: .normalizedURL,
      recommendedKeepID: keep.taskID,
      recommendedTrashIDs: [dup.taskID],
      items: [keep, dup]
    )
    let sensitiveGroup = DuplicateGroup(
      id: "title:secret",
      reason: .sameTitleAndSource,
      recommendedKeepID: secretA.taskID,
      recommendedTrashIDs: [secretB.taskID],
      items: [secretA, secretB]
    )

    // 敏感组必须被完全剔除，不能发给模型
    let payload = DuplicateAIReviewCodec.userContent(groups: [safeGroup, sensitiveGroup])
    XCTAssertNotNil(payload)
    XCTAssertTrue(payload?.contains("url:safe") == true)
    XCTAssertFalse(payload?.contains("BEGIN PRIVATE KEY") == true)
    XCTAssertFalse(payload?.contains("title:secret") == true)

    // 解析围栏 JSON，忽略未知 group_id，不信任组外注入的 keep_id
    let rawReply = """
      ```json
      {
        "reviews": [
          {"group_id": "url:safe", "is_duplicate": true, "keep_id": "\(keep.taskID.rawValue)", "reason": "有总结且更完整"},
          {"group_id": "unknown:group", "is_duplicate": true, "keep_id": "\(keep.taskID.rawValue)", "reason": "应被忽略"}
        ]
      }
      ```
      """
    let parsed = DuplicateAIReviewCodec.parse(rawReply, validGroups: [safeGroup])
    XCTAssertEqual(parsed.count, 1)
    XCTAssertEqual(parsed["url:safe"]?.isDuplicate, true)
    XCTAssertEqual(parsed["url:safe"]?.recommendedKeepID, keep.taskID)
    XCTAssertEqual(parsed["url:safe"]?.reason, "有总结且更完整")

    let forgedReply = """
      {"reviews":[{"group_id":"url:safe","is_duplicate":false,"keep_id":"\(TaskID().rawValue)","reason":"不是重复"}]}
      """
    let parsedForged = DuplicateAIReviewCodec.parse(forgedReply, validGroups: [safeGroup])
    XCTAssertEqual(parsedForged["url:safe"]?.isDuplicate, false)
    XCTAssertNil(parsedForged["url:safe"]?.recommendedKeepID)
  }
}

private struct CleanupFixtureFetcher: WebPageFetcher {
  func fetch(url: URL) async throws -> WebPageFetchResult {
    .init(url: url, html: "<article>fixture</article>", contentType: "text/html")
  }
}
