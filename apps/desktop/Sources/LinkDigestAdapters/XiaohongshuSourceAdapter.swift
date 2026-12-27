import Foundation
import LinkDigestCore

/// 小红书手动链接。
///
/// 手机分享链接（`xhslink` 短链 → 主站 `/explore/{id}?xsec_token=...`）在未登录时
/// 也能拿到公开笔记页。先无 Cookie 抓一次；失败且用户在设置里登录过，再带
/// App 自有会话重试。两次都拿不到笔记时，带 `xsec_token` 的失效页走
/// `shareLinkExpired`；不带访问码的裸链接被跳到失效页时走 `shareLinkMissingToken`，其余仍引导登录。
///
/// 无 fetcher 的 `init()` 保持旧行为：不发请求，直接 `loginRequired`。
public struct XiaohongshuSourceAdapter: SourceAdapting, Sendable {
  private let plainFetcher: (any WebPageFetcher)?
  private let sessionFetcher: SessionAwareHTMLFetcher?
  private let hasSession: @Sendable () async -> Bool
  private let now: @Sendable () -> Date

  public init() {
    self.plainFetcher = nil
    self.sessionFetcher = nil
    self.hasSession = { false }
    self.now = Date.init
  }

  public init(
    fetcher: any WebPageFetcher,
    resources: any SafeResourceFetching,
    cookieHeader: @escaping @Sendable () async -> String?,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.plainFetcher = fetcher
    self.sessionFetcher = SessionAwareHTMLFetcher(
      plain: fetcher,
      resources: resources,
      cookieHeader: cookieHeader,
      // Cookie 只发给笔记主站，绝不跟着短链域走。
      allowsRedirectTarget: { XiaohongshuURL.matchesSessionHost($0) },
      referer: "https://www.xiaohongshu.com/"
    )
    self.hasSession = { await cookieHeader()?.isEmpty == false }
    self.now = now
  }

  public func takesOwnership(of url: URL) -> Bool {
    XiaohongshuURL.matches(url)
  }

  public func capture(url: URL) async throws -> CapturedDocument {
    guard XiaohongshuURL.matches(url) else { throw ManualLinkError.invalidURL }
    guard let sessionFetcher, let plainFetcher else {
      throw ManualLinkError.loginRequired
    }

    let targetURL = try await resolveTarget(url, using: plainFetcher)
    guard XiaohongshuURL.matchesSessionHost(targetURL) else {
      throw ManualLinkError.loginRequired
    }
    let noteID = XiaohongshuURL.noteID(from: targetURL)

    var lastPage: WebPageFetchResult?
    var publicFetchError: ManualLinkError?
    do {
      let page = try await fetchPage(plainFetcher, url: targetURL)
      lastPage = page
      if let document = makeDocument(
        page: page,
        noteID: noteID,
        method: "xiaohongshu_public_html"
      ) {
        return document
      }
    } catch let error as ManualLinkError {
      if error == .cancelled { throw error }
      publicFetchError = error
    }

    if await hasSession() {
      let page: WebPageFetchResult
      do {
        page = try await sessionFetcher.fetch(url: targetURL)
      } catch let error as ManualLinkError {
        throw error
      } catch is CancellationError {
        throw ManualLinkError.cancelled
      } catch {
        throw ManualLinkError.network
      }
      lastPage = page
      if let document = makeDocument(
        page: page,
        noteID: noteID,
        method: "xiaohongshu_session_html"
      ) {
        return document
      }
    }

    if XiaohongshuURL.hasXsecToken(targetURL),
       let page = lastPage,
       XiaohongshuPageParser.looksLikeExpiredShare(html: page.html, url: page.url) {
      throw ManualLinkError.shareLinkExpired
    }
    // 不带访问码的 /explore/{id} 裸链接，未登录时会被跳到 404（error_code 300031）。
    // 这不是「要登录」：登录态下裸链接能不能抓没有验证过，所以只在页面确实是 404/失效页时
    // 才断定缺访问码，其余（验证码、空壳页）仍按登录/验证处理。
    if noteID != nil,
       !XiaohongshuURL.hasXsecToken(targetURL),
       let page = lastPage,
       XiaohongshuPageParser.looksLikeExpiredShare(html: page.html, url: page.url) {
      throw ManualLinkError.shareLinkMissingToken
    }
    if lastPage == nil, let publicFetchError {
      throw publicFetchError
    }
    throw ManualLinkError.loginRequired
  }

  private func resolveTarget(_ url: URL, using fetcher: any WebPageFetcher) async throws -> URL {
    guard XiaohongshuURL.isShortLink(url) else { return url }
    let resolved = try await fetchPage(fetcher, url: url)
    guard XiaohongshuURL.matchesSessionHost(resolved.url) else {
      throw ManualLinkError.loginRequired
    }
    return resolved.url
  }

