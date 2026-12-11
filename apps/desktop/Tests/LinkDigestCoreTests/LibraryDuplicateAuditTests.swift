import Foundation
import XCTest
@testable import LinkDigestCore

final class LibraryDuplicateAuditTests: XCTestCase {
  private func makeRecord(
    id: TaskID = TaskID(),
    url: String = "https://example.com/post/1",
    host: String = "example.com",
    title: String = "一篇正常的有完整标题的文章",
    bodySHA: String = UUID().uuidString,
    chars: Int = 300,
    completeness: String = "complete",
    bodyHead: String = "这是正常文章的正文开头内容，包含足够的信息量。",
    createdAt: Int64 = 1_000,
    isFavorite: Bool = false,
    hasSummary: Bool = false,
    hasTranscript: Bool = false,
    hasNote: Bool = false,
    mediaSHA: String? = nil,
    hasMedia: Bool = false,
    tagCount: Int = 0
  ) -> LibraryAuditRecord {
    LibraryAuditRecord(
      taskID: id,
      canonicalURL: url,
      host: host,
      title: title,
      bodySHA256: bodySHA,
      characterCount: chars,
      completeness: completeness,
      bodyHead: bodyHead,
      createdAtMilliseconds: createdAt,
      isFavorite: isFavorite,
      hasSummary: hasSummary,
      hasTranscript: hasTranscript,
      hasNote: hasNote,
      mediaSHA256: mediaSHA,
      hasMedia: hasMedia,
      tagCount: tagCount
    )
  }

