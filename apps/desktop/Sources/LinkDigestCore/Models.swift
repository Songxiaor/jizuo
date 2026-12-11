import Foundation

public enum CaptureRequestedAction: String, Codable, Sendable, Equatable {
  case save, summarize, translate
}

public struct CaptureEnvelopeV1: Codable, Sendable, Equatable {
  public let version: Int
  public let requestId: String
  public let createdAt: String
  public let idempotencyKey: String?
  public let requestedAction: CaptureRequestedAction?
  public let source: Source
  public let capture: Capture
  public let evidence: Evidence
  /// Optional legacy video media block. Browser `videoURL` values remain
  /// process-only and are downloaded only after explicit user save.
  public let media: Media?
  public init(
    version: Int,
    requestId: String,
    createdAt: String,
    idempotencyKey: String? = nil,
    requestedAction: CaptureRequestedAction? = nil,
    source: Source,
    capture: Capture,
    evidence: Evidence,
    media: Media? = nil
  ) {
    self.version = version
    self.requestId = requestId
    self.createdAt = createdAt
    self.idempotencyKey = idempotencyKey
    self.requestedAction = requestedAction
    self.source = source
    self.capture = capture
    self.evidence = evidence
    self.media = media
  }
  public struct Source: Codable, Sendable, Equatable {
    public let kind: String
    public let url: String
    public let title: String?
    public let platform: String
    /// Browser-observed page declaration. The App still validates the URL,
    /// redirect chain and image bytes before it enters the local favicon cache.
    public let faviconURL: String?

    public init(
      kind: String,
      url: String,
      title: String?,
      platform: String,
      faviconURL: String? = nil
    ) {
      self.kind = kind
      self.url = url
      self.title = title
      self.platform = platform
      self.faviconURL = faviconURL
    }
  }
  public struct Capture: Codable, Sendable, Equatable { public let method: String; public let text: String; public let characterCount: Int; public let completeness: String; public let capturedAt: String; public init(method: String, text: String, characterCount: Int, completeness: String, capturedAt: String) { self.method = method; self.text = text; self.characterCount = characterCount; self.completeness = completeness; self.capturedAt = capturedAt } }
  public struct Evidence: Codable, Sendable, Equatable { public let sourceLabel: String; public let usedCookie: Bool; public init(sourceLabel: String, usedCookie: Bool) { self.sourceLabel = sourceLabel; self.usedCookie = usedCookie } }
  public struct Media: Codable, Sendable, Equatable {
    public let platform: String
    public let videoURL: String
    public let coverURL: String?
    public let durationSeconds: Double?
    public let author: String?
    public init(
      platform: String,
      videoURL: String,
      coverURL: String? = nil,
      durationSeconds: Double? = nil,
      author: String? = nil
    ) {
      self.platform = platform
      self.videoURL = videoURL
      self.coverURL = coverURL
      self.durationSeconds = durationSeconds
      self.author = author
    }
  }
}

public enum MediaKind: String, Codable, Sendable, Equatable {
  case directFile, hls, embed, browserSessionOnly, unsupported
}

public enum TranscriptionCapability: String, Codable, Sendable, Equatable {
  case supported, conditional, unavailable
}

public enum MediaFailureReason: String, Codable, Sendable, Equatable {
  case blobOrMSE = "blob_or_mse"
  case multipleCandidates = "multiple_candidates"
  case videoNotLoaded = "video_not_loaded"
  case noTransferableSource = "no_transferable_source"
  case drmOrEncrypted = "drm_or_encrypted"
  case browserSessionRequired = "browser_session_required"
  case unsupportedMediaType = "unsupported_media_type"
  case unknown
}

public enum MediaSelectionReason: String, Codable, Sendable, Equatable {
  case singleCandidate, playing, recentInteraction, largestVisibleArea, nearestViewportCenter, ambiguous
}

