import Foundation

/// A local document is the application's domain input.  It is intentionally
/// not the browser's `CaptureEnvelopeV1`: only the socket boundary decodes the
/// latter, then maps it here before persistence or model work begins.
public struct CapturedDocument: Sendable, Equatable {
  public enum Origin: String, Sendable, Equatable {
    case browserCapture = "browser_capture"
    case manualLink = "manual_link"
    case localTranscription = "local_transcription"
    /// 从画面里 OCR 出来的烧录字幕。
    ///
    /// 与 `localTranscription` 并列而不是合并：它们是两条独立的来源，质量特点
    /// 也不同——烧录字幕常常是人工翻译的成品，听写则是机器转的原声。哪条更可信
    /// 因片而异，所以都留着、分层展示，不让后来的覆盖先到的。
    case burnedInSubtitles = "burned_in_subtitles"
    /// 用户在 App 内自建的笔记。它没有来源网页，是唯一允许使用
    /// `CanonicalURL.noteScheme` 的来源——见 `CapturedDocumentValidator`。
    case userNote = "user_note"
    /// 工作台里的稿件。和笔记分开,是因为它们在用户心里是两种东西:
    /// 笔记是随手记的原料,稿件是正在加工的半成品。
    case pieceDraft = "piece_draft"
    /// 已完成的作品。它离开工作台进入输出,是「我做出来的东西」。
    case work = "work"
    /// 从本机导入的素材（语音备忘录、本地文件）。唯一允许使用
    /// `CanonicalURL.localImportScheme` 建条目的来源。
    case localImport = "local_import"
  }

  public let requestID: String
  public let createdAt: String
  public let idempotencyKey: String?
  public let origin: Origin
  public let url: String
  public let title: String?
  public let platform: String
  public let method: String
  public let text: String
  public let characterCount: Int
  public let completeness: String
  public let capturedAt: String
  public let sourceLabel: String
  /// True only when an explicit browser capture reused the current page's
  /// same-origin session. It is local evidence, never a cookie value.
  public let usedCookie: Bool
  /// Optional legacy media metadata carried from V1 or a local source adapter.
  /// V2 browser media stays on the application-layer session descriptor; it
  /// must not enter the repository-facing document. Persistence stores only
  /// local file metadata in `media_assets`, never the remote URL.
  public let media: CaptureMedia?

  public init(
    requestID: String = UUID().uuidString.lowercased(),
    createdAt: String,
    idempotencyKey: String? = nil,
    origin: Origin,
    url: String,
    title: String?,
    platform: String,
    method: String,
    text: String,
    characterCount: Int? = nil,
    completeness: String,
    capturedAt: String,
    sourceLabel: String,
    usedCookie: Bool = false,
    media: CaptureMedia? = nil
  ) {
    self.requestID = requestID
    self.createdAt = createdAt
    self.idempotencyKey = idempotencyKey
    self.origin = origin
    self.url = url
    self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      ? title?.trimmingCharacters(in: .whitespacesAndNewlines)
      : CapturedDocumentTitle.fallback(for: url)
    self.platform = platform
    self.method = method
    self.text = text
    self.characterCount = characterCount ?? text.unicodeScalars.count
    self.completeness = completeness
    self.capturedAt = capturedAt
    self.sourceLabel = sourceLabel
    self.usedCookie = usedCookie
    self.media = media
  }

  public init(wire envelope: CaptureEnvelopeV1) {
    self.init(
      requestID: envelope.requestId,
      createdAt: envelope.createdAt,
      idempotencyKey: envelope.idempotencyKey,
      origin: .browserCapture,
      url: envelope.source.url,
      title: envelope.source.title,
      platform: envelope.source.platform,
      method: envelope.capture.method,
      text: envelope.capture.text,
      characterCount: envelope.capture.characterCount,
      completeness: envelope.capture.completeness,
      capturedAt: envelope.capture.capturedAt,
      sourceLabel: envelope.evidence.sourceLabel,
      usedCookie: envelope.evidence.usedCookie,
      media: envelope.media.map {
        CaptureMedia(
          platform: $0.platform,
          videoURL: $0.videoURL,
          coverURL: $0.coverURL,
          durationSeconds: $0.durationSeconds,
          author: $0.author
        )
      }
    )
  }