  func testNormalizedURLKeyUnifiesPlatformVariantsAndStripsTrackingParams() {
    // 小红书不同路径 + 不同 xsec_token 归一化为同一作品
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.xiaohongshu.com/explore/67a1b2c3d4e5f60718293a4b?xsec_token=AAA&xsec_source=pc_feed"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.xiaohongshu.com/search_result/67a1b2c3d4e5f60718293a4b?xsec_token=BBB&source=web")
    )
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://m.xiaohongshu.com/discovery/item/67a1b2c3d4e5f60718293a4b"),
      "platform:xiaohongshu:67a1b2c3d4e5f60718293a4b"
    )

    // X / Twitter 不同域名与路径归一
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://twitter.com/alice/status/1899999999999999999?s=20&t=abc"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://x.com/i/status/1899999999999999999")
    )

    // B 站 PC / M 站 + 追踪参数
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.bilibili.com/video/BV1xx411c7mD/?spm_id_from=333.1007&vd_source=xyz"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://m.bilibili.com/video/BV1xx411c7mD")
    )

    // YouTube watch / youtu.be / shorts
    let ytKey = LibraryDuplicateAudit.normalizedURLKey(for: "https://youtu.be/dQw4w9WgXcQ?si=123")
    XCTAssertEqual(ytKey, "platform:youtube:dQw4w9WgXcQ")
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s"),
      ytKey
    )
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://youtube.com/shorts/dQw4w9WgXcQ"),
      ytKey
    )

    // 抖音 video 归一
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.douyin.com/video/7399999999999999999?modal_id=123"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://m.iesdouyin.com/video/7399999999999999999")
    )

    // 泛网页去掉追踪参数并按 query 排序，保留业务参数
    XCTAssertEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://www.example.org/article?b=2&a=1&utm_source=wechat&fbclid=xyz"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://example.org/article/?a=1&b=2&ref=share")
    )
    XCTAssertNotEqual(
      LibraryDuplicateAudit.normalizedURLKey(for: "https://example.org/article?page=1"),
      LibraryDuplicateAudit.normalizedURLKey(for: "https://example.org/article?page=2")
    )

    // 非 HTTP(S) 本地笔记协议返回 nil
    XCTAssertNil(LibraryDuplicateAudit.normalizedURLKey(for: "\(CanonicalURL.noteScheme):abc"))
    XCTAssertNil(LibraryDuplicateAudit.normalizedURLKey(for: "\(CanonicalURL.draftScheme):xyz"))
  }

  func testDetectJunkReasonFlagsLoginErrorAndEmptyShellWhileProtectingValuedItems() {
    let loginWall = makeRecord(
      url: "https://qxd.qianyanwy.com.cn/live2/room",
      host: "qxd.qianyanwy.com.cn",
      title: "直播Live",
      chars: 68,
      bodyHead: "登录手机号 请输入手机号 验证码 请输入验证码 获取验证码确认 取消 OK"
    )
    XCTAssertEqual(LibraryDuplicateAudit.detectJunkReason(for: loginWall), .loginWall)

    let errorPage = makeRecord(
      chars: 90,
      bodyHead: "404 Not Found - The requested page could not be found."
    )
    XCTAssertEqual(LibraryDuplicateAudit.detectJunkReason(for: errorPage), .errorPage)

    let emptyShell = makeRecord(chars: 12, bodyHead: "加载中...")
    XCTAssertEqual(LibraryDuplicateAudit.detectJunkReason(for: emptyShell), .emptyShell)

    // 只要用户收藏、写了笔记、有总结/转写/视频，或是自有笔记，绝不能误判为废页
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(chars: 68, bodyHead: loginWall.bodyHead, isFavorite: true)))
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(chars: 68, bodyHead: loginWall.bodyHead, hasNote: true)))
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(chars: 68, bodyHead: loginWall.bodyHead, hasSummary: true)))
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(chars: 68, bodyHead: loginWall.bodyHead, hasTranscript: true)))
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(chars: 68, bodyHead: loginWall.bodyHead, hasMedia: true)))
    XCTAssertNil(LibraryDuplicateAudit.detectJunkReason(for: makeRecord(url: "\(CanonicalURL.noteScheme):123", chars: 8, bodyHead: "灵感碎片")))
  }

  func testAnalyzeRespectsBucketPriorityGenericTitleExclusionAndRetentionRanking() {
    // 1. 归一化 URL 组：次条有笔记 + 收藏，必须优先保留次条
    let urlOld = makeRecord(
      url: "https://www.xiaohongshu.com/explore/67a1b2c3d4e5f60718293a4b?xsec_token=A",
      host: "xiaohongshu.com",
      title: "小红书爆款复盘指南",
      createdAt: 100
    )
    let urlWithNote = makeRecord(
      url: "https://www.xiaohongshu.com/search_result/67a1b2c3d4e5f60718293a4b?xsec_token=B",
      host: "xiaohongshu.com",
      title: "小红书爆款复盘指南",
      createdAt: 200,
      hasNote: true
    )

    // 2. 同媒体文件 SHA 组
    let mediaA = makeRecord(
      url: "https://douyin.com/video/1111111111",
      host: "douyin.com",
      title: "第一条标题不相同A",
      createdAt: 100,
      hasSummary: true,
      mediaSHA: "deadbeef1234",
      hasMedia: true
    )
    let mediaB = makeRecord(
      url: "https://bilibili.com/video/BV1xx411c7mD",
      host: "bilibili.com",
      title: "第二条标题不相同B",
      createdAt: 200,
      mediaSHA: "deadbeef1234",
      hasMedia: true
    )

    // 3. 正文 SHA 相同组
    let bodyA = makeRecord(url: "https://site-a.test/1", host: "site-a.test", title: "完全不同的标题甲乙丙", bodySHA: "same-body-hash", chars: 200, createdAt: 100)
    let bodyB = makeRecord(url: "https://site-b.test/2", host: "site-b.test", title: "完全不同的标题丁戊己", bodySHA: "same-body-hash", chars: 200, createdAt: 200)

    // 4. 同来源同标题组（正常长标题归组，但「直播Live」占位标题不能归组）
    let titleA = makeRecord(url: "https://x.com/alice/status/100001", host: "x.com", title: "深度拆解 2027 年个人知识库工作流", createdAt: 100, isFavorite: true)
    let titleB = makeRecord(url: "https://x.com/bob/status/100002", host: "twitter.com", title: "深度拆解 2027 年个人知识库工作流", createdAt: 200)
    let genericLiveA = makeRecord(url: "https://qxd.qianyanwy.com.cn/room/1", host: "qxd.qianyanwy.com.cn", title: "直播Live", chars: 500)
    let genericLiveB = makeRecord(url: "https://qxd.qianyanwy.com.cn/room/2", host: "qxd.qianyanwy.com.cn", title: "直播Live", chars: 600)

    // 5. 语义高相似组
    let semA = makeRecord(url: "https://blog-a.test/1", host: "blog-a.test", title: "如何搭建本地 Agent 记忆系统", chars: 400, createdAt: 100, hasTranscript: true)
    let semB = makeRecord(url: "https://blog-b.test/2", host: "blog-b.test", title: "本地 AI 助手记忆架构实践", chars: 350, createdAt: 200)

    // 6. 独立废页
    let junk = makeRecord(
      url: "https://qxd.qianyanwy.com.cn/login",
      host: "qxd.qianyanwy.com.cn",
      title: "直播Live",
      chars: 60,
      bodyHead: "登录手机号 请输入手机号 获取验证码"
    )

    let report = LibraryDuplicateAudit.analyze(
      records: [urlOld, urlWithNote, mediaA, mediaB, bodyA, bodyB, titleA, titleB, genericLiveA, genericLiveB, semA, semB, junk],
      semanticPairs: [(semA.taskID, semB.taskID, 0.9532)]
    )

    XCTAssertEqual(report.scannedCount, 13)
    XCTAssertEqual(report.duplicateGroups.count, 5)
    XCTAssertEqual(report.duplicateGroups.map(\.reason), [.normalizedURL, .sameMediaFile, .sameContentHash, .sameTitleAndSource, .semanticSimilar])

    XCTAssertEqual(report.duplicateGroups[0].recommendedKeepID, urlWithNote.taskID)
    XCTAssertEqual(report.duplicateGroups[0].recommendedTrashIDs, [urlOld.taskID])
    XCTAssertEqual(report.duplicateGroups[1].recommendedKeepID, mediaA.taskID)
    XCTAssertEqual(report.duplicateGroups[2].recommendedKeepID, bodyA.taskID)
    XCTAssertEqual(report.duplicateGroups[3].recommendedKeepID, titleA.taskID)
    XCTAssertEqual(report.duplicateGroups[4].recommendedKeepID, semA.taskID)
    XCTAssertEqual(report.duplicateGroups[4].similarity, 0.953)

    XCTAssertEqual(report.junkItems.count, 1)
    XCTAssertEqual(report.junkItems.first?.record.taskID, junk.taskID)
    XCTAssertEqual(report.junkItems.first?.reason, .loginWall)
    XCTAssertEqual(report.duplicateExtraCount, 5)
    XCTAssertEqual(report.totalRemovableCount, 6)
  }

  func testSemanticIndexSimilarPairsReturnsSortedMatchesAboveThreshold() {
    let index = SemanticIndex(
      modelID: "test-bge",
      dimension: 3,
      entries: [
        "a": .init(updatedAtMilliseconds: 1, vector: [1, 0, 0]),
        "b": .init(updatedAtMilliseconds: 2, vector: [0.98, 0.198997, 0]),
        "c": .init(updatedAtMilliseconds: 3, vector: [0.95, 0.31225, 0]),
        "d": .init(updatedAtMilliseconds: 4, vector: [0, 1, 0]),
      ]
    )

    let pairs = index.similarPairs(threshold: 0.94, limit: 2)
    XCTAssertEqual(pairs.count, 2)
    // b 与 c 的点积约 0.993 > a 与 b 的 0.98 > a 与 c 的 0.95
    XCTAssertEqual(pairs[0].0, "b")
    XCTAssertEqual(pairs[0].1, "c")
    XCTAssertGreaterThan(pairs[0].2, pairs[1].2)
    XCTAssertEqual(pairs[1].0, "a")
    XCTAssertEqual(pairs[1].1, "b")
  }
}