public enum MediaPlaybackState: String, Codable, Sendable, Equatable {
  case playing, paused, ended, notLoaded, unknown
}

public struct MediaDescriptor: Codable, Sendable, Equatable {
  public let kind: MediaKind
  public let pageURL: String
  public let canonicalURL: String
  public let platform: String
  public let ephemeralPlaybackURL: String?
  /// 画面与声音分成两条流的来源（B 站 DASH）：`ephemeralPlaybackURL` 是画面，
  /// 这一条是配套音轨，下载后在本机合成一个带声音的文件。与主地址同一有效期。
  public let companionAudioURL: String?
  public let mimeType: String?
  public let posterURL: String?
  public let durationSeconds: Double?
  public let author: String?
  public let expiresAt: String?
  public let transcriptionCapability: TranscriptionCapability
  public let failureReason: MediaFailureReason?
  public let candidateCount: Int?
  public let selectionReason: MediaSelectionReason?
  public let playbackState: MediaPlaybackState?
  /// 同一条视频的较低档直链，按码率从高到低。只活在本次进程里，下载超限时才用。
  /// 扩展契约不带这个字段，缺省解码为 nil；和播放地址一样不进持久指纹。
  public let fallbackVideoURLs: [String]?

  public init(
    kind: MediaKind,
    pageURL: String,
    canonicalURL: String,
    platform: String,
    ephemeralPlaybackURL: String? = nil,
    companionAudioURL: String? = nil,
    mimeType: String? = nil,
    posterURL: String? = nil,
    durationSeconds: Double? = nil,
    author: String? = nil,
    expiresAt: String? = nil,
    transcriptionCapability: TranscriptionCapability,
    failureReason: MediaFailureReason? = nil,
    candidateCount: Int? = nil,
    selectionReason: MediaSelectionReason? = nil,
    playbackState: MediaPlaybackState? = nil,
    fallbackVideoURLs: [String]? = nil
  ) {
    self.kind = kind
    self.pageURL = pageURL
    self.canonicalURL = canonicalURL
    self.platform = platform
    self.ephemeralPlaybackURL = ephemeralPlaybackURL
    self.companionAudioURL = companionAudioURL
    self.mimeType = mimeType
    self.posterURL = posterURL
    self.durationSeconds = durationSeconds
    self.author = author
    self.expiresAt = expiresAt
    self.transcriptionCapability = transcriptionCapability
    self.failureReason = failureReason
    self.candidateCount = candidateCount
    self.selectionReason = selectionReason
    self.playbackState = playbackState
    self.fallbackVideoURLs = fallbackVideoURLs
  }
}

public struct CaptureEnvelopeV2: Codable, Sendable, Equatable {
  public let version: Int
  public let requestId: String
  public let createdAt: String
  public let idempotencyKey: String?
  public let requestedAction: CaptureRequestedAction?
  public let source: CaptureEnvelopeV1.Source
  public let capture: CaptureEnvelopeV1.Capture
  public let evidence: CaptureEnvelopeV1.Evidence
  public let media: MediaDescriptor

  public init(
    version: Int = 2,
    requestId: String,
    createdAt: String,
    idempotencyKey: String? = nil,
    requestedAction: CaptureRequestedAction? = nil,
    source: CaptureEnvelopeV1.Source,
    capture: CaptureEnvelopeV1.Capture,
    evidence: CaptureEnvelopeV1.Evidence,
    media: MediaDescriptor
  ) {
    self.version = version
    self.requestId = requestId
    self.createdAt = createdAt
    self.idempotencyKey = idempotencyKey
    self.requestedAction = requestedAction
    self.source = source
    self.capture = capture
    self.evidence = evidence
    self.media = media
  }
}

public enum CaptureWireEnvelope: Sendable, Equatable {
  case v1(CaptureEnvelopeV1)
  case v2(CaptureEnvelopeV2)