  public init(wire envelope: CaptureEnvelopeV2) {
    self.init(
      requestID: envelope.requestId,
      createdAt: envelope.createdAt,
      idempotencyKey: envelope.idempotencyKey,
      origin: .browserCapture,
      url: envelope.source.url,
      title: envelope.source.title,
      platform: envelope.source.platform,
      method: envelope.capture.method,
      text: envelope.capture.text,
      characterCount: envelope.capture.characterCount,
      completeness: envelope.capture.completeness,
      capturedAt: envelope.capture.capturedAt,
      sourceLabel: envelope.evidence.sourceLabel,
      usedCookie: envelope.evidence.usedCookie,
      media: nil
    )
  }
}

/// Domain-side media handoff. Mirrors the optional wire `media` block without
/// becoming a second cross-language truth source.
public struct CaptureMedia: Sendable, Equatable {
  public let platform: String
  public let videoURL: String
  /// 只有画面的流（B 站 DASH）配套的音轨地址。下载时两条一起取，在本机合成。
  public let companionAudioURL: String?
  public let coverURL: String?
  public let durationSeconds: Double?
  public let author: String?
  /// 同一条视频的较低档直链，按码率从高到低。
  /// 主地址因为超过当前下载上限失败时按这个顺序改试；网络或权限错误不会用它。
  public let fallbackVideoURLs: [String]
  /// 是否为 HLS（`.m3u8`）在线流：桌面端下载时走 `ffmpeg` 无损转封装成 MP4。
  public let isHLS: Bool

  public init(
    platform: String,
    videoURL: String,
    companionAudioURL: String? = nil,
    coverURL: String? = nil,
    durationSeconds: Double? = nil,
    author: String? = nil,
    fallbackVideoURLs: [String] = [],
    isHLS: Bool = false
  ) {
    self.platform = platform
    self.videoURL = videoURL
    self.companionAudioURL = companionAudioURL
    self.coverURL = coverURL
    self.durationSeconds = durationSeconds
    self.author = author
    self.fallbackVideoURLs = fallbackVideoURLs
    self.isHLS = isHLS
  }
}

/// Stable local title helpers. Applied at the document boundary so list,
/// detail, generation and export agree without UI-only special cases.
///
/// Product rule: titles are the original page title only — never a URL, path
/// fragment, or generated summary. Missing titles display as `无标题`.
public enum CapturedDocumentTitle {
  public static let missing = "无标题"

  /// 抓取或标题生成拿不到标题时，会把「无法确定标题」这类整句当标题写进库里。
  /// 它和空标题一样是占位，不是内容：显示时按「没有标题」处理，交给
  /// `CapturedContentNaming` 用作者、日期或正文首行派生一个能认人的说法。
  /// 只在显示层判定，不改存储、不迁移数据（AGENTS.md：不能手工 UPDATE）。
  public static let indeterminatePhrases: Set<String> = [
    "无法确定标题",
  ]

  /// 存储的标题是不是「拿不到标题」的整句占位。
  public static func isIndeterminate(_ title: String?) -> Bool {
    let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return !trimmed.isEmpty && indeterminatePhrases.contains(trimmed)
  }

  /// Stored when capture did not supply a usable page title.
  public static func fallback(for rawURL: String) -> String {
    _ = rawURL
    return missing
  }

  /// List / detail / export display. Maps empty values, the legacy
  /// `host · /path` fallback shape and the indeterminate-phrase placeholder
  /// to `无标题` so old rows stop looking like links or error sentences.
  public static func display(_ title: String?, for rawURL: String = "") -> String {
    let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty { return missing }
    if isIndeterminate(trimmed) { return missing }
    if isLegacyURLShapedTitle(trimmed, rawURL: rawURL) { return missing }
    return lessonTitle(trimmed)
  }

