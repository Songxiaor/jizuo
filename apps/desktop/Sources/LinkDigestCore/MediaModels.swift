import Foundation

/// Durable media row for a captured task. Files live under
/// `Application Support/LinkDigest/Media/` and are named by content SHA-256.
public struct MediaAsset: Codable, Sendable, Equatable {
  public let id: String
  public let taskID: TaskID
  public let snapshotID: ContentSnapshotID?
  public let relativePath: String
  /// Security-scoped bookmark for a user-selected file. NULL means the legacy
  /// Application Support media root. It is repository-only and never exported.
  public let fileBookmark: Data?
  public let contentSHA256: String
  public let byteSize: Int64
  public let durationSeconds: Double?
  public let platform: String
  public let author: String?
  public let transcriptionStatus: TranscriptionStatus
  public let createdAtMilliseconds: Int64

  public init(
    id: String = UUID().uuidString.lowercased(),
    taskID: TaskID,
    snapshotID: ContentSnapshotID? = nil,
    relativePath: String,
    fileBookmark: Data? = nil,
    contentSHA256: String,
    byteSize: Int64,
    durationSeconds: Double? = nil,
    platform: String,
    author: String? = nil,
    transcriptionStatus: TranscriptionStatus = .none,
    createdAtMilliseconds: Int64
  ) {
    self.id = id
    self.taskID = taskID
    self.snapshotID = snapshotID
    self.relativePath = relativePath
    self.fileBookmark = fileBookmark
    self.contentSHA256 = contentSHA256
    self.byteSize = byteSize
    self.durationSeconds = durationSeconds
    self.platform = platform
    self.author = author
    self.transcriptionStatus = transcriptionStatus
    self.createdAtMilliseconds = createdAtMilliseconds
  }
}

public enum TranscriptionStatus: String, Codable, Sendable, Equatable, CaseIterable {
  case none
  case pending
  case running
  case completed
  case failed
}

/// Durable ownership for one transcription request. SQLite allocates the
/// strictly increasing generation; wall-clock time is deliberately not part of
/// ordering or ownership.
public struct TranscriptionAttemptToken: Codable, Sendable, Equatable, Hashable {
  public let id: String
  public let mediaID: String
  public let generation: Int64

  public init(
    id: String = UUID().uuidString.lowercased(),
    mediaID: String,
    generation: Int64
  ) {
    self.id = id
    self.mediaID = mediaID
    self.generation = generation
  }
}

/// Non-terminal mutations allowed after SQLite has assigned an owner.
/// `pending` belongs exclusively to `beginMediaTranscription`; `completed`
/// belongs exclusively to the atomic completion transaction.
public enum TranscriptionStatusMutation: String, Sendable, Equatable, CaseIterable {
  case running
  case none
  case failed
}

public enum TranscriptionStatusUpdateResult: Sendable, Equatable {
  case applied
  case stale
}

public enum CompleteMediaTranscriptionResult: Sendable, Equatable {
  case accepted(AcceptCaptureResult)
  case replay(AcceptCaptureResult)
  case stale
}

/// Minimal, non-sensitive completion facts. Source and engine are bounded
/// factual identifiers rather than a closed Apple-only enum; provider/model
/// remain nullable so the schema does not need rewriting for another local or
/// remote engine. SpeechAnalyzer exposes a locale asset, not a marketing model.
public struct TranscriptionCompletionEvidence: Codable, Sendable, Equatable {
  public let id: String
  public let source: String
  public let engine: String
  public let provider: String?
  public let model: String?
  public let localeIdentifier: String?
  public let language: String?
  public let completedAtMilliseconds: Int64

  public init(
    id: String = UUID().uuidString.lowercased(),
    source: String,
    engine: String,
    provider: String? = nil,
    model: String? = nil,
    localeIdentifier: String? = nil,
    language: String? = nil,
    completedAtMilliseconds: Int64
  ) {
    self.id = id
    self.source = source
    self.engine = engine
    self.provider = provider
    self.model = model
    self.localeIdentifier = localeIdentifier
    self.language = language
    self.completedAtMilliseconds = completedAtMilliseconds
  }

  public static func appleSpeechAnalyzer(
    localeIdentifier: String,
    language: String,
    completedAtMilliseconds: Int64
  ) -> Self {
    .init(
      source: "on_device",
      engine: "apple_speech_analyzer",
      provider: "apple",
      model: nil,
      localeIdentifier: localeIdentifier,
      language: language,
      completedAtMilliseconds: completedAtMilliseconds
    )
  }

  public static func onlineSpeechToText(
    provider: String,
    model: String,
    language: String?,
    completedAtMilliseconds: Int64
  ) -> Self {
    .init(
      source: "cloud",
      engine: "openai_compatible_audio_transcriptions",
      provider: provider,
      model: model,
      localeIdentifier: nil,
      language: language,
      completedAtMilliseconds: completedAtMilliseconds
    )
  }

  /// Text-in/text-out tidy pass over an existing transcript. Distinct from
  /// speech-to-text so evidence never claims audio left the machine.
  public static func onlineTextTidy(
    provider: String,
    model: String,
    completedAtMilliseconds: Int64
  ) -> Self {
    .init(
      source: "cloud",
      engine: "openai_compatible_chat_completions",
      provider: provider,
      model: model,
      localeIdentifier: nil,
      language: nil,
      completedAtMilliseconds: completedAtMilliseconds
    )
  }
}

public struct AttachMediaCommand: Sendable, Equatable {
  public let asset: MediaAsset
  public init(asset: MediaAsset) { self.asset = asset }
}