  public var requestId: String {
    switch self { case let .v1(value): value.requestId; case let .v2(value): value.requestId }
  }
  public var characterCount: Int {
    switch self { case let .v1(value): value.capture.characterCount; case let .v2(value): value.capture.characterCount }
  }

  public static func decode(_ data: Data) throws -> CaptureWireEnvelope {
    try decode(data, schemaLocator: nil)
  }

  static func decode(
    _ data: Data,
    schemaLocator: CaptureWireContractSchema.ResourceLocator?
  ) throws -> CaptureWireEnvelope {
    guard
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let version = (object["version"] as? NSNumber)?.intValue
    else { throw CaptureValidationError.CAPTURE_SCHEMA_INVALID }
    switch version {
    case 1:
      return .v1(try CaptureValidator.decode(data, schemaLocator: schemaLocator))
    case 2:
      guard object["media"] != nil else {
        // V2 envelope arrived without the media discriminator. Two valid cases:
        //   (a) the field is genuinely absent — fall back to a V1 decode so
        //       the page text is not lost (frozen pre-V2 probe behaviour).
        //   (b) the field exists but its value is a JSON null, which
        //       JSONSerialization surfaces as NSNull — same fallback applies.
        // We rewrite the top-level version to 1 so the V1 validator's strict
        // `version == 1` guard accepts the downgraded payload.
        if let downgraded = rewriteVersionToV1(data),
           let v1 = try? CaptureValidator.decode(downgraded, schemaLocator: schemaLocator) {
          return .v1(v1)
        }
        throw CaptureValidationError.PROTOCOL_VERSION_UNSUPPORTED
      }
      // Try strict V2 decode. If the V2 envelope is malformed in any way
      // (missing field, wrong kind, URL scheme not allowed, schema
      // mismatch, etc.), fall back to V1 so the user can still see the
      // captured text. The media block is silently dropped — better to
      // lose the video than to fail the entire capture. We catch *any*
      // error here because the V2 validator can throw both
      // CaptureValidationError and JSONSchemaValidationError; the latter
      // is a private type the outer switch does not know about.
      do {
        return .v2(try CaptureEnvelopeV2Validator.decode(data, schemaLocator: schemaLocator))
      } catch {
        if let downgraded = rewriteVersionToV1(data),
           let v1 = try? CaptureValidator.decode(downgraded, schemaLocator: schemaLocator) {
          return .v1(v1)
        }
        throw CaptureValidationError.CAPTURE_SCHEMA_INVALID
      }
    default:
      // 比本机新的 envelope（version ≥ 3）。
      //
      // 原来这里直接拒绝：只要扩展先于 App 升级，用户就会收到「版本不兼容」，
      // 哪怕那一版只是多了几个可选字段、正文和媒体块一个字都没变。契约本来就是
      // 向前兼容的（V1/V2 的校验都接受未知的可选字段），所以先尽力按已知形状降级，
      // 真的对不上再报 PROTOCOL_VERSION_UNSUPPORTED——那时用户看到的升级提示才是
      // 真需要升级。
      //
      // 顺序与 V2 一致：带 media 的先试 V2，再退 V1；不带 media 的直接退 V1。
      if object["media"] != nil,
         let downgraded = rewriteVersion(data, to: 2),
         let v2 = try? CaptureEnvelopeV2Validator.decode(downgraded, schemaLocator: schemaLocator) {
        return .v2(v2)
      }
      if let downgraded = rewriteVersionToV1(data),
         let v1 = try? CaptureValidator.decode(downgraded, schemaLocator: schemaLocator) {
        return .v1(v1)
      }
      throw CaptureValidationError.PROTOCOL_VERSION_UNSUPPORTED
    }
  }

  /// 只改顶层 `version`，其余原样保留（media 块留在原地）。
  private static func rewriteVersion(_ data: Data, to version: Int) -> Data? {
    guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    object["version"] = NSNumber(value: version)
    return try? JSONSerialization.data(withJSONObject: object, options: [])
  }