  /// `Lesson · Course · Claude Academy` 只留课时名。
  public static func lessonTitle(_ title: String) -> String {
    let parts = title.split(separator: "·", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    if parts.count >= 3 { return parts[0] }
    if parts.count == 2, parts[1].localizedCaseInsensitiveContains("Academy") {
      return parts[0]
    }
    return title
  }

  public static func courseTitle(_ title: String?, url rawURL: String) -> String? {
    if let title {
      let parts = title.split(separator: "·", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      if parts.count >= 3 { return parts[1] }
    }
    guard let url = URL(string: rawURL) else { return nil }
    let segments = url.path.split(separator: "/").map(String.init)
    if segments.count >= 2, segments[0].lowercased() == "courses" {
      return segments[1].replacingOccurrences(of: "-", with: " ")
    }
    if segments.first?.lowercased() == "tutorials" { return "教程" }
    return nil
  }

  /// Old builds stored `example.com · /long/path` when the page title was empty.
  public static func isLegacyURLShapedTitle(_ title: String, rawURL: String = "") -> Bool {
    if title.contains(" · /") { return true }
    if title == missing { return false }
    guard let host = URLComponents(string: rawURL)?.host?.lowercased(), !host.isEmpty else {
      return false
    }
    // Exact host-only legacy fallback (root path).
    return title.lowercased() == host
  }
}

public enum CapturedDocumentValidationError: Error, Sendable, Equatable {
  case invalidURL, emptyContent, contentTooLarge, countMismatch, invalidTimestamp
}

public enum CapturedDocumentValidator {
  public static func validate(_ document: CapturedDocument) throws {
    guard !document.requestID.isEmpty else { throw CapturedDocumentValidationError.invalidURL }
    // 笔记没有来源网页，用独立 scheme；**只有 `userNote` 能这么做**。
    //
    // 这道 guard 是抓取内容的安全边界：浏览器扩展或任何其它来源若能用非 http(s)
    // 的 URL 进来，就等于绕过了这里的全部限制。所以放宽必须绑定到具体 origin，
    // 而不是放宽 scheme 白名单本身。
    switch document.origin {
    case .userNote:
      guard (try? CanonicalURL(document.url))?.isNote == true else {
        throw CapturedDocumentValidationError.invalidURL
      }
    case .pieceDraft:
      // 稿件只能用稿件的 scheme。逐个 origin 各配各的,而不是合并成
      // 「本机内容随便用哪个 local scheme」——否则一条笔记可以伪装成稿件,
      // 反过来也一样,两个模块的隔离就成了摆设。
      guard (try? CanonicalURL(document.url))?.isDraft == true else {
        throw CapturedDocumentValidationError.invalidURL
      }
    case .work:
      guard (try? CanonicalURL(document.url))?.isWork == true else {
        throw CapturedDocumentValidationError.invalidURL
      }
    case .localImport:
      guard (try? CanonicalURL(document.url))?.isLocalImport == true else {
        throw CapturedDocumentValidationError.invalidURL
      }
    default:
      // 本机导入的录音/视频转写后，转写稿挂回同一条目，URL 就是导入时的本机地址。
      // 只放行「派生稿」这两种 origin，浏览器与手动链接仍然只认 http(s)。
      if document.origin == .localTranscription || document.origin == .burnedInSubtitles,
         (try? CanonicalURL(document.url))?.isLocalImport == true {
        break
      }
      guard URL(string: document.url) != nil,
            ["http", "https"].contains(URL(string: document.url)?.scheme?.lowercased())
      else { throw CapturedDocumentValidationError.invalidURL }
    }
    let count = document.text.unicodeScalars.count
    guard count > 0 else { throw CapturedDocumentValidationError.emptyContent }
    guard count <= CaptureValidator.maxTextScalars else { throw CapturedDocumentValidationError.contentTooLarge }
    guard count == document.characterCount else { throw CapturedDocumentValidationError.countMismatch }
    guard validTimestamp(document.createdAt), validTimestamp(document.capturedAt) else {
      throw CapturedDocumentValidationError.invalidTimestamp
    }
  }

  private static func validTimestamp(_ value: String) -> Bool {
    let standard = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions.insert(.withFractionalSeconds)
    return standard.date(from: value) != nil || fractional.date(from: value) != nil
  }
}
