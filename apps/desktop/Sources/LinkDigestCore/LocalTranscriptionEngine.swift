import Foundation

/// 本机离线语音转写引擎选择。
///
/// 默认使用 macOS 系统自带语音识别（免下载、零体积）；用户可在设置里按需下载
/// Cohere Transcribe 2.0 Nano / Full（Apache 2.0，CoreML / Apple 神经网络引擎运行），
/// 获得更强的中英混读与专有名词识别能力。
public enum LocalTranscriptionEngine: String, CaseIterable, Codable, Sendable, Identifiable {
  case appleSpeech = "apple_speech"
  case cohereTranscribe2Nano = "cohere_transcribe_2_nano"
  case cohereTranscribe2Full = "cohere_transcribe_2_full"

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .appleSpeech: "Mac 自带语音识别"
    case .cohereTranscribe2Nano: "Cohere Transcribe 2 Nano"
    case .cohereTranscribe2Full: "Cohere Transcribe 2"
    }
  }

  public var shortTag: String {
    switch self {
    case .appleSpeech: "免下载 · 默认"
    case .cohereTranscribe2Nano: "约 505 MB · 推荐"
    case .cohereTranscribe2Full: "约 4.1 GB · 建议 16GB+ 内存"
    }
  }

  public var summary: String {
    switch self {
    case .appleSpeech:
      "系统自带，免下载、开箱即用；中英混读和专有名词偶尔听错。"
    case .cohereTranscribe2Nano:
      "450M 轻量多语种（14 语种含中文），中英混读准、速度极快、内存占用极低。"
    case .cohereTranscribe2Full:
      "2B 旗舰多语种（14 语种含中文），最高准确率，适合深度播客、访谈与技术课程。"
    }
  }

  public var requiresDownload: Bool {
    self != .appleSpeech
  }

  public var estimatedDownloadMegabytes: Int {
    switch self {
    case .appleSpeech: 0
    case .cohereTranscribe2Nano: 505
    case .cohereTranscribe2Full: 4100
    }
  }

  /// 对应 FluidAudio `Repo.folderName`，纯数据供 Core / 界面复用。
  public var modelFolderRelativePath: String? {
    switch self {
    case .appleSpeech: nil
    case .cohereTranscribe2Nano: "cohere-transcribe-2.0-nano/q8"
    case .cohereTranscribe2Full: "cohere-transcribe-2.0/f16"
    }
  }
}

/// 持久化当前选中的本机转写引擎（UserDefaults，支持测试注入隔离 suite）。
public final class LocalTranscriptionEngineStore: @unchecked Sendable {
  public static let storageKey = "local.transcription.engine.v1"

  private let defaults: UserDefaults
  private let lock = NSLock()

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var selectedEngine: LocalTranscriptionEngine {
    get {
      lock.withLock {
        guard let raw = defaults.string(forKey: Self.storageKey),
              let engine = LocalTranscriptionEngine(rawValue: raw)
        else { return .appleSpeech }
        return engine
      }
    }
    set {
      lock.withLock {
        defaults.set(newValue.rawValue, forKey: Self.storageKey)
      }
    }
  }
}