  /// 把顶层 `version` 改成 1，**并丢掉 media 块**，其余原样保留。
  ///
  /// 丢 media 是这条回退路径的全部意义：调用方的注释一直写着「The media block is
  /// silently dropped — better to lose the video than to fail the entire capture」，
  /// 但这个函数原来只改 version、把 V2 形状的 media 留在原地。V1 的
  /// `media.videoURL` 是非可选 String，而 V2 的 media 形状不同，于是 V1 解码必然
  /// 失败——整条回退是死代码，catch 分支永远只能抛 CAPTURE_SCHEMA_INVALID。
  ///
  /// 用户看到的后果：author 超长、时长越界、pageURL scheme 不合法这类**只影响
  /// 媒体块**的问题，会让整条抓取被拒，连完好的正文一起丢掉。
  ///
  /// 注意 V1 仍然要求 `evidence.usedCookie == false`。带 Cookie 的抓取降不到 V1
  /// 是语义正确的——V1 这个字段的含义就是「没用登录态」，不该被绕过。
  private static func rewriteVersionToV1(_ data: Data) -> Data? {
    guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    object["version"] = NSNumber(value: 1)
    object.removeValue(forKey: "media")
    return try? JSONSerialization.data(withJSONObject: object, options: [])
  }
}

public enum CaptureEnvelopeV2Validator {
  public static func validate(_ value: CaptureEnvelopeV2) throws {
    try validate(value, schemaLocator: nil)
  }
  static func validate(
    _ value: CaptureEnvelopeV2,
    schemaLocator: CaptureWireContractSchema.ResourceLocator?
  ) throws {
    _ = try decode(try JSONEncoder().encode(value), schemaLocator: schemaLocator)
  }
  public static func decode(_ data: Data) throws -> CaptureEnvelopeV2 {
    try decode(data, schemaLocator: nil)
  }
  static func decode(
    _ data: Data,
    schemaLocator: CaptureWireContractSchema.ResourceLocator?
  ) throws -> CaptureEnvelopeV2 {
    do {
      let raw = try JSONSerialization.jsonObject(with: data)
      let value = try JSONDecoder().decode(CaptureEnvelopeV2.self, from: data)
      guard value.version == 2 else { throw CaptureValidationError.PROTOCOL_VERSION_UNSUPPORTED }
      guard let sourceURL = URL(string: value.source.url), ["http", "https"].contains(sourceURL.scheme?.lowercased()) else {
        throw CaptureValidationError.CAPTURE_URL_UNSUPPORTED
      }
      let count = value.capture.text.unicodeScalars.count
      guard count > 0 else { throw CaptureValidationError.CAPTURE_CONTENT_EMPTY }
      guard count <= CaptureValidator.maxTextScalars else { throw CaptureValidationError.CAPTURE_PAYLOAD_TOO_LARGE }
      guard count == value.capture.characterCount else { throw CaptureValidationError.CAPTURE_COUNT_MISMATCH }
      try CaptureWireContractSchema.validator(version: 2, locator: schemaLocator).validate(raw)
      return value
    } catch let error as CaptureValidationError {
      throw error
    } catch {
      throw CaptureValidationError.CAPTURE_SCHEMA_INVALID
    }
  }
}