  private func fetchPage(_ fetcher: any WebPageFetcher, url: URL) async throws -> WebPageFetchResult {
    do {
      return try await fetcher.fetch(url: url)
    } catch let error as ManualLinkError {
      throw error
    } catch is CancellationError {
      throw ManualLinkError.cancelled
    } catch {
      throw ManualLinkError.network
    }
  }

  private func makeDocument(
    page: WebPageFetchResult,
    noteID: String?,
    method: String
  ) -> CapturedDocument? {
    let pathLower = page.url.path.lowercased()
    if pathLower == "/login" || pathLower.hasPrefix("/login/")
      || pathLower == "/website-login" || pathLower.hasPrefix("/website-login/") {
      return nil
    }
    let timestamp = ISO8601DateFormatter().string(from: now())
    // 分享链接的 xsec_token 是有时效的签名，不该跟着落库；有 noteID 时收成干净的笔记地址。
    let storedURL = noteID.map { "https://www.xiaohongshu.com/explore/\($0)" } ?? page.url.absoluteString
    if let detail = XiaohongshuPageParser.parseInitialState(html: page.html, noteID: noteID) {
      let text = XiaohongshuPageParser.documentText(from: detail)
      guard !text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty
              || !detail.title.isEmpty
      else { return nil }
      return CapturedDocument(
        createdAt: timestamp,
        idempotencyKey: "manual:\(UUID().uuidString.lowercased())",
        origin: .manualLink,
        url: storedURL,
        title: detail.title,
        platform: "xiaohongshu",
        method: method,
        text: text,
        completeness: "full_article",
        capturedAt: timestamp,
        sourceLabel: "手动链接（小红书笔记）",
        media: detail.video.map { video in
          CaptureMedia(
            platform: "xiaohongshu",
            videoURL: video.url.absoluteString,
            coverURL: detail.imageURLs.first?.absoluteString,
            durationSeconds: video.durationSeconds,
            author: detail.author,
            fallbackVideoURLs: video.fallbackURLs.map(\.absoluteString)
          )
        }
      )
    }
    if XiaohongshuPageParser.looksLikeExpiredShare(html: page.html, url: page.url) {
      return nil
    }
    guard let parsed = XiaohongshuPageParser.parse(html: page.html) else { return nil }
    let text = XiaohongshuPageParser.documentText(
      title: parsed.title,
      author: parsed.author,
      description: parsed.description,
      imageURL: parsed.imageURL
    )
    guard !text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return CapturedDocument(
      createdAt: timestamp,
      idempotencyKey: "manual:\(UUID().uuidString.lowercased())",
      origin: .manualLink,
      url: storedURL,
      title: parsed.title,
      platform: "xiaohongshu",
      method: method,
      text: text,
      completeness: "best_effort",
      capturedAt: timestamp,
      sourceLabel: "手动链接（小红书笔记）",
      media: parsed.videoURL.map { videoURL in
        CaptureMedia(
          platform: "xiaohongshu",
          videoURL: videoURL.absoluteString,
          coverURL: parsed.imageURL?.absoluteString,
          author: parsed.author
        )
      }
    )
  }
}

public enum XiaohongshuURL {
  /// 短链 `xhslink.com` / `xhslink.cn` 及国际主站 `rednote.com` 也算。
  /// 它们 302 到 `xiaohongshu.com` / `rednote.com`，分享链接常带 `xsec_token`。
  private static let claimHosts = ["xiaohongshu.com", "rednote.com", "xhslink.com", "xhslink.cn"]
  private static let sessionHosts = ["xiaohongshu.com", "rednote.com"]
  private static let shortLinkHosts = ["xhslink.com", "xhslink.cn"]

  public static func matches(_ url: URL) -> Bool {
    guard ["http", "https"].contains(url.scheme?.lowercased()),
          let host = normalizedHost(url.host)
    else { return false }
    return claimHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
  }

  /// 带会话的请求允许跳到哪些 host——决定 Cookie 能跟到哪，比 `matches` 严。
  /// 短链域只用来展开，不接收登录态。
  public static func matchesSessionHost(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
          let host = normalizedHost(url.host)
    else { return false }
    return sessionHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
  }

  public static func isShortLink(_ url: URL) -> Bool {
    guard ["http", "https"].contains(url.scheme?.lowercased()),
          let host = normalizedHost(url.host)
    else { return false }
    return shortLinkHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
  }

  public static func hasXsecToken(_ url: URL) -> Bool {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?
      .contains(where: { $0.name == "xsec_token" && !($0.value ?? "").isEmpty }) == true
  }

  /// 主站笔记裸链接：有笔记编号、没有 `xsec_token`（短链不算，它跳转时会带上）。
  public static func isBareNoteLink(_ url: URL) -> Bool {
    matches(url) && !isShortLink(url) && noteID(from: url) != nil && !hasXsecToken(url)
  }

