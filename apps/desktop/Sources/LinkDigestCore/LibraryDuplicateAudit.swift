import Foundation

/// 资料库查重与废页体检用的轻量只读行（不加载完整长正文，扫描数千条只需毫秒级）。
public struct LibraryAuditRecord: Sendable, Equatable, Identifiable {
  public var id: TaskID { taskID }
  public let taskID: TaskID
  public let canonicalURL: String
  public let host: String
  public let title: String
  public let bodySHA256: String
  public let characterCount: Int
  public let completeness: String
  public let bodyHead: String
  public let createdAtMilliseconds: Int64
  public let isFavorite: Bool
  public let hasSummary: Bool
  public let hasTranscript: Bool
  public let hasNote: Bool
  public let mediaSHA256: String?
  public let hasMedia: Bool
  public let tagCount: Int

  public init(
    taskID: TaskID,
    canonicalURL: String,
    host: String,
    title: String,
    bodySHA256: String,
    characterCount: Int,
    completeness: String,
    bodyHead: String,
    createdAtMilliseconds: Int64,
    isFavorite: Bool,
    hasSummary: Bool,
    hasTranscript: Bool,
    hasNote: Bool,
    mediaSHA256: String?,
    hasMedia: Bool,
    tagCount: Int
  ) {
    self.taskID = taskID
    self.canonicalURL = canonicalURL
    self.host = host
    self.title = title
    self.bodySHA256 = bodySHA256
    self.characterCount = characterCount
    self.completeness = completeness
    self.bodyHead = bodyHead
    self.createdAtMilliseconds = createdAtMilliseconds
    self.isFavorite = isFavorite
    self.hasSummary = hasSummary
    self.hasTranscript = hasTranscript
    self.hasNote = hasNote
    self.mediaSHA256 = mediaSHA256
    self.hasMedia = hasMedia
    self.tagCount = tagCount
  }

  /// 保留优先级打分：有个人笔记 > 收藏 > 有总结 > 有转写 > 有本地媒体 > 标签多 > 正文长。
  public var retentionScore: Int {
    var score = 0
    if hasNote { score += 100 }
    if isFavorite { score += 80 }
    if hasSummary { score += 60 }
    if hasTranscript { score += 50 }
    if hasMedia { score += 40 }
    score += min(tagCount, 10) * 5
    score += min(max(0, characterCount) / 100, 50)
    return score
  }

  /// 界面与 AI 展示用的保留理由标签。
  public var assetBadges: [String] {
    var badges: [String] = []
    if hasNote { badges.append("有笔记") }
    if isFavorite { badges.append("已收藏") }
    if hasSummary { badges.append("有总结") }
    if hasTranscript { badges.append("有转写") }
    if hasMedia { badges.append("有视频") }
    if tagCount > 0 { badges.append("\(tagCount) 标签") }
    return badges
  }

  public var isUserAuthoredLocal: Bool {
    canonicalURL.hasPrefix("\(CanonicalURL.noteScheme):")
      || canonicalURL.hasPrefix("\(CanonicalURL.draftScheme):")
      || canonicalURL.hasPrefix("\(CanonicalURL.workScheme):")
  }
}

public enum DuplicateReason: String, Codable, Sendable, Equatable {
  case normalizedURL = "normalized_url"
  case sameMediaFile = "same_media_file"
  case sameContentHash = "same_content_hash"
  case sameTitleAndSource = "same_title_and_source"
  case semanticSimilar = "semantic_similar"

  public var displayText: String {
    switch self {
    case .normalizedURL: "同一作品（链接参数或路径不同）"
    case .sameMediaFile: "同一视频/音频文件"
    case .sameContentHash: "正文内容完全相同"
    case .sameTitleAndSource: "同来源同名条目"
    case .semanticSimilar: "语义高度相似（疑似搬运或重复）"
    }
  }
}

public enum JunkReason: String, Codable, Sendable, Equatable {
  case loginWall = "login_wall"
  case errorPage = "error_page"
  case emptyShell = "empty_shell"

  public var displayText: String {
    switch self {
    case .loginWall: "抓到的是网站登录页"
    case .errorPage: "抓到的是报错或验证页"
    case .emptyShell: "正文几乎为空且无音视频"
    }
  }
}

public struct DuplicateGroup: Identifiable, Sendable, Equatable {
  public let id: String
  public let reason: DuplicateReason
  public let recommendedKeepID: TaskID
  public let recommendedTrashIDs: [TaskID]
  public let items: [LibraryAuditRecord]
  public let similarity: Double?