public enum MediaDownloadError: Error, Sendable, Equatable {
  case invalidURL
  case unsafeURL
  case responseStatus
  case unsupportedContainer
  case responseTooLarge
  case insufficientDiskSpace
  case emptyBody
  case timedOut
  case network
  case cancelled
  case storageLocationUnavailable
  case unsafeDestination
  case durationMismatch(actualSeconds: Double, expectedSeconds: Double)

  public var userMessage: String {
    switch self {
    case .invalidURL: "视频地址无效，请回到网页重新保存一次。"
    case .unsafeURL: "为保护本机网络，\(ProductDisplay.name)不能下载这个视频地址。可以在浏览器中打开原网页观看。"
    case .responseStatus: "视频服务器拒绝了这次下载（播放地址可能失效或被限制），请稍后重试；仍不行可在浏览器中打开原网页观看。"
    case .unsupportedContainer: "只能保存 mp4 或 mov 格式的视频，这个视频可以在浏览器中打开原网页观看。"
    case .responseTooLarge: "视频超过单条大小上限，没有保存。可以在设置的视频存储里调大「单个上限」后重试。"
    case .insufficientDiskSpace: "磁盘空间不足，视频没有保存。清理一些空间后再试。"
    case .emptyBody: "下载到的视频是空的，请稍后重试。"
    case .timedOut: "下载视频超时，请稍后重试。"
    case .network: "无法下载视频，请检查网络后重试。"
    case .cancelled: "已取消视频下载。"
    case .storageLocationUnavailable: "视频保存位置不可用，请在设置中重新选择文件夹。"
    case .unsafeDestination: "目标文件不是安全的普通文件，已停止保存。"
    case let .durationMismatch(actualSeconds, expectedSeconds):
      "下载到的视频时长异常（实际 \(Self.formatDuration(actualSeconds))，预期 \(Self.formatDuration(expectedSeconds))），疑似抓到占位或广告片段，已放弃保存。请回到原页面重试。"
    }
  }

  public static func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0 秒" }
    if seconds < 60 {
      return String(format: "%.1f 秒", seconds)
    }
    let total = Int(seconds.rounded())
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let remainder = total % 60
    if hours > 0 {
      return String(format: "%d:%02d:%02d（%.0f 秒）", hours, minutes, remainder, seconds)
    }
    return String(format: "%d:%02d（%.0f 秒）", minutes, remainder, seconds)
  }
}

/// `Media/` 目录治理用的只读清单：全库每个媒体文件一行。
///
/// 治理要回答两个问题：目录里哪些文件已经没人认领（孤儿），以及总量超了该先
/// 淘汰谁。两个问题都需要「DB 里有哪些文件 + 它们多大 + 多久没碰过」，
/// 所以合成一份清单，而不是让上层拿 `mediaAssets(taskID:)` 逐条问一遍。
public struct MediaStorageEntry: Sendable, Equatable {
  public let mediaID: String
  public let taskID: TaskID
  public let relativePath: String
  /// 用户自己选的文件夹里的文件是**用户的**，治理一律不碰。
  public let usesUserSelectedFile: Bool
  public let byteSize: Int64
  /// 最近一次被用到的时间：取「资产落库」和「条目更新」里较晚的那个。
  ///
  /// 库里没有单独的「最后播放时间」列。条目的 `updated_at_ms` 是现有信号里最贴近
  /// 「用户最近碰过它」的一个——打开、改标题、加标签、重新转写都会推它。
  public let lastUsedMilliseconds: Int64
  /// 视频落库（保存到本机）的时间，「保存 N 天后清理」按它算。
  public let createdAtMilliseconds: Int64
  /// 这条内容已经有转写文字（本机转写或在线转写）。只有它为真才允许按转写清理规则删视频。
  public let isTranscribed: Bool
  /// 转写发生在这个视频文件保存**之后**。「转写完成后清理」只看它：
  /// 转写之后才重新下载回来的视频（用户手动要回来的）不会被立刻再删一次。
  public let transcribedAfterSaving: Bool

  public init(
    mediaID: String,
    taskID: TaskID,
    relativePath: String,
    usesUserSelectedFile: Bool,
    byteSize: Int64,
    lastUsedMilliseconds: Int64,
    createdAtMilliseconds: Int64 = 0,
    isTranscribed: Bool = false,
    transcribedAfterSaving: Bool? = nil
  ) {
    self.mediaID = mediaID
    self.taskID = taskID
    self.relativePath = relativePath
    self.usesUserSelectedFile = usesUserSelectedFile
    self.byteSize = byteSize
    self.lastUsedMilliseconds = lastUsedMilliseconds
    self.createdAtMilliseconds = createdAtMilliseconds
    self.isTranscribed = isTranscribed
    self.transcribedAfterSaving = transcribedAfterSaving ?? isTranscribed
  }
}

/// 转写完成后怎么处理本机视频。默认保留：删用户已保存的文件必须是用户自己选的。
public enum TranscribedVideoCleanupPolicy: Sendable, Equatable {
  case keep
  /// 转写一完成就删视频文件。
  case afterTranscription
  /// 视频保存满 N 天（1–30）且已转写时删。
  case afterDays(Int)

  public static let minimumDays = 1
  public static let maximumDays = 30
  public static let defaultDays = 30

  public static func clampedDays(_ days: Int) -> Int {
    min(max(days, minimumDays), maximumDays)
  }

  /// 保存时间早于这个时刻的已转写视频可以删；nil 表示这项规则不删任何东西。
  public func cutoffMilliseconds(now: Date) -> Int64? {
    let nowMilliseconds = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
    switch self {
    case .keep: return nil
    case .afterTranscription: return .max
    case let .afterDays(days):
      return nowMilliseconds - Int64(Self.clampedDays(days)) * 86_400_000
    }
  }
}