  /// `/explore/{id}` 或 `/discovery/item/{id}`，id 为 24 位十六进制。
  public static func noteID(from url: URL) -> String? {
    let parts = url.pathComponents.filter { $0 != "/" }
    let candidate: String?
    if parts.count >= 2, parts[0].lowercased() == "explore" {
      candidate = parts[1]
    } else if parts.count >= 3,
              parts[0].lowercased() == "discovery",
              parts[1].lowercased() == "item" {
      candidate = parts[2]
    } else if parts.count >= 4,
              parts[0].lowercased() == "user",
              parts[1].lowercased() == "profile",
              parts[2].range(of: #"^[0-9a-fA-F]{16,32}$"#, options: .regularExpression) != nil {
      candidate = parts[3]
    } else {
      candidate = nil
    }
    guard let candidate, candidate.range(of: #"^[0-9a-fA-F]{24}$"#, options: .regularExpression) != nil else {
      return nil
    }
    return candidate.lowercased()
  }

  private static func normalizedHost(_ raw: String?) -> String? {
    guard var host = raw?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
    return host
  }
}

/// 笔记页解析。
///
/// 优先读 `window.__INITIAL_STATE__` 里的 `note.noteDetailMap`（标题、正文、
/// 互动数、图片、话题、发布时间）。对象字面量里会出现字面 `undefined`，解析前
/// 换成 `null`。失败时再退回 og:meta——2026-07-26 真机校准过，og:title /
/// og:description 仍是完整标题与正文。
public enum XiaohongshuPageParser {
  public struct Parsed: Sendable, Equatable {
    public let title: String
    public let author: String?
    public let description: String
    public let imageURL: URL?
    public let videoURL: URL?
  }

  public struct NoteDetail: Sendable, Equatable {
    public let title: String
    public let desc: String
    public let author: String?
    public let publishedAt: String?
    public let likes: String?
    public let comments: String?
    public let shares: String?
    public let collects: String?
    public let imageURLs: [URL]
    public let tags: [String]
    public let isVideo: Bool
    public let noteID: String
    /// 视频笔记的直链（带限时签名，只在这次保存里下载，不落库）。
    public let video: VideoStream?
  }

  public struct VideoStream: Sendable, Equatable {
    public let url: URL
    /// 同一条视频较低档的直链，按页面给的顺序。
    public let fallbackURLs: [URL]
    public let durationSeconds: Double?
  }

  private static let initialStateByteLimit = 4 * 1_024 * 1_024
  private static let maxImages = 35
  private static let countPattern = #"^\d+(\.\d+)?[万亿wWkK]?$"#

  public static func parse(html: String) -> Parsed? {
    let ogTitle = metaContent(html: html, property: "og:title")
    let ogDescription = metaContent(html: html, property: "og:description")
    // 未登录 / 会话过期时服务端返回登录墙外壳：og:title 是站点名，og:description
    // 是固定的站点简介，两者都不含笔记内容。
    guard let ogDescription, !ogDescription.isEmpty else { return nil }
    // 只挡「描述为空」不够：会话过期时服务端返回 200 + 外壳 + 站点宣传语，
    // 那种情况下 parse 会成功，入库一条标题「小红书」、正文是宣传语的记录。
    // 标题去尾正则要求前置分隔符，裸「小红书」清不掉，于是它看着还挺像回事。
    guard !isSiteBoilerplate(title: ogTitle, description: ogDescription) else { return nil }
    let rawTitle = ogTitle ?? ""
    // 去掉「 - 小红书」「 - rednote」这类站点后缀。
    let title = rawTitle
      .replacingOccurrences(
        of: #"[_\-—|]\s*(小红书|xiaohongshu|rednote|RED)\s*$"#,
        with: "",
        options: [.regularExpression, .caseInsensitive]
      )
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    guard !title.isEmpty else { return nil }
    // 去掉站点后缀后如果只剩站名本身，说明这就是外壳，不是笔记。
    guard !siteNames.contains(title.lowercased()) else { return nil }
    return Parsed(
      title: title,
      author: metaContent(html: html, property: "og:xhs:note_user_nickname"),
      description: ogDescription,
      imageURL: noteImageURL(html: html),
      videoURL: metaContent(html: html, property: "og:video").flatMap(acceptedImageURL)
    )
  }

  public static func parseInitialState(html: String, noteID: String?) -> NoteDetail? {
    guard let raw = extractInitialStateObject(from: html) else { return nil }
    guard raw.utf8.count <= initialStateByteLimit else { return nil }
    let sanitized = sanitizeInitialStateJSON(raw)
    guard let data = sanitized.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data),
          let root = json as? [String: Any]
    else { return nil }

    let noteRoot = root["note"] as? [String: Any]
    let map = noteRoot?["noteDetailMap"] as? [String: Any] ?? [:]
    guard let resolvedID = resolveNoteID(requested: noteID, noteRoot: noteRoot, map: map),
          let entry = map[resolvedID] as? [String: Any]
    else { return nil }
    let note = (entry["note"] as? [String: Any]) ?? entry