  public init(
    id: String,
    reason: DuplicateReason,
    recommendedKeepID: TaskID,
    recommendedTrashIDs: [TaskID],
    items: [LibraryAuditRecord],
    similarity: Double? = nil
  ) {
    self.id = id
    self.reason = reason
    self.recommendedKeepID = recommendedKeepID
    self.recommendedTrashIDs = recommendedTrashIDs
    self.items = items
    self.similarity = similarity
  }
}

public struct JunkCandidate: Identifiable, Sendable, Equatable {
  public var id: TaskID { record.taskID }
  public let reason: JunkReason
  public let record: LibraryAuditRecord

  public init(reason: JunkReason, record: LibraryAuditRecord) {
    self.reason = reason
    self.record = record
  }
}

public struct LibraryAuditReport: Sendable, Equatable {
  public let scannedCount: Int
  public let duplicateGroups: [DuplicateGroup]
  public let junkItems: [JunkCandidate]

  public init(
    scannedCount: Int,
    duplicateGroups: [DuplicateGroup],
    junkItems: [JunkCandidate]
  ) {
    self.scannedCount = scannedCount
    self.duplicateGroups = duplicateGroups
    self.junkItems = junkItems
  }

  public var duplicateExtraCount: Int {
    duplicateGroups.reduce(0) { $0 + $1.recommendedTrashIDs.count }
  }

  public var totalRemovableCount: Int {
    duplicateExtraCount + junkItems.count
  }
}

public struct DuplicateMergeResult: Sendable, Equatable {
  public let keepID: TaskID
  public let trashedIDs: [TaskID]
  public let mergedTagCount: Int
  public let mergedCollectionCount: Int
  public let mergedNoteCount: Int

  public init(
    keepID: TaskID,
    trashedIDs: [TaskID],
    mergedTagCount: Int,
    mergedCollectionCount: Int,
    mergedNoteCount: Int
  ) {
    self.keepID = keepID
    self.trashedIDs = trashedIDs
    self.mergedTagCount = mergedTagCount
    self.mergedCollectionCount = mergedCollectionCount
    self.mergedNoteCount = mergedNoteCount
  }
}

/// 纯函数资料库查重与废页检测引擎（零副作用，UI 与 MCP 共用同一套判定）。
public enum LibraryDuplicateAudit {
  private static let trackingParams: Set<String> = [
    "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id",
    "spm", "spm_id_from", "vd_source", "from_spmid", "buvid",
    "xsec_token", "xsec_source", "share_token", "share_medium", "share_plat", "share_from",
    "from", "isappinstalled", "chksm", "scene", "mpshare", "srcid", "sharer_sharetime", "sharer_shareid",
    "ref", "source", "s", "t", "fbclid", "gclid", "mc_cid", "mc_eid",
    "jump", "invmdid", "shorturl", "modal_id",
  ]

  /// 忽略常见平台模板标题，避免把两场完全不同的直播都叫「直播Live」误判成重复。
  private static let genericPlaceholderTitles: Set<String> = [
    "无标题", "无标题笔记", "直播live", "直播间", "当前页面", "untitled",
  ]