public struct AppError: Codable, Sendable, Equatable { public let version: Int; public let requestId: String; public let createdAt: String; public let category: String; public let code: String; public let retryable: Bool; public let action: String; public let safeDetail: String?; public init(version: Int, requestId: String, createdAt: String, category: String, code: String, retryable: Bool, action: String, safeDetail: String?) { self.version = version; self.requestId = requestId; self.createdAt = createdAt; self.category = category; self.code = code; self.retryable = retryable; self.action = action; self.safeDetail = safeDetail } }
public enum NativeResponse: Codable, Sendable, Equatable {
  case taskAccepted(version: Int, requestId: String, characterCount: Int)
  /// 收藏夹同步：受理了一批推文 id，逐条抓取在 App 的队列里进行。
  case bookmarksAccepted(version: Int, requestId: String, queuedCount: Int, skippedCount: Int)
  /// 勾选前查重：本地历史里已有的推文 id（与请求同序子集）。
  case bookmarksLookup(version: Int, requestId: String, existingIDs: [String])
  /// 主页候选已收下，待选择页展示。不表示窗口已可见，也不表示已入库。
  case profileCandidatesPresented(version: Int, requestId: String, acceptedCount: Int)
  /// 打开 App：成功时带上 Host 支持的协议版本，扩展用它判断要不要提示升级。
  case openAppAccepted(version: Int, requestId: String, supportedVersions: [Int])
  /// 直播录制已受理：App 已在后台起 ffmpeg。`recordingID` 用于在录制列表里对号。
  case liveRecordingAccepted(version: Int, requestId: String, recordingID: String)
  /// 抓取偏好：扩展据此决定评论读几条（10–100）。
  /// `commentLimits` 按平台单独设（0 = 不抓），`autoSaveComments` 为真时不弹勾选、直接存前几条。
  /// 两者是 v1 上新增的可选字段：旧扩展不认识也不影响。
  case capturePreferences(version: Int, requestId: String, commentLimit: Int, commentLimits: [String: Int] = [:], autoSaveComments: Bool = false, autoSteps: [String]? = nil)
  /// 这一页存过没有、各道工序做到哪了（`PageStatusRequest`）。只读，不算送达。
  case pageStatus(version: Int, requestId: String, status: PageStatusPayload)
  /// 浏览器代抓：这个地址有没有待抓任务。jobID 为空表示没有。
  case browserCaptureJob(version: Int, requestId: String, jobID: String?)
  case error(AppError)