    let title = jsonString(note["title"]) ?? ""
    let desc = jsonString(note["desc"]) ?? ""
    let user = note["user"] as? [String: Any]
    let author = jsonString(user?["nickname"])
    let interact = note["interactInfo"] as? [String: Any]
    var images = imageURLs(from: note["imageList"] as? [Any] ?? [])
    // Some video notes expose only the page's own cover metadata.
    if images.isEmpty, let cover = noteImageURL(html: html) { images = [cover] }
    let tags = tagNames(from: note["tagList"] as? [Any] ?? [])
    let type = (jsonString(note["type"]) ?? jsonString(note["noteType"]))?.lowercased()
    let publishedAt = jsonInt64(note["time"]).map(iso8601UTCMilliseconds(fromMilliseconds:))

    guard !title.isEmpty || !desc.isEmpty || !images.isEmpty else { return nil }

    return NoteDetail(
      title: strippedSiteSuffix(title),
      desc: desc,
      author: author,
      publishedAt: publishedAt,
      likes: acceptedCount(jsonString(interact?["likedCount"])),
      comments: acceptedCount(jsonString(interact?["commentCount"])),
      shares: acceptedCount(jsonString(interact?["shareCount"])),
      collects: acceptedCount(jsonString(interact?["collectedCount"])),
      imageURLs: images,
      tags: tags,
      isVideo: type == "video",
      noteID: resolvedID,
      video: type == "video" ? videoStream(from: note) : nil
    )
  }

  /// 页面状态里的视频流：先兼容旧版 `video.media.stream.{h264,h265,av1}`，再解析新版
  /// `video.mediaV2`（JSON 字符串或字典，使用 `EF4`/`EF5` 与 `master_url`/`backup_urls`），
  /// 优先完整音画 MP4 并跳过无音轨的 fmp4 分段。直链只认小红书/Rednote 自家 CDN。
  private static func videoStream(from note: [String: Any]) -> VideoStream? {
    guard let video = note["video"] as? [String: Any] else { return nil }
    let capaDuration = jsonInt64((video["capa"] as? [String: Any])?["duration"]).map(Double.init)

    func collectURLs(from entry: [String: Any]) -> [URL] {
      var urls: [URL] = []
      let master = jsonString(entry["masterUrl"]) ?? jsonString(entry["master_url"])
      let backups = (entry["backupUrls"] as? [Any] ?? entry["backup_urls"] as? [Any] ?? [])
        .prefix(8)
        .map(jsonString)
      for raw in ([master] + backups).compactMap({ $0 }) {
        let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
        if let url = acceptedImageURL(normalized), !urls.contains(url) {
          urls.append(url)
        }
      }
      return urls
    }

    let legacyStream = (video["media"] as? [String: Any])?["stream"] as? [String: Any]
    if let legacyStream {
      for codec in ["h264", "h265", "av1"] {
        guard let entries = legacyStream[codec] as? [Any] else { continue }
        var urls: [URL] = []
        var entryDuration: Double?
        for raw in entries.prefix(4) {
          guard let entry = raw as? [String: Any] else { continue }
          if let first = collectURLs(from: entry).first, !urls.contains(first) {
            urls.append(first)
          }
          if entryDuration == nil, let ms = jsonInt64(entry["duration"]), ms > 0 {
            entryDuration = Double(ms) / 1_000
          }
        }
        guard let primary = urls.first else { continue }
        let duration = [capaDuration, entryDuration].compactMap { $0 }.first { $0 > 0 }
        return VideoStream(url: primary, fallbackURLs: Array(urls.dropFirst()), durationSeconds: duration)
      }
    }

    var v2Stream: [String: Any]?
    if let rawString = video["mediaV2"] as? String,
       rawString.utf8.count <= 2 * 1_024 * 1_024,
       let data = rawString.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      v2Stream = parsed["stream"] as? [String: Any]
    } else if let mediaV2 = video["mediaV2"] as? [String: Any] {
      v2Stream = mediaV2["stream"] as? [String: Any]
    }

    let candidateMaps = [v2Stream, legacyStream].compactMap { $0 }
    struct RankedEntry {
      let formatScore: Int
      let codecScore: Int
      let resolutionScore: Int64
      let bitrateScore: Int64
      let order: Int
      let urls: [URL]
      let durationSeconds: Double?
    }
    var ranked: [RankedEntry] = []
    var order = 0
    let preferredKeys = ["EF4", "h264", "h265", "av1", "EF6", "EF7", "EF5"]
    for streamMap in candidateMaps {
      let extraKeys = streamMap.keys.filter { !preferredKeys.contains($0) }.sorted()
      for key in preferredKeys + extraKeys {
        guard let entries = streamMap[key] as? [Any] else { continue }
        for raw in entries.prefix(8) {
          guard let entry = raw as? [String: Any] else { continue }
          let urls = collectURLs(from: entry)
          guard let primary = urls.first else { continue }
          let format = jsonString(entry["format"])?.lowercased() ?? ""
          let audioCodec = (jsonString(entry["audio_codec"]) ?? jsonString(entry["audioCodec"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
          let videoCodec = (jsonString(entry["video_codec"]) ?? jsonString(entry["videoCodec"]) ?? key).lowercased()
          let pathLower = primary.path.lowercased()
          let isFmp4 = format == "fmp4" || pathLower.hasSuffix(".m4s")
          if isFmp4 && audioCodec.isEmpty { continue }
          let formatScore: Int
          if format == "mp4" && !audioCodec.isEmpty {
            formatScore = 3
          } else if format == "mp4" || pathLower.hasSuffix(".mp4") {
            formatScore = 2
          } else if isFmp4 {
            formatScore = 0
          } else {
            formatScore = 1
          }
          let codecScore: Int
          if videoCodec.contains("264") || videoCodec.contains("avc") || key == "EF4" {
            codecScore = 2
          } else if videoCodec.contains("265") || videoCodec.contains("hevc") || videoCodec.contains("hvc") {
            codecScore = 1
          } else {
            codecScore = 0
          }
          let width = jsonInt64(entry["width"]) ?? 0
          let height = jsonInt64(entry["height"]) ?? 0
          let resolutionScore = max(width, height)
          let bitrateScore = jsonInt64(entry["video_bitrate"])
            ?? jsonInt64(entry["videoBitrate"])
            ?? jsonInt64(entry["avg_bitrate"])
            ?? jsonInt64(entry["avgBitrate"])
            ?? jsonInt64(entry["size"])
            ?? 0
          let entryDuration = jsonInt64(entry["duration"]).flatMap { $0 > 0 ? Double($0) / 1_000 : nil }
          ranked.append(
            RankedEntry(
              formatScore: formatScore,
              codecScore: codecScore,
              resolutionScore: resolutionScore,
              bitrateScore: bitrateScore,
              order: order,
              urls: urls,
              durationSeconds: entryDuration
            )
          )
          order += 1
        }
      }
    }
    ranked.sort { lhs, rhs in
      if lhs.formatScore != rhs.formatScore { return lhs.formatScore > rhs.formatScore }
      if lhs.codecScore != rhs.codecScore { return lhs.codecScore > rhs.codecScore }
      if lhs.resolutionScore != rhs.resolutionScore { return lhs.resolutionScore > rhs.resolutionScore }
      if lhs.bitrateScore != rhs.bitrateScore { return lhs.bitrateScore > rhs.bitrateScore }
      return lhs.order < rhs.order
    }
    guard let best = ranked.first, let primary = best.urls.first else { return nil }
    var fallbacks: [URL] = Array(best.urls.dropFirst())
    for item in ranked.dropFirst() {
      for url in item.urls where url != primary && !fallbacks.contains(url) {
        fallbacks.append(url)
      }
    }
    let duration = [capaDuration, best.durationSeconds].compactMap { $0 }.first { $0 > 0 }
    return VideoStream(url: primary, fallbackURLs: fallbacks, durationSeconds: duration)
  }

  /// 站点自称。标题去掉分隔符后缀后若正好是其中之一，说明拿到的是外壳。
  static let siteNames: Set<String> = [
    "小红书", "小红书 - 你的生活指南", "你的生活指南", "xiaohongshu", "rednote", "red",
    "log in - rednote", "log in - rednote - share, connect, love",
  ]

  /// 登录墙外壳的固定文案特征。
  ///
  /// 这些是小红书给未登录访客和搜索引擎看的站点简介，不随笔记变化。命中即说明
  /// 会话无效——服务端返回 200，但内容是外壳。
  private static let boilerplateMarkers = [
    "你的生活指南", "标记我的生活", "全世界的好东西", "3亿人的生活经验",
    "更多有趣内容尽在小红书", "下载小红书",
    "Join rednote and connect with people from around the world",
  ]

  static func isSiteBoilerplate(title: String?, description: String) -> Bool {
    let normalizedTitle = (title ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    if siteNames.contains(normalizedTitle.lowercased()) { return true }
    return boilerplateMarkers.contains { description.contains($0) }
  }

  /// 服务端 200 但跳到 `/404?error_code=300031`，或标题写「页面不见了」。
  static func looksLikeExpiredShare(html: String, url: URL) -> Bool {
    let path = url.path
    if path == "/404" || path.hasPrefix("/404/") { return true }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    if items.contains(where: { $0.name == "error_code" && $0.value == "300031" }) {
      return true
    }
    if html.contains("error_code=300031") { return true }
    if html.contains("小红书 - 你访问的页面不见了") { return true }
    return false
  }

  public static func documentText(from detail: NoteDetail) -> String {
    var frontmatter: [String] = []
    if let author = detail.author, !author.isEmpty {
      frontmatter.append("author: \(yamlQuoted(author))")
    }
    if let published = detail.publishedAt, !published.isEmpty {
      frontmatter.append("published: \(yamlQuoted(published))")
    }
    if let likes = detail.likes { frontmatter.append("likes: \(yamlQuoted(likes))") }
    if let comments = detail.comments { frontmatter.append("comments: \(yamlQuoted(comments))") }
    if let shares = detail.shares { frontmatter.append("shares: \(yamlQuoted(shares))") }
    if let collects = detail.collects { frontmatter.append("collects: \(yamlQuoted(collects))") }

    var body = normalizeTopicMarkers(in: detail.desc)
    let missingTags = detail.tags.filter { tag in !body.contains("#\(tag)") }
    if !missingTags.isEmpty {
      if !body.isEmpty { body.append("\n") }
      body.append(missingTags.map { "#\($0)" }.joined(separator: " "))
    }
    if !detail.imageURLs.isEmpty {
      if !body.isEmpty { body.append("\n") }
      body.append(detail.imageURLs.map { "![](\($0.absoluteString))" }.joined(separator: "\n"))
    }
    body = body.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    if frontmatter.isEmpty { return body }
    return "---\n\(frontmatter.joined(separator: "\n"))\n---\n\n\(body)"
  }

  public static func documentText(
    title: String,
    author: String?,
    description: String,
    imageURL: URL? = nil
  ) -> String {
    var frontmatter: [String] = []
    if let author, !author.isEmpty {
      frontmatter.append("author: \(yamlQuoted(author))")
    }
    var lines: [String] = []
    lines.append(description)
    if let imageURL {
      lines.append("")
      lines.append("![](\(imageURL.absoluteString))")
    }
    let body = lines.joined(separator: "\n").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    if frontmatter.isEmpty { return body }
    return "---\n\(frontmatter.joined(separator: "\n"))\n---\n\n\(body)"
  }

  /// 笔记封面。登录墙站点 logo 不在 xhscdn 上，parse 已经挡过外壳。
  static func noteImageURL(html: String) -> URL? {
    guard let raw = metaContent(html: html, property: "og:image") else { return nil }
    return acceptedImageURL(raw)
  }

  /// property 和 name 两种写法都要认：小红书两种都下发过。
  /// 全页先找 `property`，没有非空结果再找 `name`，与旧正则两轮扫描一致。
  static func metaContent(html: String, property: String) -> String? {
    firstMetaContent(html: html, key: property, attribute: "property")
      ?? firstMetaContent(html: html, key: property, attribute: "name")
  }

  private static func firstMetaContent(html: String, key: String, attribute: String) -> String? {
    var cursor = html.startIndex
    while let tagStart = nextMetaTagStart(in: html, from: cursor) {
      let parsed = parseMetaTagAttributes(in: html, tagStart: tagStart)
      cursor = parsed.end
      guard metaAttribute(parsed.attrs, named: attribute, equals: key),
            let raw = parsed.attrs["content"] else { continue }
      let decoded = decodeMetaEntities(raw)
        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
      if !decoded.isEmpty { return decoded }
    }
    return nil
  }

  /// 标签名必须恰好是 `meta`：后面只能是空白、`/` 或 `>`，排除 `<metadata>` / `<meta:custom>`。
  private static func nextMetaTagStart(in html: String, from start: String.Index) -> String.Index? {
    var cursor = start
    while cursor < html.endIndex {
      guard let range = html.range(
        of: "<meta",
        options: .caseInsensitive,
        range: cursor..<html.endIndex
      ) else {
        return nil
      }
      let afterName = range.upperBound
      if afterName < html.endIndex {
        let next = html[afterName]
        if !(next.isWhitespace || next == "/" || next == ">") {
          cursor = afterName
          continue
        }
      }
      return range.lowerBound
    }
    return nil
  }

  /// 按 HTML 属性规则读到标签结束：引号内的 `>`、相反引号保留；属性名精确匹配。
  private static func parseMetaTagAttributes(
    in html: String,
    tagStart: String.Index
  ) -> (attrs: [String: String], end: String.Index) {
    var index = html.index(tagStart, offsetBy: 5, limitedBy: html.endIndex) ?? html.endIndex
    var attrs: [String: String] = [:]
    while index < html.endIndex {
      while index < html.endIndex {
        let char = html[index]
        if char.isWhitespace || char == "/" {
          index = html.index(after: index)
          continue
        }
        break
      }
      if index >= html.endIndex { break }
      if html[index] == ">" {
        index = html.index(after: index)
        break
      }

      let nameStart = index
      while index < html.endIndex {
        let char = html[index]
        if char.isWhitespace || char == "=" || char == ">" || char == "/" { break }
        index = html.index(after: index)
      }
      let name = String(html[nameStart..<index]).lowercased()

      while index < html.endIndex, html[index].isWhitespace {
        index = html.index(after: index)
      }

      var value = ""
      if index < html.endIndex, html[index] == "=" {
        index = html.index(after: index)
        while index < html.endIndex, html[index].isWhitespace {
          index = html.index(after: index)
        }
        if index < html.endIndex {
          let delimiter = html[index]
          if delimiter == "\"" || delimiter == "'" {
            index = html.index(after: index)
            let valueStart = index
            while index < html.endIndex, html[index] != delimiter {
              index = html.index(after: index)
            }
            value = String(html[valueStart..<index])
            if index < html.endIndex {
              index = html.index(after: index)
            }
          } else {
            let valueStart = index
            while index < html.endIndex {
              let char = html[index]
              if char.isWhitespace || char == ">" { break }
              index = html.index(after: index)
            }
            value = String(html[valueStart..<index])
          }
        }
      }

      if !name.isEmpty, attrs[name] == nil {
        attrs[name] = value
      }
    }
    return (attrs, index)
  }

  private static func metaAttribute(
    _ attrs: [String: String],
    named name: String,
    equals expected: String
  ) -> Bool {
    guard let value = attrs[name] else { return false }
    return value.caseInsensitiveCompare(expected) == .orderedSame
  }

  private static func decodeMetaEntities(_ raw: String) -> String {
    raw
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&#39;", with: "'")
  }

  private static func extractInitialStateObject(from html: String) -> String? {
    guard let marker = html.range(of: "window.__INITIAL_STATE__") else { return nil }
    let afterMarker = html[marker.upperBound...]
    guard let equal = afterMarker.firstIndex(of: "=") else { return nil }
    let afterEqual = afterMarker[afterMarker.index(after: equal)...]
    guard let scriptEnd = afterEqual.range(of: "</script>", options: .caseInsensitive) else {
      return nil
    }
    var object = String(afterEqual[..<scriptEnd.lowerBound])
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    if object.hasSuffix(";") { object.removeLast() }
    object = object.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    return object.isEmpty ? nil : object
  }

  /// 将 `window.__INITIAL_STATE__` 中的非 JSON JavaScript 字面量（`undefined`、
  /// `new Set([...])`、`new Map(...)`、`new Date(...)`、`NaN`/`Infinity`）在双引号字符串
  /// 之外安全替换为合法 JSON，不破坏正文中的普通文本。
  /// 2026-12-16 实测：小红书/Rednote 服务端在 `translate.originalCommentIds` 写入
  /// `new Set([])`，导致原有仅替换 `:undefined` 的逻辑使全站 SSR 状态解析失败。
  static func sanitizeInitialStateJSON(_ raw: String) -> String {
    let bytes = Array(raw.utf8)
    let count = bytes.count
    var out: [UInt8] = []
    out.reserveCapacity(count)

    func isPrevBoundary(_ index: Int) -> Bool {
      if index == 0 { return true }
      switch bytes[index - 1] {
      case UInt8(ascii: ":"), UInt8(ascii: ","), UInt8(ascii: "["),
           UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"):
        return true
      default:
        return false
      }
    }

    func isNextBoundary(_ index: Int) -> Bool {
      if index >= count { return true }
      switch bytes[index] {
      case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"),
           UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"):
        return true
      default:
        return false
      }
    }

    func matches(_ literal: [UInt8], at index: Int) -> Bool {
      guard index + literal.count <= count else { return false }
      for offset in 0..<literal.count where bytes[index + offset] != literal[offset] {
        return false
      }
      return true
    }

    func findClosingParen(from openParen: Int) -> Int? {
      var cursor = openParen + 1
      var depth = 1
      var inString = false
      while cursor < count && depth > 0 {
        let byte = bytes[cursor]
        if inString {
          if byte == UInt8(ascii: "\\") {
            cursor += 2
            continue
          }
          if byte == UInt8(ascii: "\"") {
            inString = false
          }
        } else {
          if byte == UInt8(ascii: "\"") {
            inString = true
          } else if byte == UInt8(ascii: "(") {
            depth += 1
          } else if byte == UInt8(ascii: ")") {
            depth -= 1
            if depth == 0 { return cursor }
          }
        }
        cursor += 1
      }
      return nil
    }

    let undefinedLit = Array("undefined".utf8)
    let nanLit = Array("NaN".utf8)
    let infinityLit = Array("Infinity".utf8)
    let negInfinityLit = Array("-Infinity".utf8)
    let newSetLit = Array("new Set(".utf8)
    let newMapLit = Array("new Map(".utf8)
    let newDateLit = Array("new Date(".utf8)
    let nullBytes = Array("null".utf8)
    let emptyArrayBytes = Array("[]".utf8)
    let emptyObjectBytes = Array("{}".utf8)

    var index = 0
    var inString = false
    while index < count {
      let byte = bytes[index]
      if inString {
        out.append(byte)
        if byte == UInt8(ascii: "\\"), index + 1 < count {
          out.append(bytes[index + 1])
          index += 2
          continue
        }
        if byte == UInt8(ascii: "\"") {
          inString = false
        }
        index += 1
        continue
      }

      if byte == UInt8(ascii: "\"") {
        inString = true
        out.append(byte)
        index += 1
        continue
      }

      if isPrevBoundary(index) {
        if matches(undefinedLit, at: index), isNextBoundary(index + undefinedLit.count) {
          out.append(contentsOf: nullBytes)
          index += undefinedLit.count
          continue
        }
        if matches(nanLit, at: index), isNextBoundary(index + nanLit.count) {
          out.append(contentsOf: nullBytes)
          index += nanLit.count
          continue
        }
        if matches(negInfinityLit, at: index), isNextBoundary(index + negInfinityLit.count) {
          out.append(contentsOf: nullBytes)
          index += negInfinityLit.count
          continue
        }
        if matches(infinityLit, at: index), isNextBoundary(index + infinityLit.count) {
          out.append(contentsOf: nullBytes)
          index += infinityLit.count
          continue
        }
        if matches(newSetLit, at: index),
           let close = findClosingParen(from: index + newSetLit.count - 1) {
          let innerStart = index + newSetLit.count
          let inner = String(decoding: bytes[innerStart..<close], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if inner.hasPrefix("[") && inner.hasSuffix("]") {
            out.append(contentsOf: sanitizeInitialStateJSON(inner).utf8)
          } else {
            out.append(contentsOf: emptyArrayBytes)
          }
          index = close + 1
          continue
        }
        if matches(newMapLit, at: index),
           let close = findClosingParen(from: index + newMapLit.count - 1) {
          out.append(contentsOf: emptyObjectBytes)
          index = close + 1
          continue
        }
        if matches(newDateLit, at: index),
           let close = findClosingParen(from: index + newDateLit.count - 1) {
          out.append(contentsOf: nullBytes)
          index = close + 1
          continue
        }
      }

      out.append(byte)
      index += 1
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func resolveNoteID(
    requested: String?,
    noteRoot: [String: Any]?,
    map: [String: Any]
  ) -> String? {
    if let requested {
      return map[requested] == nil ? nil : requested
    }
    if let current = jsonString(noteRoot?["currentNoteId"]), map[current] != nil {
      return current
    }
    if let first = jsonString(noteRoot?["firstNoteId"]), map[first] != nil {
      return first
    }
    return map.keys.first
  }

  private static func imageURLs(from list: [Any]) -> [URL] {
    var seen = Set<String>()
    var result: [URL] = []
    for item in list {
      guard result.count < maxImages else { break }
      guard let dict = item as? [String: Any] else { continue }
      var candidates: [String] = []
      if let urlDefault = dict["urlDefault"] as? String { candidates.append(urlDefault) }
      if let infoList = dict["infoList"] as? [Any] {
        for info in infoList {
          if let infoDict = info as? [String: Any], let url = infoDict["url"] as? String {
            candidates.append(url)
          }
        }
      }
      for raw in candidates {
        guard let url = acceptedImageURL(raw), seen.insert(url.absoluteString).inserted else {
          continue
        }
        result.append(url)
        break
      }
    }
    return result
  }

  private static func acceptedImageURL(_ raw: String) -> URL? {
    guard var components = URLComponents(string: raw),
          ["http", "https"].contains(components.scheme?.lowercased() ?? "") else { return nil }
    if components.scheme?.lowercased() == "http" {
      guard components.port == nil || components.port == 80 else { return nil }
      components.scheme = "https"
      components.port = nil
    }
    guard let url = components.url,
          url.scheme?.lowercased() == "https",
          url.port == nil || url.port == 443,
          url.user == nil,
          url.password == nil,
          let host = url.host?.lowercased(),
          host == "xhscdn.com" || host.hasSuffix(".xhscdn.com")
            || host == "rednotecdn.com" || host.hasSuffix(".rednotecdn.com")
    else { return nil }
    return url
  }

  private static func tagNames(from list: [Any]) -> [String] {
    var names: [String] = []
    var seen = Set<String>()
    for item in list {
      guard let dict = item as? [String: Any],
            let name = jsonString(dict["name"]),
            seen.insert(name).inserted
      else { continue }
      names.append(name)
    }
    return names
  }

  private static func normalizeTopicMarkers(in desc: String) -> String {
    desc.replacingOccurrences(
      of: #"#([^#\[\]]+)\[话题\]#"#,
      with: "#$1",
      options: .regularExpression
    )
  }

  private static func strippedSiteSuffix(_ title: String) -> String {
    title
      .replacingOccurrences(
        of: #"[_\-—|]\s*(小红书|xiaohongshu|rednote|RED)\s*$"#,
        with: "",
        options: [.regularExpression, .caseInsensitive]
      )
      .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
  }

  private static func acceptedCount(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
    guard trimmed.range(of: countPattern, options: .regularExpression) != nil else { return nil }
    return trimmed
  }

  private static func iso8601UTCMilliseconds(fromMilliseconds ms: Int64) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }

  private static func yamlQuoted(_ value: String) -> String {
    "\"" + value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: " ") + "\""
  }

  private static func jsonString(_ value: Any?) -> String? {
    if let value = value as? String {
      let trimmed = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      return number.stringValue
    }
    return nil
  }

  private static func jsonInt64(_ value: Any?) -> Int64? {
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      return number.int64Value
    }
    if let value = value as? String, let parsed = Int64(value) {
      return parsed
    }
    return nil
  }
}