  /// 跨入口 URL 归一化键（不改动冻结的 `CanonicalURL` v1 存储格式，专用于查重）。
  public static func normalizedURLKey(for rawURL: String) -> String? {
    guard let components = URLComponents(string: rawURL),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let rawHost = components.host?.lowercased(), !rawHost.isEmpty
    else { return nil }

    let host = rawHost
      .replacingOccurrences(of: #"^(?:www\.|m\.)"#, with: "", options: .regularExpression)
    let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

    // 1. 小红书：/explore/<id>、/discovery/item/<id>、/search_result/<id> 归为同一作品。
    if host == "xiaohongshu.com" || host.hasSuffix(".xiaohongshu.com")
      || host == "rednote.com" || host.hasSuffix(".rednote.com") {
      if let id = firstCapture(in: path, pattern: #"^(?:explore|discovery/item|search_result)/([0-9a-fA-F]{16,32})$"#) {
        return "platform:xiaohongshu:\(id.lowercased())"
      }
    }
    // 2. X / Twitter：/<any>/status/<id> 归为同一推文。
    if host == "x.com" || host == "twitter.com" || host.hasSuffix(".x.com") || host.hasSuffix(".twitter.com") {
      if let id = firstCapture(in: path, pattern: #"^(?:[^/]+/status|i/status)/(\d{5,25})(?:/.*)?$"#) {
        return "platform:x:\(id)"
      }
    }
    // 3. B 站：/video/BV... 或 av...
    if host == "bilibili.com" || host.hasSuffix(".bilibili.com") {
      if let id = firstCapture(in: path, pattern: #"^video/(BV[0-9A-Za-z]{10}|av\d+)(?:/.*)?$"#) {
        return "platform:bilibili:\(id)"
      }
    }
    // 4. YouTube：watch?v= / youtu.be / shorts / live
    if host == "youtu.be" {
      let id = path.split(separator: "/").first.map(String.init) ?? ""
      if id.range(of: #"^[A-Za-z0-9_-]{6,20}$"#, options: .regularExpression) != nil {
        return "platform:youtube:\(id)"
      }
    } else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
      if path == "watch", let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
         v.range(of: #"^[A-Za-z0-9_-]{6,20}$"#, options: .regularExpression) != nil {
        return "platform:youtube:\(v)"
      }
      if let id = firstCapture(in: path, pattern: #"^(?:shorts|live|embed)/([A-Za-z0-9_-]{6,20})(?:/.*)?$"#) {
        return "platform:youtube:\(id)"
      }
    }
    // 5. 抖音：/video/<id> 或 /note/<id>
    if host == "douyin.com" || host.hasSuffix(".douyin.com") || host == "iesdouyin.com" {
      if let id = firstCapture(in: path, pattern: #"^(?:video|note)/(\d{8,25})(?:/.*)?$"#) {
        return "platform:douyin:\(id)"
      }
    }

    // 6. 泛网页：去掉常见追踪参数并排序剩余参数。
    let keptItems = (components.queryItems ?? [])
      .filter { !trackingParams.contains($0.name.lowercased()) }
      .sorted { ($0.name.lowercased(), $0.value ?? "") < ($1.name.lowercased(), $1.value ?? "") }
    let queryPart = keptItems.map { "\($0.name.lowercased())=\($0.value ?? "")" }.joined(separator: "&")
    return queryPart.isEmpty ? "web:\(host)/\(path)" : "web:\(host)/\(path)?\(queryPart)"
  }

  public static func detectJunkReason(for record: LibraryAuditRecord) -> JunkReason? {
    guard !record.isUserAuthoredLocal,
          !record.hasMedia,
          !record.hasTranscript,
          !record.hasSummary,
          !record.hasNote,
          !record.isFavorite
    else { return nil }

    let head = record.bodyHead.trimmingCharacters(in: .whitespacesAndNewlines)
    let lowerHead = head.lowercased()

    if record.characterCount <= 400 {
      let loginMarkers = ["登录手机号", "请输入手机号", "获取验证码", "请输入验证码", "短信验证码", "扫码登录", "请先登录"]
      let loginHits = loginMarkers.filter { head.contains($0) }.count
      if loginHits >= 2 || (loginHits >= 1 && record.characterCount <= 140) {
        return .loginWall
      }

      let errorMarkers = [
        "uh oh! there was an error",
        "验证码中间页",
        "访问受限",
        "页面不存在",
        "404 not found",
        "access denied",
        "just a moment...",
        "enable javascript and cookies to continue",
      ]
      if errorMarkers.contains(where: { lowerHead.contains($0) }) {
        return .errorPage
      }
    }

    if (record.canonicalURL.hasPrefix("http://") || record.canonicalURL.hasPrefix("https://")),
       record.characterCount < 20 {
      return .emptyShell
    }

    return nil
  }

