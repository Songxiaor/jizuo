import Foundation
import LinkDigestCore

struct RemoteMediaDegradationPresentation: Equatable {
  let kindLabel: String
  let message: String
  let nextAction: String
}

enum CurrentCaptureMediaPreviewState: Equatable {
  case playable(url: URL, kind: MediaKind, companionAudioURL: URL?)
  case expired
  case degraded(RemoteMediaDegradationPresentation)
}

/// 远程预览准备阶段：双轨 `loadTracks` 可能要数秒拉 moov，期间必须有文案。
enum RemotePreviewPreparePhase: Equatable {
  case idle
  case preparing
  case ready
  case failed(RemotePreviewPlaybackFailure)
}

/// 可区分的远程播放失败：断网 vs 地址/播放器问题。
enum RemotePreviewPlaybackFailure: Equatable {
  case networkUnavailable
  case generic
  /// 地址已拿到，但播放器读不出画面/时长。
  case streamUnreadable
  /// 长片仍带着 DASH 双轨地址：应改拉 progressive mp4，不要卡在合成。
  case longFormDualNeedsRefresh

  var message: String {
    switch self {
    case .networkUnavailable:
      return "网络不可用，暂时无法读取视频流。请检查网络后重试。"
    case .generic:
      return "高清流连接失败。可重新获取可播地址，或回到原页面。"
    case .streamUnreadable:
      return "暂时无法打开这段视频。可以重新获取播放，或回到原页面。"
    case .longFormDualNeedsRefresh:
      return "长视频需整段可播地址。请重新获取播放。"
    }
  }
}

/// 历史条目在「没有可播放 descriptor」时的展示决策。
/// descriptor / 签名 URL 只在当前抓取内存中有效，从不写入历史——这是设计，不是故障。
enum HistorySessionMediaPresentation {
  /// 是否应把这条历史当作「曾有会话媒体」。
  ///
  /// 优先用抓取事实，而不是平台白名单：
  /// - `hadMediaDescriptor`：来自 `capture_deliveries.capture_contract_version == 2`。
  ///   扩展侧只有存在 `MediaDescriptor` 时才发 V2（见 `captureEnvelopeForPage`），
  ///   因此覆盖 x / bilibili / xiaohongshu / github / generic 等所有会带媒体的抓取，
  ///   而不会把纯文字的 X 帖误判成视频。
  /// - `wechat` 在扩展 `attachDetectedMedia` 里被显式丢弃 media，不会进 V2，不受影响。
  /// - 抖音图文帖不带 mediaDescriptor，也不是 V2 视频路径；若正文仍命中图文启发式则排除。
  /// - `legacyPlatformHint` 兜底极老的 V1 视频（无 V2 合同行）：抖音、B 站。
  ///   这两类抓取当时不写 `media_assets`，重启后会话流缓存清空就会整块消失。
  static func expectsSessionMedia(
    hadMediaDescriptor: Bool,
    isDouyinImagePost: Bool = false,
    legacyPlatformHint: String? = nil
  ) -> Bool {
    if isDouyinImagePost { return false }
    if hadMediaDescriptor { return true }
    // Legacy V1 video-only path (optional CaptureMedia, not MediaDescriptor).
    return legacyPlatformHint == "douyin" || legacyPlatformHint == "bilibili"
  }

  /// 是否应显示「有视频但此处不可播」卡片，而不是整块消失。
  static func shouldShowSessionOnlyUnavailable(
    hadMediaDescriptor: Bool,
    hasLocalMediaFile: Bool,
    hasLocalMediaRow: Bool,
    hasLocalMediaResolutionFailure: Bool,
    isCurrentCaptureWithDescriptor: Bool,
    isYouTube: Bool,
    isDouyinImagePost: Bool = false,
    legacyPlatformHint: String? = nil
  ) -> Bool {
    guard !hasLocalMediaFile,
          !hasLocalMediaRow,
          !hasLocalMediaResolutionFailure,
          !isCurrentCaptureWithDescriptor,
          !isYouTube else { return false }
    return expectsSessionMedia(
      hadMediaDescriptor: hadMediaDescriptor,
      isDouyinImagePost: isDouyinImagePost,
      legacyPlatformHint: legacyPlatformHint
    )
  }

  static let title = "播放地址过期了"
  static let explanation =
    "播放地址只在保存当时有效，不会存进资料库。这不是故障：换到别的内容再回来，这里就没法接着在线播放，点「重新获取播放」即可再取一次。"
  /// 卡片正面一句话：直说这件事的机制，而不是只报「没拿到」。
  /// 详细原理仍收在「播放详情」里，不占正面。
  static let compactSummary = "在线播放地址每次打开都要重新取一次，不会保存到本机。"
  static let nonRefreshableTitle = "未保存到本机"
  static let nonRefreshableSummary =
    "这个平台的视频无法事后重新获取播放地址；点「打开原页面」后用浏览器扩展重新保存即可存到本机。"
  static let nonRefreshableExplanation =
    "原视频地址带限时签名且需要原页访问码，不会存进资料库，也无法从历史记录里重新取回。点「打开原页面」并用浏览器扩展重新保存，汲作会自动把视频存到本机。"
  static let openSourceActionTitle = "打开原页面"
  static let refreshActionTitle = "重新获取播放"
  // 与设置里的说法对齐成同一个名字（2026-10-01）。
  static let technicalDetailsTitle = "播放详情"
}