  enum CodingKeys: String, CodingKey {
    case kind, version, requestId, characterCount, queuedCount, skippedCount, existingIDs, acceptedCount, supportedVersions, recordingID, commentLimit, commentLimits, autoSaveComments, autoSteps, status, jobID, error
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "taskAccepted":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      self = .taskAccepted(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        characterCount: try c.decode(Int.self, forKey: .characterCount)
      )
    case "bookmarksAccepted":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      self = .bookmarksAccepted(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        queuedCount: try c.decode(Int.self, forKey: .queuedCount),
        skippedCount: try c.decode(Int.self, forKey: .skippedCount)
      )
    case "bookmarksLookup":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      self = .bookmarksLookup(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        existingIDs: try c.decode([String].self, forKey: .existingIDs)
      )
    case "profileCandidatesPresented":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      let acceptedCount = try c.decode(Int.self, forKey: .acceptedCount)
      guard (1...XProfileCandidatesRequest.maximumItems).contains(acceptedCount) else {
        throw DecodingError.dataCorruptedError(forKey: .acceptedCount, in: c, debugDescription: "acceptedCount out of range")
      }
      self = .profileCandidatesPresented(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        acceptedCount: acceptedCount
      )
    case "openAppAccepted":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      let supported = try c.decode([Int].self, forKey: .supportedVersions)
      guard !supported.isEmpty, supported.allSatisfy({ $0 >= 1 }) else {
        throw DecodingError.dataCorruptedError(forKey: .supportedVersions, in: c, debugDescription: "supportedVersions must be a non-empty list of positive integers")
      }
      self = .openAppAccepted(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        supportedVersions: supported
      )
    case "liveRecordingAccepted":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      let recordingID = try c.decode(String.self, forKey: .recordingID)
      guard !recordingID.isEmpty, recordingID.count <= 64 else {
        throw DecodingError.dataCorruptedError(forKey: .recordingID, in: c, debugDescription: "recordingID out of range")
      }
      self = .liveRecordingAccepted(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        recordingID: recordingID
      )
    case "capturePreferences":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      self = .capturePreferences(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        commentLimit: try c.decode(Int.self, forKey: .commentLimit),
        commentLimits: try c.decodeIfPresent([String: Int].self, forKey: .commentLimits) ?? [:],
        autoSaveComments: try c.decodeIfPresent(Bool.self, forKey: .autoSaveComments) ?? false,
        autoSteps: try c.decodeIfPresent([String].self, forKey: .autoSteps)
      )
    case "pageStatus":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      self = .pageStatus(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        status: try c.decode(PageStatusPayload.self, forKey: .status)
      )
    case "browserCaptureJob":
      let version = try c.decode(Int.self, forKey: .version)
      guard version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported NativeResponse version")
      }
      let jobID = try c.decodeIfPresent(String.self, forKey: .jobID)
      if let jobID { guard !jobID.isEmpty, jobID.count <= 64 else {
        throw DecodingError.dataCorruptedError(forKey: .jobID, in: c, debugDescription: "jobID out of range")
      } }
      self = .browserCaptureJob(
        version: version,
        requestId: try c.decode(String.self, forKey: .requestId),
        jobID: jobID
      )
    case "error":
      let error = try c.decode(AppError.self, forKey: .error)
      guard error.version == 1 else {
        throw DecodingError.dataCorruptedError(forKey: .error, in: c, debugDescription: "Unsupported AppError version")
      }
      self = .error(error)
    default:
      throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown NativeResponse kind")
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case let .taskAccepted(v, r, n):
      try c.encode("taskAccepted", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(n, forKey: .characterCount)
    case let .bookmarksAccepted(v, r, queued, skipped):
      try c.encode("bookmarksAccepted", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId)
      try c.encode(queued, forKey: .queuedCount); try c.encode(skipped, forKey: .skippedCount)
    case let .bookmarksLookup(v, r, existing):
      try c.encode("bookmarksLookup", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(existing, forKey: .existingIDs)
    case let .profileCandidatesPresented(v, r, accepted):
      try c.encode("profileCandidatesPresented", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(accepted, forKey: .acceptedCount)
    case let .openAppAccepted(v, r, supported):
      try c.encode("openAppAccepted", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(supported, forKey: .supportedVersions)
    case let .liveRecordingAccepted(v, r, recordingID):
      try c.encode("liveRecordingAccepted", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(recordingID, forKey: .recordingID)
    case let .capturePreferences(v, r, limit, limits, autoSave, autoSteps):
      try c.encode("capturePreferences", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(limit, forKey: .commentLimit)
      if !limits.isEmpty { try c.encode(limits, forKey: .commentLimits) }
      if autoSave { try c.encode(autoSave, forKey: .autoSaveComments) }
      if let autoSteps { try c.encode(autoSteps, forKey: .autoSteps) }
    case let .pageStatus(v, r, status):
      try c.encode("pageStatus", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId); try c.encode(status, forKey: .status)
    case let .browserCaptureJob(v, r, jobID):
      try c.encode("browserCaptureJob", forKey: .kind); try c.encode(v, forKey: .version)
      try c.encode(r, forKey: .requestId)
      if let jobID { try c.encode(jobID, forKey: .jobID) }
    case let .error(e):
      try c.encode("error", forKey: .kind); try c.encode(e, forKey: .error)
    }
  }

  /// Host 用它决定要不要记下「这个浏览器刚把内容送到 App」。
  /// `profileCandidatesPresented` 算送达：候选已进 App 内存，不是探测、也不是虚构在线。
  public var isSuccessfulBrowserDelivery: Bool {
    switch self {
    case .taskAccepted, .bookmarksAccepted, .bookmarksLookup, .profileCandidatesPresented, .liveRecordingAccepted:
      return true
    // 代抓任务的查询回包只说明「有没有活」，不代表任何内容进过 App。
    case .openAppAccepted, .capturePreferences, .pageStatus, .browserCaptureJob, .error:
      return false
    }
  }

  /// 任意一次非报错的扩展通信成功（含点开扩展弹窗查状态/读偏好/存内容/发起录制）。
  /// 用来证明浏览器里确实加载了汲作扩展且双向通信通畅，与 `isSuccessfulBrowserDelivery` 独立，
  /// 不把「点开弹窗」冒充成「收到了内容」。
  public var isSuccessfulBrowserContact: Bool {
    switch self {
    case .error: false
    default: true
    }
  }
}

public enum CaptureValidationError: String, Error, Codable, Sendable { case PROTOCOL_VERSION_UNSUPPORTED, CAPTURE_URL_UNSUPPORTED, CAPTURE_COUNT_MISMATCH, CAPTURE_CONTENT_EMPTY, CAPTURE_PAYLOAD_TOO_LARGE, CAPTURE_SCHEMA_INVALID }

/// 解码失败时仍尽量取出报文里的 requestId，避免把真实请求塌缩成 "app-receiver"。
public enum NativeRequestIdentity {
  public static func requestId(from data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let id = object["requestId"] as? String,
          !id.isEmpty, id.count <= 128
    else { return nil }
    return id
  }
}
public enum CaptureValidator {
  public static let maxTextScalars = 2_000_000
  public static func validate(_ value: CaptureEnvelopeV1) throws {
    try validate(value, schemaLocator: nil)
  }
  static func validate(
    _ value: CaptureEnvelopeV1,
    schemaLocator: CaptureWireContractSchema.ResourceLocator?
  ) throws {
    let data = try JSONEncoder().encode(value)
    _ = try decode(data, schemaLocator: schemaLocator)
  }
  public static func decode(_ data: Data) throws -> CaptureEnvelopeV1 {
    try decode(data, schemaLocator: nil)
  }
  static func decode(
    _ data: Data,
    schemaLocator: CaptureWireContractSchema.ResourceLocator?
  ) throws -> CaptureEnvelopeV1 {
    do {
      let raw = try JSONSerialization.jsonObject(with: data)
      let value = try JSONDecoder().decode(CaptureEnvelopeV1.self, from: data)
      try validateSemanticRules(value)
      try CaptureWireContractSchema.validator(locator: schemaLocator).validate(raw)
      return value
    } catch let error as CaptureValidationError {
      throw error
    } catch {
      throw CaptureValidationError.CAPTURE_SCHEMA_INVALID
    }
  }
  private static func validateSemanticRules(_ value: CaptureEnvelopeV1) throws { guard value.version == 1 else { throw CaptureValidationError.PROTOCOL_VERSION_UNSUPPORTED }; guard let url = URL(string: value.source.url), ["http", "https"].contains(url.scheme?.lowercased()) else { throw CaptureValidationError.CAPTURE_URL_UNSUPPORTED }; let count = value.capture.text.unicodeScalars.count; guard count > 0 else { throw CaptureValidationError.CAPTURE_CONTENT_EMPTY }; guard count <= maxTextScalars else { throw CaptureValidationError.CAPTURE_PAYLOAD_TOO_LARGE }; guard value.capture.characterCount == count else { throw CaptureValidationError.CAPTURE_COUNT_MISMATCH } }
}

public actor CaptureInbox {
  private var seen = Set<String>()

  public init() {}

  public func accept(_ value: CaptureEnvelopeV1) -> Bool {
    seen.insert(value.idempotencyKey ?? value.requestId).inserted
  }

  public var acceptedCount: Int { seen.count }
}

public struct FixtureManifest: Codable { public let schema: String; public let fixtures: [Fixture]; public struct Fixture: Codable { public let name: String; public let file: String; public let schema: String?; public let expect: String; public let errorCode: String?; public let mutation: Mutation? }; public struct Mutation: Codable { public let field: String; public let repeatCount: Int?; public let unit: String; enum CodingKeys: String, CodingKey { case field, repeatCount = "repeat", unit } } }