  public static func analyze(
    records: [LibraryAuditRecord],
    semanticPairs: [(TaskID, TaskID, Double)] = []
  ) -> LibraryAuditReport {
    let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.taskID, $0) })
    var groups: [DuplicateGroup] = []
    var groupedTaskIDs = Set<TaskID>()

    func sortForRetention(_ list: [LibraryAuditRecord]) -> [LibraryAuditRecord] {
      list.sorted { lhs, rhs in
        if lhs.retentionScore != rhs.retentionScore {
          return lhs.retentionScore > rhs.retentionScore
        }
        if lhs.createdAtMilliseconds != rhs.createdAtMilliseconds {
          return lhs.createdAtMilliseconds < rhs.createdAtMilliseconds
        }
        return lhs.taskID.rawValue < rhs.taskID.rawValue
      }
    }

    func registerBucket(
      prefix: String,
      reason: DuplicateReason,
      buckets: [String: [LibraryAuditRecord]]
    ) {
      for (key, members) in buckets.sorted(by: { $0.key < $1.key }) {
        let fresh = members.filter { !groupedTaskIDs.contains($0.taskID) }
        guard fresh.count > 1 else { continue }
        let ordered = sortForRetention(fresh)
        let keep = ordered[0].taskID
        let trash = ordered.dropFirst().map(\.taskID)
        for item in ordered { groupedTaskIDs.insert(item.taskID) }
        groups.append(DuplicateGroup(
          id: "\(prefix):\(key)",
          reason: reason,
          recommendedKeepID: keep,
          recommendedTrashIDs: trash,
          items: ordered
        ))
      }
    }

    // 1. 归一化 URL / 平台作品 ID 重复
    var urlBuckets: [String: [LibraryAuditRecord]] = [:]
    for record in records {
      if let key = normalizedURLKey(for: record.canonicalURL) {
        urlBuckets[key, default: []].append(record)
      }
    }
    registerBucket(prefix: "url", reason: .normalizedURL, buckets: urlBuckets)

    // 2. 同一媒体文件 SHA-256 重复
    var mediaBuckets: [String: [LibraryAuditRecord]] = [:]
    for record in records where !groupedTaskIDs.contains(record.taskID) {
      if let sha = record.mediaSHA256?.trimmingCharacters(in: .whitespacesAndNewlines), !sha.isEmpty {
        mediaBuckets[sha, default: []].append(record)
      }
    }
    registerBucket(prefix: "media", reason: .sameMediaFile, buckets: mediaBuckets)

    // 3. 正文 SHA-256 完全相同（至少 30 字，避免占位短文误伤）
    var bodyBuckets: [String: [LibraryAuditRecord]] = [:]
    for record in records where !groupedTaskIDs.contains(record.taskID) {
      if record.characterCount >= 30, !record.bodySHA256.isEmpty {
        bodyBuckets[record.bodySHA256, default: []].append(record)
      }
    }
    registerBucket(prefix: "body", reason: .sameContentHash, buckets: bodyBuckets)

    // 4. 同来源同标题重复（标题 >= 8 字，排除平台通用占位标题）
    var titleBuckets: [String: [LibraryAuditRecord]] = [:]
    for record in records where !groupedTaskIDs.contains(record.taskID) {
      let cleanTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard cleanTitle.count >= 8, !genericPlaceholderTitles.contains(cleanTitle) else { continue }
      let hostKey = HistoryPlatformRegistry.canonicalHost(for: record.host)
      guard !hostKey.isEmpty else { continue }
      titleBuckets["\(hostKey)|\(cleanTitle)", default: []].append(record)
    }
    registerBucket(prefix: "title", reason: .sameTitleAndSource, buckets: titleBuckets)

    // 5. 本地语义向量超高相似（跨平台搬运 / 不同标题但内容几乎一致）
    let sortedPairs = semanticPairs
      .filter { $0.0 != $0.1 && $0.2 >= 0.92 }
      .sorted { $0.2 > $1.2 }
    for (leftID, rightID, similarity) in sortedPairs {
      guard !groupedTaskIDs.contains(leftID),
            !groupedTaskIDs.contains(rightID),
            let left = byID[leftID],
            let right = byID[rightID],
            left.characterCount >= 40,
            right.characterCount >= 40
      else { continue }
      let ordered = sortForRetention([left, right])
      groupedTaskIDs.insert(leftID)
      groupedTaskIDs.insert(rightID)
      groups.append(DuplicateGroup(
        id: "sem:\(ordered[0].taskID.rawValue):\(ordered[1].taskID.rawValue)",
        reason: .semanticSimilar,
        recommendedKeepID: ordered[0].taskID,
        recommendedTrashIDs: [ordered[1].taskID],
        items: ordered,
        similarity: (similarity * 1000).rounded() / 1000
      ))
    }

    let keeperIDs = Set(groups.map(\.recommendedKeepID))
    let trashInGroups = Set(groups.flatMap(\.recommendedTrashIDs))
    let junkItems = records.compactMap { record -> JunkCandidate? in
      guard !keeperIDs.contains(record.taskID), !trashInGroups.contains(record.taskID) else { return nil }
      guard let reason = detectJunkReason(for: record) else { return nil }
      return JunkCandidate(reason: reason, record: record)
    }

    return LibraryAuditReport(
      scannedCount: records.count,
      duplicateGroups: groups,
      junkItems: junkItems
    )
  }

  private static func firstCapture(in text: String, pattern: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range),
          match.numberOfRanges >= 2,
          let swiftRange = Range(match.range(at: 1), in: text)
    else { return nil }
    return String(text[swiftRange])
  }
}
