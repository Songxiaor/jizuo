//  媒体播放相关：预热判定、可播状态投影、播放器控制器，以及四种播放卡片。
//
//  从 HistoryContentView 拆出。那个文件曾有 5503 行、55 个顶层类型，改一处
//  播放逻辑要在几千行里定位；而这一组内部耦合紧、与列表和详情的其余部分几乎
//  不交叉，是最干净的一刀。

import AppKit
import AVKit
import Combine
import QuartzCore
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import LinkDigestAdapters
import LinkDigestCore

/// 列表选中时即可预热：只要 selected 仍是当前抓取且 descriptor 可播，不必等详情 SQLite 载入。
enum RemotePlaybackPreheat {
  static func playableTarget(
    selectedTaskID: TaskID?,
    currentCapture: CurrentCapture?,
    now: Date = Date()
  ) -> (url: URL, companionAudioURL: URL?)? {
    guard let selectedTaskID,
          let capture = currentCapture,
          capture.taskID == selectedTaskID,
          let descriptor = capture.mediaDescriptor,
          case let .playable(url, _, companion) = CurrentCaptureMediaPreview.resolve(descriptor, now: now)
    else { return nil }
    return (url, companion)
  }
}

/// Pure projection from the transient V2 descriptor to user-visible playback state.
/// It never stores or serializes the signed URL; callers may only use the returned
/// URL while the current capture remains in memory.
enum CurrentCaptureMediaPreview {
  static func resolve(
    _ descriptor: MediaDescriptor,
    now: Date = Date()
  ) -> CurrentCaptureMediaPreviewState {
    switch descriptor.kind {
    case .directFile, .hls:
      if let rawExpiry = descriptor.expiresAt {
        guard let expiry = parseExpiry(rawExpiry) else {
          return .degraded(.init(
            kindLabel: kindLabel(descriptor.kind),
            message: "播放地址的有效期无法确认。",
            nextAction: "请回到浏览器重新发送当前视频。"
          ))
        }
        guard expiry > now else { return .expired }
      }
      guard let rawURL = descriptor.ephemeralPlaybackURL,
            let url = URL(string: rawURL),
            url.scheme?.lowercased() == "https" else {
        return .degraded(.init(
          kindLabel: kindLabel(descriptor.kind),
          message: "播放地址过期了。",
          nextAction: "请回到浏览器重新保存这个视频，重新获取播放地址。"
        ))
      }
      // B 站 DASH 等拆轨源：画面在 ephemeralPlaybackURL，声音在 companionAudioURL。
      let companion: URL? = {
        guard let raw = descriptor.companionAudioURL,
              let audioURL = URL(string: raw),
              audioURL.scheme?.lowercased() == "https" else { return nil }
        return audioURL
      }()
      return .playable(url: url, kind: descriptor.kind, companionAudioURL: companion)
    case .embed:
      return .degraded(.init(
        kindLabel: kindLabel(descriptor.kind),
        message: "这个视频只能在原网页里看。",
        nextAction: "点「打开原页面」去原网页观看。"
      ))
    case .browserSessionOnly, .unsupported:
      return .degraded(failurePresentation(for: descriptor))
    }
  }

  static func isFavoriteEligible(_ descriptor: MediaDescriptor) -> Bool {
    (descriptor.kind == .directFile || descriptor.kind == .hls)
      && descriptor.ephemeralPlaybackURL.flatMap(URL.init(string:))?.scheme?.lowercased() == "https"
  }

  static func favoriteMedia(_ descriptor: MediaDescriptor) -> CaptureMedia? {
    guard isFavoriteEligible(descriptor), let playbackURL = descriptor.ephemeralPlaybackURL else { return nil }
    return CaptureMedia(
      platform: descriptor.platform,
      videoURL: playbackURL,
      // 画面与声音分成两条流时，音轨要一起传下去，否则存到本机的会是无声视频。
      companionAudioURL: descriptor.companionAudioURL,
      coverURL: descriptor.posterURL,
      durationSeconds: descriptor.durationSeconds,
      author: descriptor.author,
      fallbackVideoURLs: descriptor.fallbackVideoURLs ?? [],
      isHLS: descriptor.kind == .hls
    )
  }

  static func favoriteUnavailableMessage(_ descriptor: MediaDescriptor) -> String {
    switch descriptor.kind {
    // 工程词（HLS、会话、直连）换成用户能懂的三类说法（2026-10-01）。
    case .hls: "播放地址过期了，请回到浏览器重新保存这个视频。"
    case .embed: "这个视频只能在原网页里看，不能存到本机。"
    case .browserSessionOnly: "这个视频只能在原网页里看，不能存到本机。"
    case .unsupported: "这个视频暂时不能存到本机。"
    case .directFile: "播放地址过期了，请回到浏览器重新保存这个视频。"
    }
  }

  static func kindLabel(_ kind: MediaKind) -> String {
    switch kind {
    case .directFile: "视频文件"
    case .hls: "在线视频流"
    case .embed: "网页内嵌视频"
    case .browserSessionOnly: "只能在原网页看"
    case .unsupported: "暂不支持的视频"
    }
  }

  /// 每次界面重求值都会解析一遍过期时间，formatter 不能每次新建。
  /// `ISO8601DateFormatter` 在当前 SDK 未标 Sendable，但配置在构造闭包里
  /// 一次完成、之后只读；照 OpenAICompatibleProvider 的先例显式标注。
  private nonisolated(unsafe) static let expiryFractionalFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private nonisolated(unsafe) static let expiryWholeSecondsFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
  }()

  private static func parseExpiry(_ raw: String) -> Date? {
    if let value = expiryFractionalFormatter.date(from: raw) { return value }
    return expiryWholeSecondsFormatter.date(from: raw)
  }

  private static func failurePresentation(for descriptor: MediaDescriptor) -> RemoteMediaDegradationPresentation {
    let message: String
    let nextAction: String
    // X / 小红书 / B 站的 blob/MSE 不是死路：App 会在后台通过各自公开/会话端点
    // 换回直链并把视频下下来。下载完成前先如实说「正在获取」，别让用户以为抓失败了——
    // 这段空窗正是「刚抓进来那几秒显示受限、刷新后才正常」的由来。
    if ["x", "xiaohongshu", "bilibili"].contains(descriptor.platform), descriptor.failureReason == .blobOrMSE {
      return .init(
        kindLabel: kindLabel(.browserSessionOnly),
        message: "正在为这条帖子获取视频…",
        nextAction: "获取完成后会自动出现在这里；若稍后仍是这条提示，说明这条视频没能取到。"
      )
    }
    switch descriptor.failureReason ?? .unknown {
    // 只留三类说法：只能在原网页看 / 播放地址过期 / 有版权保护（2026-10-01）。
    case .blobOrMSE:
      message = "这个视频只能在原网页里看。"
      nextAction = "点「打开原页面」去原网页观看。"
    case .drmOrEncrypted:
      message = "这个视频有版权保护，\(ProductDisplay.name)不能播放。"
      nextAction = "点「打开原页面」去原网页观看。"
    case .multipleCandidates:
      message = "页面上有好几个视频，\(ProductDisplay.name)分不清你要的是哪一个。"
      nextAction = "请在浏览器里先播放想要的那个视频，再重新保存。"
    case .videoNotLoaded:
      message = "视频还没加载出来，\(ProductDisplay.name)拿不到它。"
      nextAction = "请先在浏览器里播放一下视频，再重新保存。"
    case .browserSessionRequired:
      message = "这个视频只能在原网页里看（要用浏览器里的登录）。"
      nextAction = "点「打开原页面」去原网页观看。"
    case .noTransferableSource:
      message = "这个视频只能在原网页里看。"
      nextAction = "确认视频在浏览器里能播放后再重新保存；也可以点「打开原页面」去原网页观看。"
    case .unsupportedMediaType:
      message = "这个视频的格式\(ProductDisplay.name)播放不了，只能在原网页里看。"
      nextAction = "点「打开原页面」去原网页观看。"
    case .unknown:
      message = "这个视频只能在原网页里看。"
      nextAction = "点「打开原页面」去原网页观看，或稍后重新保存。"
    }
    return .init(kindLabel: kindLabel(descriptor.kind), message: message, nextAction: nextAction)
  }
}

/// Builds AVURLAssets for remote playback. Douyin (`*.douyinvod.com`) and WeChat
/// (`*.qpic.cn`) video CDNs return HTTP 403 to any request that lacks a browser
/// User-Agent and the matching site Referer — AVFoundation's defaults (its own
/// UA, no Referer) are rejected. We attach the required headers for https sources
/// so the App's player is accepted; local `file://` assets are returned unchanged.
///
/// B 站 DASH 的 `.m4s` 常返回 `application/octet-stream`，需额外注入
/// `AVURLAssetOutOfBandMIMETypeKey`（与 HTTP header key 一样是非公开常量字符串）。
/// 构造失败或 playerItem 失败时由 `RemotePreviewPlayerController` 回退到仅 header 路径。
enum RemotePlaybackAsset {
  static let browserUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    + "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

  static func referer(forHost host: String?) -> String? {
    guard let host = host?.lowercased() else { return nil }
    if isDouyinPlaybackHost(host) {
      return "https://www.douyin.com/"
    }
    if host.hasSuffix("qpic.cn") || host.hasSuffix("qq.com") {
      return "https://mp.weixin.qq.com/"
    }
    // 实测 `*.bilivideo.com` 无 Referer 一律 403，带站点根 Referer 即 206。
    if host == "bilivideo.com" || host.hasSuffix(".bilivideo.com")
      || host == "bilibili.com" || host.hasSuffix(".bilibili.com") {
      return "https://www.bilibili.com/"
    }
    if host == "xhscdn.com" || host.hasSuffix(".xhscdn.com") {
      return "https://www.xiaohongshu.com/"
    }
    if host == "rednotecdn.com" || host.hasSuffix(".rednotecdn.com") {
      return "https://www.rednote.com/"
    }
    return nil
  }

  static func isBilibiliPlaybackHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased() else { return false }
    return host == "bilivideo.com" || host.hasSuffix(".bilivideo.com")
      || host == "bilibili.com" || host.hasSuffix(".bilibili.com")
      || host.hasSuffix("hdslb.com")
  }

  static func isDouyinPlaybackHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased() else { return false }
    return host == "douyin.com" || host.hasSuffix(".douyin.com")
      || host == "iesdouyin.com" || host.hasSuffix(".iesdouyin.com")
      || host.hasSuffix("douyinvod.com") || host.hasSuffix("douyincdn.com")
      || host.hasSuffix("bytevod.com") || host.hasSuffix("bytecdn.cn")
      || host.hasSuffix("snssdk.com") || host.hasSuffix("amemv.com")
      || host.hasSuffix("ixigua.com")
  }

  /// HTTPS 源需要的浏览器 UA + 平台 Referer。`file://` 返回 nil。
  /// B 站会员/高清 CDN 才带会话 Cookie；抖音只加 Origin/Referer，不扩大 Cookie 域。
  /// 只用于内存播放请求，永不落盘。
  static func httpHeaders(for url: URL, cookieHeader: String? = nil) -> [String: String]? {
    guard url.scheme?.lowercased() == "https" else { return nil }
    var headers: [String: String] = ["User-Agent": browserUserAgent]
    if let referer = referer(forHost: url.host) {
      headers["Referer"] = referer
      if isBilibiliPlaybackHost(url.host) {
        headers["Origin"] = "https://www.bilibili.com"
      }
      if isDouyinPlaybackHost(url.host) {
        headers["Origin"] = "https://www.douyin.com"
      }
    }
    if let cookieHeader, !cookieHeader.isEmpty, isBilibiliPlaybackHost(url.host) {
      headers["Cookie"] = cookieHeader
    }
    return headers
  }

  /// 带 out-of-band MIME 提示的远程资产。`file://` 本地资产维持原样。
  static func make(
    url: URL,
    role: StreamingComposition.MIMERole = .video,
    cookieHeader: String? = nil
  ) -> AVURLAsset {
    StreamingComposition.urlAsset(
      url: url,
      role: role,
      httpHeaders: httpHeaders(for: url, cookieHeader: cookieHeader),
      applyOutOfBandMIME: true
    )
  }

  /// 回退路径：只注入 HTTP header，不加 MIME 提示（改动前的行为）。
  static func makeLegacy(url: URL, cookieHeader: String? = nil) -> AVURLAsset {
    guard let headers = httpHeaders(for: url, cookieHeader: cookieHeader) else {
      return AVURLAsset(url: url)
    }
    return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
  }
}

@MainActor
final class RemotePreviewPlayerController: ObservableObject {
  /// 双轨远程流式合成最长等待；超时后改走「带 Cookie 下载到临时文件再合成」。
  /// 长片 DASH 不宜拖太久——选流层应已优先 progressive。
  static var dualTrackPrepareTimeoutSeconds: TimeInterval = 12
  /// 手选清晰度时的双轨准备超时。12 秒是按 480p 双轨调的（实测 3.3 秒余量充足）；
  /// 4K 的 moov 大好几倍，实测 12 秒内经常下不完，手选高清就多等一会。
  static var dualTrackPrepareTimeoutSecondsUserChosen: TimeInterval = 40
  /// 当前 prepare 是否来自用户手选清晰度（决定超时档位与诊断文案）。
  private var currentAllowsLongFormDual = false
  /// 下载双轨兜底最长等待；仍失败才进入 failed（禁止黑屏假 ready）。
  /// 长片/高清整轨下载通常会因体积预检直接放弃，无需等满。
  static var dualTrackDownloadTimeoutSeconds: TimeInterval = 45
  /// HEAD 预检超时（不可达地址应快速放弃，避免拖死 UI）。
  static var dualTrackProbeTimeoutSeconds: TimeInterval = 2
  /// 远程单轨：必须等到 item 就绪且有时长，禁止「有 URL 就算可播」的黑屏假 ready。
  static var singleTrackPrepareTimeoutSeconds: TimeInterval = 12
  /// 已就绪播放器驻留条数：切换历史再回来可秒开，不必黑屏重连。
  static var parkedPlayerCapacity = 4
  /// 驻留播放器最长保留多久（秒）。切回来秒开的价值集中在几分钟内。
  static var parkedPlayerLifetime: TimeInterval = 180

  // 切换文章会反复调用 `release()`，把这两项写回同一个空值。`@Published` 不比较
  // 新旧值就发通知，而整棵历史视图树都在观察这个对象——没有视频的文章也要为此
  // 多跑两轮整屏重求值。写入前先比一次。
  @Published private var playerStorage: AVPlayer?
  private(set) var player: AVPlayer? {
    get { playerStorage }
    set { if playerStorage !== newValue { playerStorage = newValue } }
  }
  @Published private var preparePhaseStorage: RemotePreviewPreparePhase = .idle
  private(set) var preparePhase: RemotePreviewPreparePhase {
    get { preparePhaseStorage }
    set { if preparePhaseStorage != newValue { preparePhaseStorage = newValue } }
  }
  /// 失败时可见的技术细节：走的哪条路、片长、错误码。
  /// 只放非敏感信息——不含签名 URL、不含 Cookie。
  /// 这一层之前完全没有，失败了只能靠猜，反复改了七轮都没定位到根因。
  @Published private var playbackDiagnosticStorage: String?
  private(set) var playbackDiagnostic: String? {
    get { playbackDiagnosticStorage }
    set { if playbackDiagnosticStorage != newValue { playbackDiagnosticStorage = newValue } }
  }
  private var currentURL: URL?
  private var currentCompanionAudioURL: URL?
  /// 当前准备使用的会话 Cookie（B 站等）；仅内存，不写历史。
  private var currentCookieHeader: String?
  /// 站点 API 给出的片长；双轨合成用来跳过远程资产的慢时长扫描。
  private var currentDurationSeconds: Double?
  /// 换到更慢的新流时，旧播放器先留在画面上。
  private var retainedDuringSwitch: ParkedRemotePlayback?
  /// 已经走完「仅 header、无 MIME / 无合成」回退时为 true，避免无限重试。
  private var usedLegacyPath = false
  private var prepareTask: Task<Void, Never>?
  /// 双轨下载兜底产生的临时目录；release / 下次 prepare 时清理。
  private var dualTrackTempDirectory: URL?
  /// 最近若干条已就绪播放器（MRU 在末尾）；切走时 park，切回时 restore。
  private var parkedPlayers: [ParkedRemotePlayback] = []
  private var parkedExpiryWork: DispatchWorkItem?

  var hasPlayer: Bool { player != nil }

  /// 增强路径失败后能否退单 URL。双轨 DASH（画面+声音）的 video-only 回退通常黑屏不可播，禁止假 ready。
  var canFallbackToLegacy: Bool {
    !usedLegacyPath && currentURL != nil && currentCompanionAudioURL == nil
  }

  var isPreparing: Bool { preparePhase == .preparing }

  /// 测试/诊断：当前驻留的 ready 播放器数量。
  var parkedPlayerCount: Int { parkedPlayers.count }

  func prepare(
    url: URL,
    companionAudioURL: URL? = nil,
    cookieHeader: String? = nil,
    durationSeconds: Double? = nil,
    allowLongFormDual: Bool = false
  ) {
    // 长片 + DASH 双轨：禁止进入易卡死的合成路径。
    // progressive mp4 可单轨；纯 m4s 双轨则立刻 failed，催促重新获取整段 MP4。
    // 例外：用户手选了清晰度（allowLongFormDual）——高清只存在于双轨里，
    // 硬闸不让位的话会和粘住的 override 打成刷新死循环。合成路径自身有
    // 12 秒超时和下载兜底，不会无限卡。
    var companion = companionAudioURL
    if companion != nil,
       !allowLongFormDual,
       BilibiliPlaybackRefresher.prefersProgressiveForDuration(durationSeconds) {
      if Self.isLikelyProgressiveMuxedURL(url) {
        companion = nil
      } else {
        if currentURL == url, currentCompanionAudioURL == companionAudioURL,
           case .failed(.longFormDualNeedsRefresh) = preparePhase {
          return
        }
        parkCurrentIfReady()
        cancelPrepare()
        cleanupDualTrackTemp()
        currentURL = url
        currentCompanionAudioURL = companionAudioURL
        currentCookieHeader = cookieHeader
        usedLegacyPath = false
        player = nil
        preparePhase = .failed(.longFormDualNeedsRefresh)
        return
      }
    }

    // 同一目标已在准备中或已就绪：列表预热与详情卡 onAppear 共用，禁止重启 cancel。
    if currentURL == url,
       currentCompanionAudioURL == companion,
       (cookieHeader == nil || cookieHeader == currentCookieHeader) {
      switch preparePhase {
      case .preparing, .ready:
        return
      case .failed:
        break // 允许重试
      case .idle:
        if player != nil { return }
      }
    }

    // 驻留命中：切回历史条目时直接恢复，避免黑屏重连。
    if let parked = takeParked(url: url, companionAudioURL: companion) {
      parkCurrentIfReady()
      discardRetainedDuringSwitch()
      cancelPrepare()
      cleanupDualTrackTemp()
      currentURL = parked.url
      currentCompanionAudioURL = parked.companionAudioURL
      currentCookieHeader = parked.cookieHeader ?? cookieHeader
      currentDurationSeconds = durationSeconds
      usedLegacyPath = parked.usedLegacyPath
      // 驻留时压低了预读，恢复成系统自动。
      parked.player.currentItem?.preferredForwardBufferDuration = 0
      player = parked.player
      preparePhase = .ready
      return
    }

    // 新流要异步准备（双轨 / 带 Cookie / 远程单轨就绪等待）时，旧画面继续播。
    // 立刻拆掉播放器会让换高清对着黑屏等十几秒。
    let newNeedsAsync = companion != nil
      || needsSessionCookieLookup(for: url)
      || Self.isRemoteStreamingURL(url)
    if newNeedsAsync, let visible = player, let oldURL = currentURL, retainedDuringSwitch == nil {
      retainedDuringSwitch = ParkedRemotePlayback(
        url: oldURL,
        companionAudioURL: currentCompanionAudioURL,
        cookieHeader: currentCookieHeader,
        player: visible,
        usedLegacyPath: usedLegacyPath
      )
    } else if !newNeedsAsync {
      parkCurrentIfReady()
      discardRetainedDuringSwitch()
      player = nil
    }

    cancelPrepare()
    cleanupDualTrackTemp()
    if retainedDuringSwitch == nil { player = nil }
    currentURL = url
    currentCompanionAudioURL = companion
    let cookieToUse = (cookieHeader?.isEmpty == false) ? cookieHeader : currentCookieHeader
    currentCookieHeader = cookieToUse
    currentDurationSeconds = durationSeconds
    currentAllowsLongFormDual = allowLongFormDual
    usedLegacyPath = false
    preparePhase = .preparing

    if companion != nil || needsSessionCookieLookup(for: url) || Self.isRemoteStreamingURL(url) {
      // 双轨 / B 站 Cookie / 远程单轨：等到真正可播；禁止无限 preparing。
      prepareTask = Task { @MainActor in
        await self.prepareRemotePlayback(
          url: url,
          companionAudioURL: companion,
          providedCookie: cookieToUse
        )
      }
    } else {
      installEnhancedVideoOnly(url: url, cookieHeader: cookieHeader)
    }
  }

  /// 离开可播上下文时：驻留 ready 播放器，清空当前展示（不销毁缓存）。
  func parkAndIdle() {
    parkCurrentIfReady()
    discardRetainedDuringSwitch()
    cancelPrepare()
    cleanupDualTrackTemp()
    player = nil
    currentURL = nil
    currentCompanionAudioURL = nil
    currentCookieHeader = nil
    currentDurationSeconds = nil
    usedLegacyPath = false
    preparePhase = .idle
  }

  static func isLikelyProgressiveMuxedURL(_ url: URL) -> Bool {
    let path = url.path.lowercased()
    let abs = url.absoluteString.lowercased()
    return path.hasSuffix(".mp4") || path.contains(".mp4") || abs.contains(".mp4")
  }

  private func needsSessionCookieLookup(for url: URL) -> Bool {
    RemotePlaybackAsset.isBilibiliPlaybackHost(url.host)
  }

  static func isRemoteStreamingURL(_ url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    return scheme == "https" || scheme == "http"
  }

  /// item 必须 readyToPlay，且有有效时长或可见画面。有 URL 不算可播。
  static func isPlayableItem(_ item: AVPlayerItem) -> Bool {
    guard item.status == .readyToPlay else { return false }
    let duration = item.duration
    if duration.isValid, duration.isNumeric, !duration.isIndefinite,
       duration.seconds.isFinite, duration.seconds > 0 {
      return true
    }
    let size = item.presentationSize
    return size.width > 1 && size.height > 1
  }

  /// 取会话 Cookie（若调用方未传）→ 双轨合成或单轨增强。
  private func prepareRemotePlayback(
    url: URL,
    companionAudioURL: URL?,
    providedCookie: String?
  ) async {
    var cookie = providedCookie
    if cookie == nil || cookie?.isEmpty == true,
       RemotePlaybackAsset.isBilibiliPlaybackHost(url.host) {
      cookie = await SiteSessionController.bilibili.cookieHeader()
      if !Task.isCancelled, currentURL == url {
        currentCookieHeader = cookie
      }
    }
    guard !Task.isCancelled, currentURL == url else { return }

    if let companionAudioURL {
      await prepareDualTrack(
        url: url,
        companionAudioURL: companionAudioURL,
        cookieHeader: cookie
      )
    } else {
      await prepareSingleTrackUntilPlayable(url: url, cookieHeader: cookie)
    }
  }

  /// 1) 远程流式双轨合成（快）→ 2) 带 Cookie 下载到临时文件再合成（稳）→ 3) failed。
  /// 绝不回退到「仅画面 m4s 假 ready」（黑屏 --:--）。
  private func prepareDualTrack(
    url: URL,
    companionAudioURL: URL,
    cookieHeader: String?
  ) async {
    let headers = RemotePlaybackAsset.httpHeaders(for: url, cookieHeader: cookieHeader)
    let box = DualTrackAssetBox()
    let work = Task { @MainActor in
      do {
        box.asset = try await StreamingComposition.makePlayableAsset(
          videoURL: url,
          companionAudioURL: companionAudioURL,
          httpHeaders: headers,
          applyOutOfBandMIME: true,
          knownDurationSeconds: currentDurationSeconds
        )
      } catch {
        box.error = error
      }
      box.done = true
    }
    let timeoutSeconds = currentAllowsLongFormDual
      ? Self.dualTrackPrepareTimeoutSecondsUserChosen
      : Self.dualTrackPrepareTimeoutSeconds
    let startedAt = Date()
    let deadline = startedAt.addingTimeInterval(timeoutSeconds)
    var timedOut = false
    while !box.done {
      if Task.isCancelled {
        work.cancel()
        return
      }
      if Date() >= deadline {
        work.cancel()
        timedOut = true
        break
      }
      try? await Task.sleep(for: .milliseconds(40))
    }
    guard !Task.isCancelled, currentURL == url else { return }

    if let asset = box.asset {
      installReadyPlayer(AVPlayer(playerItem: AVPlayerItem(asset: asset)))
      return
    }
    if Self.isNetworkUnavailable(box.error) {
      playbackDiagnostic = Self.diagnosticLine(
        stage: "准备阶段",
        isDual: true,
        host: url.host,
        error: box.error
      )
      if restoreRetainedPlayerIfPossible() { return }
      preparePhase = .failed(.networkUnavailable)
      return
    }

    // 远程流式失败/超时：改用「带 Cookie 下载双轨 → 本地合成」。
    // AVPlayer 对流式 m4s 偶发挂起，但同一 URL 用 URLSession 下载通常可通。
    if let asset = await downloadAndComposeDualTrack(
      videoURL: url,
      audioURL: companionAudioURL,
      headers: headers
    ) {
      guard !Task.isCancelled, currentURL == url else { return }
      installReadyPlayer(AVPlayer(playerItem: AVPlayerItem(asset: asset)))
      return
    }
    guard !Task.isCancelled, currentURL == url else { return }
    if restoreRetainedPlayerIfPossible() { return }
    // 超时和真失败必须分开写：超时时 box.error 是 nil，混在一起就成了
    // 没有任何线索的「连接失败」。附上实际等待秒数和超时档位。
    let elapsed = Int(Date().timeIntervalSince(startedAt))
    let stage = timedOut
      ? "流式合成超时（等了 \(elapsed)s / 上限 \(Int(timeoutSeconds))s）· 下载兜底也未成"
      : "准备阶段（含下载兜底）"
    playbackDiagnostic = Self.diagnosticLine(
      stage: stage,
      isDual: true,
      host: url.host,
      error: box.error
    )
    preparePhase = .failed(.generic)
  }

  /// 用与 AVPlayer 相同的 UA/Referer/Cookie 下载两条轨到临时目录，再内存合成。
  /// 跳过超大体积（4K 整片数 GB）——会拖死 90s 超时且占满磁盘；应依赖可播档位选流。
  private static let dualTrackDownloadMaxBytes: Int64 = 180 * 1_024 * 1_024

  private func downloadAndComposeDualTrack(
    videoURL: URL,
    audioURL: URL,
    headers: [String: String]?
  ) async -> AVAsset? {
    cleanupDualTrackTemp()

    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-dual-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch {
      return nil
    }
    dualTrackTempDirectory = dir

    let videoDest = dir.appendingPathComponent("video.m4s")
    let audioDest = dir.appendingPathComponent("audio.m4s")
    let maxBytes = Self.dualTrackDownloadMaxBytes
    let box = DualTrackAssetBox()
    let work = Task { @MainActor in
      do {
        // HEAD 体积预检放在限时 work 内，避免不可达地址拖死 preparing。
        let probeTimeout = Self.dualTrackProbeTimeoutSeconds
        if let videoLen = try await Self.probeContentLength(
          url: videoURL, headers: headers, timeout: probeTimeout
        ), videoLen > maxBytes {
          throw URLError(.dataLengthExceedsMaximum)
        }
        if let audioLen = try await Self.probeContentLength(
          url: audioURL, headers: headers, timeout: probeTimeout
        ), audioLen > maxBytes {
          throw URLError(.dataLengthExceedsMaximum)
        }
        // 并行下载两条轨；合成仍在 MainActor。
        async let videoDL: Void = Self.downloadFile(from: videoURL, to: videoDest, headers: headers)
        async let audioDL: Void = Self.downloadFile(from: audioURL, to: audioDest, headers: headers)
        try await videoDL
        try await audioDL
        // 本地 file:// 不再需要 MIME/header。
        box.asset = try await StreamingComposition.makePlayableAsset(
          videoURL: videoDest,
          companionAudioURL: audioDest,
          httpHeaders: nil,
          applyOutOfBandMIME: false
        )
      } catch {
        box.error = error
      }
      box.done = true
    }

    let deadline = Date().addingTimeInterval(Self.dualTrackDownloadTimeoutSeconds)
    while !box.done {
      if Task.isCancelled {
        work.cancel()
        cleanupDualTrackTemp()
        return nil
      }
      if Date() >= deadline {
        work.cancel()
        cleanupDualTrackTemp()
        return nil
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
    if let asset = box.asset {
      return asset
    }
    cleanupDualTrackTemp()
    return nil
  }

  /// 双轨下载与 HEAD 预检共用的安全下载器。
  ///
  /// 这两个地址来自抓取回来的页面内容，不是我们自己拼的，所以和其它抓取一样
  /// 先过 `PublicWebURLPolicy`（私有网段、回环、链路本地一律拒绝），再流式落盘。
  nonisolated private static let mediaDownloader = SafeMediaStreamDownloader()

  nonisolated private static func downloadFile(
    from url: URL,
    to destination: URL,
    headers: [String: String]?
  ) async throws {
    try await mediaDownloader.download(from: url, to: destination, headers: headers, timeout: 60)
  }

  nonisolated private static func probeContentLength(
    url: URL,
    headers: [String: String]?,
    timeout: TimeInterval
  ) async throws -> Int64? {
    try await mediaDownloader.contentLength(of: url, headers: headers, timeout: timeout)
  }

  /// playerItem 进入 `.failed` 时调用：退回旧的单 URL + header 路径（仅单轨源）。
  @discardableResult
  func fallbackToLegacyIfNeeded() -> Bool {
    guard canFallbackToLegacy, let url = currentURL else { return false }
    cancelPrepare()
    if Self.isRemoteStreamingURL(url) {
      usedLegacyPath = true
      disposePlayer(player)
      player = nil
      preparePhase = .preparing
      let cookie = currentCookieHeader
      prepareTask = Task { @MainActor in
        let result = await awaitPlayablePlayer(
          asset: RemotePlaybackAsset.makeLegacy(url: url, cookieHeader: cookie), url: url
        )
        guard !Task.isCancelled, currentURL == url else { return }
        switch result {
        case let .playable(readyPlayer): installReadyPlayer(readyPlayer)
        case let .failed(error):
          preparePhase = .failed(Self.isNetworkUnavailable(error) ? .networkUnavailable : .streamUnreadable)
        case .cancelled: break
        }
      }
    } else {
      installLegacy(url: url, cookieHeader: currentCookieHeader)
    }
    return true
  }

  /// 播放器运行时失败：区分断网与一般失败，供 UI 展示与重试。
  func markPlaybackFailed(error: Error?) {
    playbackDiagnostic = Self.diagnosticLine(
      stage: "播放中",
      isDual: currentCompanionAudioURL != nil,
      error: error
    )
    if Self.isNetworkUnavailable(error) {
      preparePhase = .failed(.networkUnavailable)
    } else {
      preparePhase = .failed(.generic)
    }
  }

  /// 状态监视的两种收场：条目失败（走回退/失败呈现），或需要重新锚定
  /// （播放器被替换、准备阶段变化、观察流结束）。
  enum PlaybackMonitorOutcome {
    case failed
    case reanchor
  }

  /// 挂起观察一个 currentItem，直到「失败」或「需要重新锚定」。
  ///
  /// 取代原先的定时轮询：那个循环在 ready 之后也每 300ms 醒一次主线程，
  /// 只要播放卡片开着就永不退出。这里改成事件驱动——status 的 KVO 流
  /// （含订阅时的当前值，因此检查与订阅之间没有竞态窗口）加上播放器
  /// 替换、准备阶段变化两路合并；readyToPlay 稳态下零唤醒。
  /// 中途失败仍会因 status → .failed 被叫醒，回退语义与轮询版一致。
  func observePlaybackOutcome(of item: AVPlayerItem) async -> PlaybackMonitorOutcome {
    enum Event {
      case status(AVPlayerItem.Status)
      case reanchor
    }
    let statusEvents = item.publisher(for: \.status).map(Event.status)
    let playerEvents = $playerStorage.dropFirst().map { _ in Event.reanchor }
    let phaseEvents = $preparePhaseStorage.dropFirst().map { _ in Event.reanchor }
    for await event in Publishers.Merge3(statusEvents, playerEvents, phaseEvents).values {
      switch event {
      case .status(.failed): return .failed
      case .status: continue
      case .reanchor: return .reanchor
      }
    }
    // 流结束（item 释放或任务取消）：交回外层循环重新判断。
    return .reanchor
  }

  /// 拼一行可见的失败细节。只用非敏感字段：轨道形态、主机名、错误域与码。
  /// 明确不含签名 URL 的 query（里面有 deadline / 鉴权串）和 Cookie。
  static func diagnosticLine(
    stage: String,
    isDual: Bool,
    host: String? = nil,
    durationSeconds: Double? = nil,
    error: Error?
  ) -> String {
    var parts: [String] = [stage, isDual ? "双轨合成" : "整段单轨"]
    if let durationSeconds, durationSeconds > 0 {
      parts.append(String(format: "片长 %.0f 分钟", durationSeconds / 60))
    }
    if let host, !host.isEmpty { parts.append(host) }
    if let error = error as NSError? {
      parts.append("\(error.domain) \(error.code)")
    }
    return parts.joined(separator: " · ")
  }

  /// 用户点「重试」：同一 URL 重新 prepare（含网络恢复后 / 重新取 Cookie）。
  func retry() {
    guard let url = currentURL else { return }
    let companion = currentCompanionAudioURL
    let cookie = currentCookieHeader
    // 丢掉该 URL 的驻留，强制重连。
    removeParked(url: url, companionAudioURL: companion)
    currentURL = nil
    currentCompanionAudioURL = nil
    currentCookieHeader = nil
    player = nil
    usedLegacyPath = false
    preparePhase = .idle
    prepare(url: url, companionAudioURL: companion, cookieHeader: cookie)
  }

  /// 彻底释放：清空当前 + 全部驻留（App 退出可播区或显式销毁时用）。
  func release() {
    cancelPrepare()
    cleanupDualTrackTemp()
    let retained = retainedDuringSwitch
    retainedDuringSwitch = nil
    disposePlayer(player)
    if let retained, retained.player !== player {
      disposePlayer(retained.player)
    }
    player = nil
    for slot in parkedPlayers {
      disposePlayer(slot.player)
    }
    parkedPlayers.removeAll()
    parkedExpiryWork?.cancel()
    parkedExpiryWork = nil
    currentURL = nil
    currentCompanionAudioURL = nil
    currentCookieHeader = nil
    currentDurationSeconds = nil
    usedLegacyPath = false
    preparePhase = .idle
  }

  /// 单 URL 增强路径（muxed mp4 / HLS 等）。DASH 拆轨不应走这里当「成功」。
  /// 仅本地 `file://` 仍可立即装上播放器；远程 https 必须走就绪等待。
  private func installEnhancedVideoOnly(url: URL, cookieHeader: String? = nil) {
    usedLegacyPath = false
    installReadyPlayer(
      AVPlayer(
        playerItem: AVPlayerItem(
          asset: RemotePlaybackAsset.make(url: url, cookieHeader: cookieHeader)
        )
      )
    )
  }

  /// 远程单轨：等到 item 就绪且有时长才标 ready；失败给出可重试的用户可见原因。
  private func prepareSingleTrackUntilPlayable(url: URL, cookieHeader: String?) async {
    usedLegacyPath = false
    let startedAt = Date()
    switch await awaitPlayablePlayer(
      asset: RemotePlaybackAsset.make(url: url, cookieHeader: cookieHeader),
      url: url
    ) {
    case let .playable(player):
      guard !Task.isCancelled, currentURL == url else {
        disposePlayer(player)
        return
      }
      installReadyPlayer(player)
      return
    case .cancelled:
      return
    case let .failed(error):
      if Self.isNetworkUnavailable(error) {
        guard !Task.isCancelled, currentURL == url else { return }
        if restoreRetainedPlayerIfPossible() { return }
        playbackDiagnostic = Self.diagnosticLine(
          stage: "单轨就绪等待",
          isDual: false,
          host: url.host,
          error: error
        )
        player = nil
        preparePhase = .failed(.networkUnavailable)
        return
      }
    }

    guard !Task.isCancelled, currentURL == url else { return }
    if canFallbackToLegacy {
      usedLegacyPath = true
      switch await awaitPlayablePlayer(
        asset: RemotePlaybackAsset.makeLegacy(url: url, cookieHeader: cookieHeader),
        url: url
      ) {
      case let .playable(player):
        guard !Task.isCancelled, currentURL == url else {
          disposePlayer(player)
          return
        }
        installReadyPlayer(player)
        return
      case .cancelled:
        return
      case let .failed(error):
        guard !Task.isCancelled, currentURL == url else { return }
        if restoreRetainedPlayerIfPossible() { return }
        if Self.isNetworkUnavailable(error) {
          playbackDiagnostic = Self.diagnosticLine(
            stage: "单轨回退",
            isDual: false,
            host: url.host,
            error: error
          )
          player = nil
          preparePhase = .failed(.networkUnavailable)
          return
        }
      }
    }

    guard !Task.isCancelled, currentURL == url else { return }
    if restoreRetainedPlayerIfPossible() { return }
    let elapsed = Int(Date().timeIntervalSince(startedAt))
    playbackDiagnostic = Self.diagnosticLine(
      stage: "单轨就绪等待（\(elapsed)s）",
      isDual: false,
      host: url.host,
      error: nil
    )
    player = nil
    preparePhase = .failed(.streamUnreadable)
  }

  private enum SingleTrackWaitResult {
    case playable(AVPlayer)
    case failed(Error?)
    case cancelled
  }

  private func awaitPlayablePlayer(asset: AVURLAsset, url: URL) async -> SingleTrackWaitResult {
    let item = AVPlayerItem(asset: asset)
    let player = AVPlayer(playerItem: item)
    let deadline = Date().addingTimeInterval(Self.singleTrackPrepareTimeoutSeconds)
    while Date() < deadline {
      if Task.isCancelled || currentURL != url {
        disposePlayer(player)
        return .cancelled
      }
      switch item.status {
      case .readyToPlay:
        if Self.isPlayableItem(item) {
          return .playable(player)
        }
      case .failed:
        let error = item.error
        disposePlayer(player)
        return .failed(error)
      default:
        break
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
    disposePlayer(player)
    return .failed(nil)
  }

  private func installLegacy(url: URL, cookieHeader: String? = nil) {
    usedLegacyPath = true
    installReadyPlayer(
      AVPlayer(
        playerItem: AVPlayerItem(
          asset: RemotePlaybackAsset.makeLegacy(url: url, cookieHeader: cookieHeader)
        )
      )
    )
  }

  private func installReadyPlayer(_ newPlayer: AVPlayer) {
    let resumeFrom = retainedDuringSwitch?.player
    let resume = MediaPlaybackRestart.switchResume(from: resumeFrom)
    let targetURL = currentURL
    if resumeFrom != nil, let time = resume?.time, MediaPlaybackRestart.shouldSeek(time) {
      // 先 seek 再换上画面，避免新播放器从 0 秒闪一下。
      let shouldPlay = resume?.playing == true
      Task { @MainActor in
        await MediaPlaybackRestart.seek(newPlayer, to: time)
        guard currentURL == targetURL else {
          disposePlayer(newPlayer)
          return
        }
        commitReadyPlayer(newPlayer, resumePlaying: shouldPlay)
      }
      return
    }
    commitReadyPlayer(newPlayer, resumePlaying: resume?.playing == true)
  }

  private func commitReadyPlayer(_ newPlayer: AVPlayer, resumePlaying: Bool) {
    if let retained = retainedDuringSwitch {
      retainedDuringSwitch = nil
      if retained.player !== newPlayer {
        retained.player.pause()
        removeParked(url: retained.url, companionAudioURL: retained.companionAudioURL)
        appendParked(retained)
      }
    } else if player !== newPlayer {
      disposePlayer(player)
    }
    player = newPlayer
    preparePhase = .ready
    if case let .player(presented, ratio) = VideoCinemaController.shared.content,
       presented !== newPlayer {
      VideoCinemaController.shared.present(player: newPlayer, aspectRatio: ratio)
    }
    if resumePlaying {
      newPlayer.play()
      // SwiftUI / AVKit 在换 player 时会把刚 play() 的实例再 pause 一次。
      VideoPlayerDisplayRefresh.resumeIfNeeded(newPlayer, attempts: [0.05, 0.2, 0.45])
    }
  }

  /// 新流没准备成：旧画面还在，继续播，不要改成黑屏失败卡。
  @discardableResult
  private func restoreRetainedPlayerIfPossible() -> Bool {
    guard let retained = retainedDuringSwitch else { return false }
    retainedDuringSwitch = nil
    currentURL = retained.url
    currentCompanionAudioURL = retained.companionAudioURL
    currentCookieHeader = retained.cookieHeader
    usedLegacyPath = retained.usedLegacyPath
    player = retained.player
    preparePhase = .ready
    return true
  }

  private func discardRetainedDuringSwitch() {
    guard let retained = retainedDuringSwitch else { return }
    retainedDuringSwitch = nil
    if retained.player !== player {
      disposePlayer(retained.player)
    }
  }

  private func cancelPrepare() {
    prepareTask?.cancel()
    prepareTask = nil
  }

  private func cleanupDualTrackTemp() {
    if let dir = dualTrackTempDirectory {
      try? FileManager.default.removeItem(at: dir)
      dualTrackTempDirectory = nil
    }
  }

  /// 把当前 ready 播放器放进驻留表，供切回秒开。
  private func parkCurrentIfReady() {
    guard preparePhase == .ready,
          let player,
          let url = currentURL else {
      if preparePhase == .preparing {
        // 换档期间画面上就是旧播放器，不能当半成品拆掉。
        if retainedDuringSwitch != nil { return }
        cancelPrepare()
        disposePlayer(self.player)
        self.player = nil
      }
      return
    }
    player.pause()
    // 同 key 只保留一份最新。
    removeParked(url: url, companionAudioURL: currentCompanionAudioURL)
    appendParked(
      ParkedRemotePlayback(
        url: url,
        companionAudioURL: currentCompanionAudioURL,
        cookieHeader: currentCookieHeader,
        player: player,
        usedLegacyPath: usedLegacyPath
      )
    )
    self.player = nil
    currentURL = nil
    currentCompanionAudioURL = nil
    currentCookieHeader = nil
    usedLegacyPath = false
    preparePhase = .idle
  }

  /// 驻留一个已就绪的播放器。
  ///
  /// 驻留是为了切回来秒开，不是为了一直占着网络和内存：暂停的播放器仍会按系统
  /// 默认继续往后预读，四个一起挂着就是四条连接和几十兆缓冲，App 在后台也不停
  /// （2026-09-24 后台占用排查）。所以驻留时把预读压到 1 秒，超过
  /// `parkedPlayerLifetime` 没被切回来就释放。
  private func appendParked(_ slot: ParkedRemotePlayback) {
    slot.player.currentItem?.preferredForwardBufferDuration = 1
    var slot = slot
    slot.parkedAt = Date()
    parkedPlayers.append(slot)
    while parkedPlayers.count > Self.parkedPlayerCapacity {
      let evicted = parkedPlayers.removeFirst()
      disposePlayer(evicted.player)
    }
    scheduleParkedExpiry()
  }

  private func scheduleParkedExpiry() {
    parkedExpiryWork?.cancel()
    guard let oldest = parkedPlayers.map(\.parkedAt).min() else {
      parkedExpiryWork = nil
      return
    }
    let delay = max(1, oldest.addingTimeInterval(Self.parkedPlayerLifetime).timeIntervalSinceNow)
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated { self?.releaseExpiredParkedPlayers() }
    }
    parkedExpiryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func releaseExpiredParkedPlayers(now: Date = Date()) {
    parkedPlayers.removeAll { slot in
      guard now.timeIntervalSince(slot.parkedAt) >= Self.parkedPlayerLifetime else { return false }
      disposePlayer(slot.player)
      return true
    }
    scheduleParkedExpiry()
  }

  private func takeParked(url: URL, companionAudioURL: URL?) -> ParkedRemotePlayback? {
    guard let index = parkedPlayers.firstIndex(where: {
      $0.url == url && $0.companionAudioURL == companionAudioURL
    }) else { return nil }
    return parkedPlayers.remove(at: index)
  }

  private func removeParked(url: URL, companionAudioURL: URL?) {
    parkedPlayers.removeAll {
      guard $0.url == url, $0.companionAudioURL == companionAudioURL else { return false }
      disposePlayer($0.player)
      return true
    }
  }

  private func disposePlayer(_ player: AVPlayer?) {
    player?.pause()
    player?.replaceCurrentItem(with: nil)
  }

  /// 用 NSURLError 域判断断网；不依赖 Network.framework，测试可用 fake NSError。
  static func isNetworkUnavailable(_ error: Error?) -> Bool {
    guard let error else { return false }
    var current: Error? = error
    while let ns = current as NSError? {
      if ns.domain == NSURLErrorDomain {
        switch ns.code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
          return true
        default:
          break
        }
      }
      current = ns.userInfo[NSUnderlyingErrorKey] as? Error
    }
    return false
  }
}

/// 双轨合成结果盒：仅在 MainActor 上读写，避免 AVAsset 跨隔离传递。
@MainActor
private final class DualTrackAssetBox {
  var done = false
  var asset: AVAsset?
  var error: Error?
}

/// 已就绪远程播放器驻留项（进程内 LRU，不落盘）。
private struct ParkedRemotePlayback {
  let url: URL
  let companionAudioURL: URL?
  let cookieHeader: String?
  let player: AVPlayer
  let usedLegacyPath: Bool
  /// 进驻留表的时间，超过 `parkedPlayerLifetime` 就释放。
  var parkedAt = Date()
}

/// 在线转写流式预览的叶子视图：partial 拍点只重绘这一小块
/// （见 HistoryViewModel.setOnlineTranscriptionPreview）。
private struct OnlineTranscriptionPreviewText: View {
  @ObservedObject var live: LiveRunTextModel

  var body: some View {
    ScrollView {
      Text(live.text)
        .themedFont(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxHeight: 120)
    .accessibilityIdentifier("remote-transcribe-preview")
  }
}

/// 拆出本文件后不再是 file-private —— 使用方 HistoryContentView 已不同文件。
struct CurrentCaptureMediaPreviewCard: View {
  // 错误色走主题：写死 .red 在暖褐主题上是全屏最跳的一块，
  // 在高对比主题上又不够黑。
  @Environment(\.appTheme) private var appTheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let descriptor: MediaDescriptor
  let taskID: TaskID
  let snapshotID: ContentSnapshotID
  var model: HistoryViewModel
  /// 与列表预热共享；卡片不 release，由 HistoryContentView 在离开可播上下文时释放。
  @ObservedObject var playback: RemotePreviewPlayerController
  /// 会话流失败时：清缓存并重新拉取可播档（避开 DV 等不可播编码）。
  var onRefreshStream: (() -> Void)? = nil
  /// 用户手动选清晰度。默认档以起播速度优先，这里让他知情地换成画质优先。
  var onSelectQuality: ((BilibiliStreamQualityPreference) -> Void)? = nil
  var selectedQuality: BilibiliStreamQualityPreference? = nil
  /// 「长片双轨 → 自动重拉整段」只许触发一次；重拉结果仍是双轨时绝不再来，
  /// 否则和粘住的清晰度 override 形成 1 秒一圈的刷新死循环。
  @State private var hasAutoRequestedProgressive = false
  @ObservedObject private var cinema = VideoCinemaController.shared
  private var isInCinema: Bool { cinema.isPresenting(player: playback.player) }
  @State private var videoDisplaySize: CGSize?
  /// 实际解码出来的画面高度（像素），取自轨道 naturalSize——是真正在播的那一档，
  /// 不是 API 声称的档位。「画质到底多少」只有这个数说了算。
  @State private var videoPixelHeight: Int?
  @State private var videoGeometryTask: Task<Void, Never>?
  @State private var playerStatusTask: Task<Void, Never>?
  @State private var isPlaybackEnded = false

  private var previewState: CurrentCaptureMediaPreviewState {
    CurrentCaptureMediaPreview.resolve(descriptor)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Label("视频速览", systemImage: "play.rectangle.fill")
          .themedFont(.headline)
        Text(CurrentCaptureMediaPreview.kindLabel(descriptor.kind))
          .themedFont(.caption, weight: .medium)
          .foregroundStyle(.secondary)
          .padding(.horizontal, DesignTokens.Space.sm)
          .padding(.vertical, DesignTokens.Space.xxs)
          .background(Color.secondary.opacity(0.1), in: Capsule())
        // 真正在播的那一档。标题写「4K」不代表播的是 4K——
        // 拿不到会员档时会退到公开档，不显示出来根本无从判断。
        // 选的哪条路：整段 mp4（快、上限 720P/1080P）还是 DASH 双轨（能到 4K，慢）。
        // 没有这个标签，「选了高清没变化」分不清是没换路还是换了路仍拿不到高档。
        Text(descriptor.companionAudioURL == nil ? "整段" : "双轨")
          .themedFont(.caption, weight: .medium)
          .foregroundStyle(.secondary)
          .padding(.horizontal, DesignTokens.Space.sm)
          .padding(.vertical, DesignTokens.Space.xxs)
          .background(Color.secondary.opacity(0.1), in: Capsule())
          .accessibilityIdentifier("history-video-preview-track-mode")
        if let videoPixelHeight {
          Text("\(videoPixelHeight)p")
            .themedFont(.caption, weight: .medium)
            .foregroundStyle(.secondary)
            .padding(.horizontal, DesignTokens.Space.sm)
            .padding(.vertical, DesignTokens.Space.xxs)
            .background(Color.secondary.opacity(0.1), in: Capsule())
            .accessibilityIdentifier("history-video-preview-resolution")
        }
        Spacer(minLength: 0)
      }

      switch previewState {
      case let .playable(url, kind, companionAudioURL):
        playableContent(url: url, kind: kind, companionAudioURL: companionAudioURL)
      case .expired:
        degradationContent(
          message: "播放地址过期了。",
          nextAction: "请回到浏览器重新保存这个视频，重新获取播放地址。",
          identifier: "history-video-preview-expired"
        )
      case let .degraded(presentation):
        degradationContent(
          message: presentation.message,
          nextAction: presentation.nextAction,
          identifier: "history-video-preview-degradation"
        )
      }
    }
    .padding(14)
    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
    )
    .onAppear { synchronizePlayback() }
    .onChange(of: descriptor) { _, _ in
      cancelGeometryAndStatusMonitors()
      isPlaybackEnded = false
      synchronizePlayback()
    }
    .onChange(of: playback.preparePhase) { _, phase in
      if phase == .ready { applyGeometryFromPlayingItem() }
    }
    .onDisappear {
      // 不 release 共享 controller：列表预热与快速切回同一抓取需要保留。
      cancelGeometryAndStatusMonitors()
    }
    .accessibilityIdentifier("history-video-preview-card")
  }

  @ViewBuilder
  private func playableContent(url: URL, kind: MediaKind, companionAudioURL: URL?) -> some View {
    // 下载、清晰度、放大这些播放相关的操作放在视频上方。竖屏视频很高；放在
    // 播放器下方时会被推出首屏，功能已经存在却看起来像不存在。
    HStack(spacing: 10) {
      if kind == .directFile {
        Button {
          Task {
            await model.favoriteCurrentCaptureMedia(
              descriptor,
              taskID: taskID,
              snapshotID: snapshotID
            )
          }
        } label: {
          Label("下载到本机", systemImage: "arrow.down.to.line")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!model.canFavoriteCurrentCaptureMedia)
        .accessibilityIdentifier("history-video-preview-favorite")
        .accessibilityLabel("下载到本机")
      } else {
        Text("暂不支持把 HLS 下载到本机")
          .themedFont(.caption)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("history-video-preview-favorite")
      }
      favoriteStatus
      Spacer(minLength: 0)
      // 转写与整理文稿的入口在正文表头（和总结、翻译并排）；这里只留播放相关。
      qualityMenu
      if let player = playback.player, !isInCinema {
        Button {
          cinema.present(
            player: player,
            aspectRatio: videoDisplaySize
              .map { VideoDisplayGeometry.aspectRatio(displaySize: $0) } ?? (16.0 / 9.0)
          )
        } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }
          .buttonStyle(.link)
          .themedFont(.caption)
          .help("双击视频也可放大")
          .accessibilityIdentifier("history-video-preview-cinema")
          .accessibilityLabel("放大")
      }
      Button("打开原页面", action: openInBrowser)
        .buttonStyle(.link)
        .controlSize(.small)
    }

    remoteTranscriptionStatus

    switch playback.preparePhase {
    case let .failed(failure):
      VStack(alignment: .leading, spacing: 6) {
        Label(
          failure.message,
          systemImage: failure == .networkUnavailable ? "wifi.slash" : "exclamationmark.triangle.fill"
        )
          .themedFont(.caption, weight: .medium)
          .foregroundStyle(appTheme.warning)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
          if let onRefreshStream {
            Button(HistorySessionMediaPresentation.refreshActionTitle) {
              onRefreshStream()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("history-video-preview-refresh-stream")
            .accessibilityLabel(HistorySessionMediaPresentation.refreshActionTitle)
          }
          if failure != .longFormDualNeedsRefresh {
            Button("重试") { playback.retry() }
              .controlSize(.small)
              .accessibilityIdentifier("history-video-preview-retry")
              .accessibilityLabel("重试")
          }
          Button(HistorySessionMediaPresentation.openSourceActionTitle) { openInBrowser() }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
        if let diagnostic = playback.playbackDiagnostic {
          DisclosureGroup(HistorySessionMediaPresentation.technicalDetailsTitle) {
            Text(diagnostic)
              .themedFont(.caption2)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.top, 2)
              .accessibilityIdentifier("history-video-preview-diagnostic")
          }
          .themedFont(.caption2)
          .foregroundStyle(.secondary)
        }
      }
      .accessibilityIdentifier(
        failure == .networkUnavailable
          ? "history-video-preview-network-unavailable"
          : "history-video-preview-degradation"
      )
      .onAppear {
        // 长片 dual：有重拉回调则自动拉 progressive，少一次手动点击。
        if failure == .longFormDualNeedsRefresh, let onRefreshStream {
          onRefreshStream()
        }
      }
    case .preparing where playback.player == nil:
      preparingPlaceholder(url: url, companionAudioURL: companionAudioURL)
    case .idle where playback.player == nil:
      preparingPlaceholder(url: url, companionAudioURL: companionAudioURL)
    case .ready, .idle, .preparing:
      VideoPlayer(player: playback.player)
        .linkDigestVideoSurface(player: playback.player)
        .aspectRatio(
          videoDisplaySize.map { VideoDisplayGeometry.aspectRatio(displaySize: $0) } ?? (16.0 / 9.0),
          contentMode: .fit
        )
        .frame(
          maxWidth: VideoDisplayGeometry.inlineMaximumWidth(displaySize: videoDisplaySize),
          maxHeight: VideoDisplayGeometry.inlineMaximumHeight,
          alignment: .leading
        )
        .background(Color.black)
        .background(VideoScrollWheelAnchor().allowsHitTesting(false))
        .background(
          PlayerSpaceKeyToggle(
            player: playback.player,
            onPlaybackEnded: { isPlaybackEnded = true },
            onDidRestart: { isPlaybackEnded = false }
          ).allowsHitTesting(false)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        .overlay {
          PlaybackReplayOverlay(player: playback.player, isPlaybackEnded: $isPlaybackEnded)
          if playback.preparePhase == .preparing {
            switchingQualityBadge
          }
        }
        .videoCinemaDoubleClick {
          guard let player = playback.player else { return }
          cinema.present(
            player: player,
            aspectRatio: videoDisplaySize
              .map { VideoDisplayGeometry.aspectRatio(displaySize: $0) } ?? (16.0 / 9.0)
          )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("history-video-remote-player")
    }

  }

  /// 清晰度切换。默认走「最快起播」，想细看再手动升档——
  /// 升档可能要换成 DASH 双轨，长视频起播会明显变慢，所以菜单里如实写清楚。
  @ViewBuilder
  private var qualityMenu: some View {
    if let onSelectQuality, descriptor.platform == "bilibili" {
      Menu {
        ForEach(BilibiliStreamQualityPreference.allCases, id: \.self) { option in
          Button {
            onSelectQuality(option)
          } label: {
            if option == selectedQuality {
              Label(option.settingsTitle, systemImage: "checkmark")
            } else {
              Text(option.settingsTitle)
            }
          }
        }
      } label: {
        Label("清晰度", systemImage: "slider.horizontal.3")
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      .themedFont(.caption)
      .accessibilityIdentifier("history-video-preview-quality")
      .accessibilityLabel("清晰度")
    }
  }

  /// 菜单里禁用的「在线转写」必须自己说明为什么灰。
  /// 「没配模型」和「地址过期」的解法完全不同，只灰不说等于让用户猜。
  @ViewBuilder private var remoteTranscriptionStatus: some View {
    let state = model.transcriptionState(for: taskID)
    let preview = model.onlineTranscriptionPreview
    let timings = model.onlineTranscriptionTimings
    let cleanupFailure = model.transcriptionCleanupFailure
    // 空闲且没有补充信息时不要创建一个空 VStack。它虽然高度为 0，仍会让外层
    // VStack 在操作栏、空状态和播放器之间各加一次 spacing，视觉上就变成大空洞。
    if state != .idle || preview?.isEmpty == false || timings != nil || cleanupFailure != nil {
      VStack(alignment: .leading, spacing: 7) {
        Group {
          switch state {
          case .idle:
            EmptyView()
          case .preparingMedia:
            HStack(spacing: 7) { ProgressView().controlSize(.small); Text("正在准备临时媒体…") }
          case .checkingModel:
            HStack(spacing: 7) { ProgressView().controlSize(.small); Text("正在检查中文离线模型…") }
          case .awaitingModelDownload:
            Text("等待确认 Apple 中文离线模型下载")
          case .preparingModel:
            HStack(spacing: 7) { ProgressView().controlSize(.small); Text("正在准备中文离线模型…") }
          case .extractingAudio:
            HStack(spacing: 7) { ProgressView().controlSize(.small); Text("正在提取音频…") }
          case .transcribing:
            HStack(spacing: 7) {
              ProgressView().controlSize(.small)
              Text(
                model.transcriptionUsesOnlineService
                  ? (model.onlineTranscriptionPhase ?? "正在在线转写…")
                  : "正在本机转写，音频不会上传…"
              )
            }
          case .completed:
            Label("转写已保存为最新原文", systemImage: "checkmark.circle.fill").foregroundStyle(appTheme.success)
          case .cancelled:
            Text(LocalVideoTranscriptionError.cancelled.userMessage).foregroundStyle(.secondary)
          case let .failed(message):
            Text(message).foregroundStyle(appTheme.danger)
          }
        }
        .contentTransition(.opacity)
        .animation(
          DesignTokens.Motion.resolved(DesignTokens.Motion.quick, reduceMotion: reduceMotion),
          value: state
        )
        // 流式通道边转写边出字：先看到文字，等待感就和总耗时脱钩了。
        // 预览文本单独成叶子视图观察 LiveRunTextModel：partial 拍点只重绘
        // 这一小块，视频卡与详情其余部分不受影响。
        if let preview, !preview.isEmpty {
          OnlineTranscriptionPreviewText(live: model.liveOnlineTranscriptionPreview)
        }
        if let timings {
          Text(timings)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("remote-transcribe-timings")
        }
        if let cleanupFailure {
          VStack(alignment: .leading, spacing: 6) {
            Text(cleanupFailure).foregroundStyle(appTheme.danger)
            Button("重试清理", action: model.retryTranscriptionCleanup)
              .controlSize(.small)
              .accessibilityIdentifier("remote-transcribe-cleanup-retry")
          }
          .accessibilityIdentifier("remote-transcribe-cleanup-failure")
        }
      }
      .themedFont(.caption)
      .fixedSize(horizontal: false, vertical: true)
      .transition(DesignTokens.Transition.reveal(edge: .top, reduceMotion: reduceMotion))
      .accessibilityIdentifier("remote-transcribe-state")
    }
  }

  @ViewBuilder private var favoriteStatus: some View {
    switch model.remoteMediaFavoriteState {
    case .idle:
      EmptyView()
    case .saving:
      HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在下载到本机…") }
        .themedFont(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("history-video-preview-favorite-status")
    case .saved:
      Label("已下载到本机", systemImage: "checkmark.circle.fill")
        .themedFont(.caption, weight: .medium)
        .foregroundStyle(appTheme.success)
        .accessibilityIdentifier("history-video-preview-favorite-status")
    case let .failed(message):
      Text(message)
        .themedFont(.caption)
        .foregroundStyle(appTheme.danger)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("history-video-preview-favorite-status")
    }
  }

  private func degradationContent(message: String, nextAction: String, identifier: String) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(message, systemImage: descriptor.kind == .embed ? "rectangle.on.rectangle.slash" : "exclamationmark.triangle.fill")
        .themedFont(.callout, weight: .medium)
      Text(nextAction).themedFont(.caption).foregroundStyle(.secondary)
      Button("返回浏览器", action: openInBrowser)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
    .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
    .accessibilityIdentifier(identifier)
  }

  private var switchingQualityBadge: some View {
    VStack {
      HStack {
        Spacer()
        Label("正在切换清晰度…", systemImage: "slider.horizontal.3")
          .themedFont(.caption, weight: .medium)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(.black.opacity(0.62), in: Capsule())
          .foregroundStyle(.white)
          .padding(10)
      }
      Spacer()
    }
    .allowsHitTesting(false)
    .accessibilityIdentifier("history-video-preview-switching-quality")
  }

  private func preparingPlaceholder(url: URL, companionAudioURL: URL?) -> some View {
    ZStack {
      RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        .fill(Color.black.opacity(0.9))
      VStack(spacing: 10) {
        ProgressView("正在连接视频流…")
          .tint(.white)
          .foregroundStyle(.white)
        Text(companionAudioURL == nil
          ? "正在读取远程视频信息"
          : "正在连接高清双轨（会员清晰度）；必要时会短暂下载后播放")
          .themedFont(.caption)
          .foregroundStyle(.white.opacity(0.75))
          .multilineTextAlignment(.center)
        Button("取消并重试") {
          playback.retry()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("history-video-preview-preparing-retry")
        .accessibilityLabel("取消并重试")
      }
      .padding()
    }
    .frame(height: 220)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityIdentifier("history-video-preview-preparing")
  }

  private func synchronizePlayback() {
    guard case let .playable(url, _, companionAudioURL) = previewState else {
      cancelGeometryAndStatusMonitors()
      return
    }
    // 长片仍带着 DASH 双轨：自动清缓存重拉 progressive，避免卡在「连接高清双轨」。
    //
    // 两个例外，缺一个就会闭环（实测烧到过第 107 次尝试，约 1 秒一圈）：
    // - 用户手选了清晰度：粘住的 override 每次都会重新拿回双轨，这里再触发重拉
    //   就和它互相打架。手选高清本来就该走双轨合成（有 12 秒超时和下载兜底）。
    // - 自动重拉只许一次：重拉的结果如果仍是双轨（缓存、账号档位等原因），
    //   第二次触发就是死循环的开始，改为交给失败卡片让用户手动决定。
    if companionAudioURL != nil,
       selectedQuality == nil,
       !hasAutoRequestedProgressive,
       BilibiliPlaybackRefresher.prefersProgressiveForDuration(descriptor.durationSeconds),
       !RemotePreviewPlayerController.isLikelyProgressiveMuxedURL(url),
       let onRefreshStream {
      hasAutoRequestedProgressive = true
      onRefreshStream()
      return
    }
    preparePlayback(url, companionAudioURL: companionAudioURL)
  }

  private func preparePlayback(_ url: URL, companionAudioURL: URL?) {
    playback.prepare(
      url: url,
      companionAudioURL: companionAudioURL,
      durationSeconds: descriptor.durationSeconds,
      // 手选清晰度 = 用户明确要画质，长片双轨硬闸让位。
      allowLongFormDual: selectedQuality != nil
    )
    loadVideoGeometry(url)
    monitorPlayerStatus()
  }

  private func loadVideoGeometry(_ url: URL) {
    videoGeometryTask?.cancel()
    // 换档时旧画面还在，先清空尺寸会让播放器重布局，AVPlayerLayer 容易糊住。
    videoGeometryTask = Task { @MainActor in
      let asset = RemotePlaybackAsset.make(url: url)
      guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let naturalSize = try? await track.load(.naturalSize),
            let preferredTransform = try? await track.load(.preferredTransform),
            !Task.isCancelled else { return }
      let displaySize = VideoDisplayGeometry.displaySize(
        naturalSize: naturalSize,
        preferredTransform: preferredTransform
      )
      guard displaySize.width > 0, displaySize.height > 0 else { return }
      videoDisplaySize = displaySize
      // 竖屏经 transform 后宽高互换，取短边才是「多少 P」。
      videoPixelHeight = Int(min(displaySize.width, displaySize.height).rounded())
    }
  }

  /// 以真正在播的那一轨为准，避免换高清后标签还写着旧的 720P。
  private func applyGeometryFromPlayingItem() {
    let size = playback.player?.currentItem?.presentationSize ?? .zero
    guard size.width > 1, size.height > 1 else { return }
    let displaySize = VideoDisplayGeometry.displaySize(
      naturalSize: size,
      preferredTransform: .identity
    )
    videoDisplaySize = displaySize
    videoPixelHeight = Int(min(displaySize.width, displaySize.height).rounded())
  }

  private func monitorPlayerStatus() {
    playerStatusTask?.cancel()
    // 双轨异步 prepare 时 currentItem 可能尚未就绪，短轮询只存在于 prepare
    // 窗口（有 12–45 秒超时兜底）；item 就位后转为事件驱动挂起，ready 稳态零唤醒。
    playerStatusTask = Task { @MainActor in
      while !Task.isCancelled {
        if case .failed = playback.preparePhase { return }
        guard let item = playback.player?.currentItem else {
          try? await Task.sleep(for: .milliseconds(50))
          continue
        }
        switch await playback.observePlaybackOutcome(of: item) {
        case .failed:
          // MIME / 合成路径失败时退回旧的单 URL 路径；仍失败再暴露给 UI。
          if playback.fallbackToLegacyIfNeeded() {
            continue
          }
          playback.markPlaybackFailed(error: item.error)
          return
        case .reanchor:
          continue
        }
      }
    }
  }

  private func cancelGeometryAndStatusMonitors() {
    videoGeometryTask?.cancel()
    videoGeometryTask = nil
    playerStatusTask?.cancel()
    playerStatusTask = nil
  }

  private func openInBrowser() {
    guard let url = URL(string: descriptor.pageURL),
          ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
    NSWorkspace.shared.open(url)
  }
}

/// 历史条目有视频事实，但临时播放地址不在内存时：说明设计边界，并提供恢复动作。
/// 拆出本文件后不再是 file-private —— 使用方 HistoryContentView 已不同文件。
struct HistorySessionMediaUnavailableCard: View {
  @Environment(\.appTheme) private var appTheme
  let sourceURL: String
  let phase: SessionMediaPlaybackController.RefreshPhase
  /// 已发起的刷新次数；大于 1 表示在被反复重启，而不是单次请求慢。
  var refreshAttempts: Int = 1
  /// 该平台是否支持事后重新取播放地址；小红书等带访问码的平台不支持，不再显示必然失败的刷新按钮。
  var canRefresh: Bool = true
  let onRefresh: () -> Void
  @State private var showsTechnicalDetails = false

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .center, spacing: DesignTokens.Space.lg) {
          statusLabel
          Spacer(minLength: 8)
          actionRow.fixedSize()
        }
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
          statusLabel
          actionRow
        }
      }

      switch phase {
      case .refreshing:
        Text(refreshAttempts > 1
          ? "正在重新获取…（第 \(refreshAttempts) 次）"
          : "正在重新获取…")
          .themedFont(.caption)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("history-video-session-refreshing")
      case let .failed(message):
        Text(message)
          .themedFont(.caption)
          .foregroundStyle(appTheme.warning)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("history-video-session-refresh-failed")
      case .idle:
        EmptyView()
      }

      DisclosureGroup(
        HistorySessionMediaPresentation.technicalDetailsTitle,
        isExpanded: $showsTechnicalDetails
      ) {
        Text(canRefresh
          ? HistorySessionMediaPresentation.explanation
          : HistorySessionMediaPresentation.nonRefreshableExplanation)
          .themedFont(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 4)
      }
      .themedFont(.caption)
      .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, DesignTokens.Space.md)
    .padding(.vertical, DesignTokens.Space.sm)
    // 原来是 2.5% 的中性灰，和正文底色几乎分不开，这张卡看上去像一段说明文字。
    // 换成淡 warning 底：一眼认得出「这里有情况」，又不到报错的强度。
    .background(
      appTheme.warning.opacity(0.10),
      in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
    )
    .overlay {
      RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        .strokeBorder(appTheme.warning.opacity(0.28), lineWidth: 1)
        .allowsHitTesting(false)
    }
    .accessibilityIdentifier("history-video-session-unavailable")
  }

  private var statusLabel: some View {
    HStack(spacing: DesignTokens.Space.sm) {
      Image(systemName: "play.rectangle")
        .foregroundStyle(appTheme.secondaryText)
      VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
        Text(canRefresh
          ? HistorySessionMediaPresentation.title
          : HistorySessionMediaPresentation.nonRefreshableTitle)
          .themedFont(.callout, weight: .medium)
        Text(canRefresh
          ? HistorySessionMediaPresentation.compactSummary
          : HistorySessionMediaPresentation.nonRefreshableSummary)
          .themedFont(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var actionRow: some View {
    HStack(spacing: DesignTokens.Space.md) {
      if canRefresh {
        if case .refreshing = phase {
          ProgressView().controlSize(.small)
        } else {
          // 重新获取会真的发一次网络请求，不该长得像「继续」这种无害主按钮；
          // 降到次级样式，仍比「回到原页面」重一档，顺序上还是这一步在先。
          Button(HistorySessionMediaPresentation.refreshActionTitle, action: onRefresh)
            .buttonStyle(.appNormal)
            .accessibilityIdentifier("history-video-session-refresh")
            .accessibilityLabel(HistorySessionMediaPresentation.refreshActionTitle)
        }
        Button(HistorySessionMediaPresentation.openSourceActionTitle, action: openSource)
          .buttonStyle(.appQuiet)
          .accessibilityIdentifier("history-video-session-open-source")
          .accessibilityLabel(HistorySessionMediaPresentation.openSourceActionTitle)
      } else {
        Button(HistorySessionMediaPresentation.openSourceActionTitle, action: openSource)
          .buttonStyle(.appNormal)
          .accessibilityIdentifier("history-video-session-open-source")
          .accessibilityLabel(HistorySessionMediaPresentation.openSourceActionTitle)
      }
    }
    .themedFont(.callout, weight: .medium)
    .controlSize(.small)
    .frame(minHeight: 28)
  }

  private func openSource() {
    guard let url = URL(string: sourceURL),
          ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
    NSWorkspace.shared.open(url)
  }
}

/// Top-of-detail video card for Loop V captures. Plays a local file only —
/// never streams a remote signed URL from History.
/// 空格播放/暂停的窗口级兜底：AVPlayerView 只在自己是 first responder 时
/// 响应空格，而阅读区视图切换（转写流式面板出现/消失等）会把窗口焦点清空，
/// 空格随之失效。此视图不参与命中，只挂本窗口的 keyDown 监视器；焦点在
/// 输入框或其它控件上时空格原样放行，焦点空置时由本卡播放器接管。
/// macOS 会把窗口里第一个文本控件设成 `initialFirstResponder`，搜索框因此一开
/// 窗就叼着光标——空格全打进搜索框，到不了播放器。窗口首次出现时把 first
/// responder 交还给空；只在搜索框确实空着时才动，不打断已经输入的搜索词。
/// 用户点搜索框或按 ⌘F 仍能正常聚焦。
/// 拆出本文件后不再是 file-private —— 使用方 HistoryContentView 已不同文件。
struct ReleaseInitialSearchFocus: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView { ReleaseView() }
  func updateNSView(_ nsView: NSView, context: Context) {}

  final class ReleaseView: NSView {
    private var released = false

    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard !released, window != nil else { return }
      released = true
      // 让 SwiftUI 先把它的初始焦点设完，再交还，否则会被下一帧覆盖回去。
      DispatchQueue.main.async { [weak self] in
        guard let window = self?.window,
              let editor = window.firstResponder as? NSText,
              editor.isEditable,
              editor.string.isEmpty
        else { return }
        window.makeFirstResponder(nil)
      }
    }
  }
}

/// 片尾时 `AVPlayer.play()` 是空操作：item 停在 duration，默认
/// `actionAtItemEnd == .pause`。AVKit「重新播放」和空格都会落到这条
/// 路径，必须先 seek 到 0。纯函数供单测钉住，避免再靠真机碰运气。
enum MediaPlaybackRestart {
  static let endEpsilonSeconds: Double = 0.35
  /// 小于这个进度视为还在片头，换档不必先 seek。
  static let seekThresholdSeconds: Double = 0.15

  static func switchResume(from player: AVPlayer?) -> (time: CMTime, playing: Bool)? {
    guard let player else { return nil }
    let playing = player.rate > 0 || player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    return (player.currentTime(), playing)
  }

  static func shouldSeek(_ time: CMTime) -> Bool {
    time.isNumeric && time.seconds.isFinite && time.seconds > seekThresholdSeconds
  }

  /// 换档后接到旧进度。超时就停，避免新流 seek 挂死时旧画面一直不能切过去。
  static func seek(_ player: AVPlayer, to time: CMTime, timeoutSeconds: TimeInterval = 4) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let once = ResumeOnce()
      player.seek(
        to: time,
        toleranceBefore: .zero,
        toleranceAfter: CMTime(seconds: 0.75, preferredTimescale: 600)
      ) { _ in
        once.finish(continuation)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
        once.finish(continuation)
      }
    }
  }

  private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func finish(_ continuation: CheckedContinuation<Void, Never>) {
      lock.lock()
      defer { lock.unlock() }
      guard !finished else { return }
      finished = true
      continuation.resume()
    }
  }

  static func isAtEnd(
    currentTime: CMTime,
    duration: CMTime,
    epsilonSeconds: Double = endEpsilonSeconds
  ) -> Bool {
    guard duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0,
          currentTime.isNumeric, currentTime.seconds.isFinite
    else { return false }
    return currentTime.seconds >= max(0, duration.seconds - epsilonSeconds)
  }

  static func playOrRestart(_ player: AVPlayer) {
    let current = player.currentTime()
    let duration = player.currentItem?.duration ?? .invalid
    if isAtEnd(currentTime: current, duration: duration) {
      player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
        guard finished else { return }
        player.play()
      }
      return
    }
    if player.timeControlStatus == .playing {
      player.pause()
    } else {
      player.play()
    }
  }
}

/// 换高清后 AVPlayerView 常继续用旧的 1x 图层 / 720p 解码上限，
/// 画面看起来还是糊的；缩小再放大窗口等于逼它重排，所以才会突然变清。
/// 这里按当前 backingScale 重刷整棵子树，并给 AVPlayerView 做一次与改窗口等价的 bounds 轻推。
struct VideoPlayerDisplayRefresh: NSViewRepresentable {
  var player: AVPlayer?

  func makeNSView(context: Context) -> AnchorView {
    let view = AnchorView()
    view.player = player
    return view
  }

  func updateNSView(_ nsView: AnchorView, context: Context) {
    let changed = nsView.player !== player
    nsView.player = player
    nsView.refreshSoon(nudge: changed)
  }

  static func resumeIfNeeded(_ player: AVPlayer, attempts: [TimeInterval]) {
    for delay in attempts {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        if player.rate == 0, player.timeControlStatus != .playing {
          player.play()
        }
      }
    }
  }

  final class AnchorView: NSView {
    var player: AVPlayer?
    private var pending: DispatchWorkItem?
    private var lastNudgedPlayer: ObjectIdentifier?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      refreshSoon(nudge: true)
    }

    override func viewDidChangeBackingProperties() {
      super.viewDidChangeBackingProperties()
      refreshSoon(nudge: true)
    }

    func refreshSoon(nudge: Bool) {
      pending?.cancel()
      DispatchQueue.main.async { [weak self] in self?.refresh(nudge: nudge) }
      let work = DispatchWorkItem { [weak self] in self?.refresh(nudge: nudge) }
      pending = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func refresh(nudge: Bool) {
      let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
      guard let playerView = findPlayerView(from: self) else { return }
      applyScaleRecursively(scale, to: playerView)
      if let item = (player ?? playerView.player)?.currentItem {
        // .zero = 不限制。否则 AVKit 会按旧视图像素把 4K 压回 720p。
        item.preferredMaximumResolution = .zero
      }
      let playerID = player.map { ObjectIdentifier($0) }
      if nudge, playerID != lastNudgedPlayer || lastNudgedPlayer == nil {
        lastNudgedPlayer = playerID
        nudgeBounds(playerView)
      }
      playerView.needsLayout = true
      playerView.needsDisplay = true
      playerView.layoutSubtreeIfNeeded()
    }

    /// 用户现场有效的那条路：改窗口 bounds。这里只把 AVPlayerView 推进 1pt 再收回。
    private func nudgeBounds(_ view: NSView) {
      let original = view.frame
      guard original.width > 4, original.height > 4 else { return }
      view.frame = original.insetBy(dx: 1, dy: 1)
      view.layoutSubtreeIfNeeded()
      view.displayIfNeeded()
      view.frame = original
      view.layoutSubtreeIfNeeded()
      view.displayIfNeeded()
    }

    private func applyScaleRecursively(_ scale: CGFloat, to view: NSView) {
      view.wantsLayer = true
      applyContentsScale(scale, on: view.layer)
      if let metal = view.layer as? CAMetalLayer {
        metal.contentsScale = scale
        metal.drawableSize = CGSize(width: max(view.bounds.width * scale, 1), height: max(view.bounds.height * scale, 1))
      }
      for child in view.subviews {
        applyScaleRecursively(scale, to: child)
      }
    }

    private func applyContentsScale(_ scale: CGFloat, on layer: CALayer?) {
      guard let layer else { return }
      layer.contentsScale = scale
      for sublayer in layer.sublayers ?? [] {
        applyContentsScale(scale, on: sublayer)
      }
    }

    private func findPlayerView(from start: NSView) -> AVPlayerView? {
      var current: NSView? = start.superview
      while let view = current {
        if let playerView = view as? AVPlayerView { return playerView }
        if let playerView = findPlayerViewDescending(view) { return playerView }
        current = view.superview
      }
      return nil
    }

    private func findPlayerViewDescending(_ root: NSView) -> AVPlayerView? {
      if let playerView = root as? AVPlayerView { return playerView }
      for child in root.subviews {
        if let playerView = findPlayerViewDescending(child) { return playerView }
      }
      return nil
    }
  }
}

private struct LinkDigestVideoSurfaceModifier: ViewModifier {
  var player: AVPlayer?
  @State private var nudge: CGFloat = 0
  @State private var lastPlayerID: ObjectIdentifier?

  func body(content: Content) -> some View {
    content
      .padding(nudge)
      .background(VideoPlayerDisplayRefresh(player: player).allowsHitTesting(false))
      .onChange(of: player.map { ObjectIdentifier($0) }) { _, newID in
        guard newID != lastPlayerID else { return }
        lastPlayerID = newID
        // 走 SwiftUI 布局，效果接近用户改窗口；只改 NSView.frame 会被约束立刻写回。
        nudge = 1
        DispatchQueue.main.async { nudge = 0 }
      }
  }
}

extension View {
  /// 换播放器后重刷 Retina 图层。不要 `.id(player)`：拆掉 AVPlayerView 会把正在播的实例暂停。
  func linkDigestVideoSurface(player: AVPlayer?) -> some View {
    modifier(LinkDigestVideoSurfaceModifier(player: player))
  }
}

/// 盖在 AVKit 片尾 overlay 上面：那颗系统「重新播放」在 SwiftUI `VideoPlayer`
/// + 描边 overlay / AppKit 滚动器里经常点了没反应。这颗按钮走我们自己的
/// seek+play，不依赖 AVKit 内部动作。
/// 浅色音频播放条：播放 / 暂停、进度、时间、倍速。颜色全部来自主题令牌，深浅主题都成立。
struct LightAudioPlaybackBar: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let player: AVPlayer?
  let theme: HistoryThemeTokens
  @Binding var isPlaybackEnded: Bool
  /// 「另存一份」收进播放条最右端（2026-10-04：原来在播放条下面单独占一行，视频那边已经收进角上）。
  var onSaveCopy: (() -> Void)? = nil

  @State private var isPlaying = false
  @State private var current: Double = 0
  @State private var duration: Double = 0
  @State private var scrubValue: Double?
  @State private var rate: Float = 1
  @State private var timeObserver: Any?
  @State private var observedPlayer: AVPlayer?

  private static let rates: [Float] = [1, 1.25, 1.5, 2]

  var body: some View {
    HStack(spacing: DesignTokens.Space.md) {
      Button(action: togglePlay) {
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
          .motionSymbolReplace(reduceMotion: reduceMotion)
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color.white)
          .frame(width: 32, height: 32)
          .background(theme.accent, in: Circle())
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .disabled(player == nil)
      .help(isPlaying ? "暂停（空格）" : "播放（空格）")
      .accessibilityLabel(isPlaying ? "暂停" : "播放")
      .accessibilityIdentifier("history-audio-play-toggle")

      Text(Self.format(scrubValue ?? current))
        .themedFont(.caption, monospacedDigit: true)
        .foregroundStyle(theme.secondaryText)
        .frame(minWidth: 38, alignment: .trailing)

      Slider(
        value: Binding(
          get: { scrubValue ?? current },
          set: { scrubValue = $0 }
        ),
        in: 0...max(duration, 0.1),
        onEditingChanged: { editing in
          guard !editing, let target = scrubValue else { return }
          player?.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
          current = target
          scrubValue = nil
          if isPlaybackEnded, target < duration - 0.5 { isPlaybackEnded = false }
        }
      )
      .tint(theme.accent)
      .controlSize(.small)
      .disabled(duration <= 0)
      .accessibilityLabel("播放进度")

      Text(Self.format(duration))
        .themedFont(.caption, monospacedDigit: true)
        .foregroundStyle(theme.secondaryText)
        .frame(minWidth: 38, alignment: .leading)

      Button {
        let index = (Self.rates.firstIndex(of: rate) ?? 0) + 1
        rate = Self.rates[index % Self.rates.count]
        if isPlaying { player?.rate = rate }
      } label: {
        Text(rate == 1 ? "1×" : String(format: "%g×", rate))
          .themedFont(.caption, weight: .medium, monospacedDigit: true)
          .foregroundStyle(rate == 1 ? theme.secondaryText : theme.accent)
          .frame(minWidth: 34)
          .padding(.vertical, 3)
          .background(theme.primaryText.opacity(0.05), in: Capsule())
      }
      .buttonStyle(.plain)
      .help("播放速度")
      .accessibilityIdentifier("history-audio-rate")

      if let onSaveCopy {
        Button(action: onSaveCopy) {
          Image(systemName: "square.and.arrow.down")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(theme.secondaryText)
            .frame(width: 26, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("把这段录音另存一份到别的位置")
        .accessibilityLabel("另存一份")
        .accessibilityIdentifier("history-video-save-local")
      }
    }
    .padding(.horizontal, DesignTokens.Space.md)
    .padding(.vertical, DesignTokens.Space.sm)
    .background(theme.primaryText.opacity(0.035), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        .strokeBorder(theme.hairline, lineWidth: 1)
    )
    .onAppear { attach(player) }
    .onChange(of: player) { _, next in attach(next) }
    .onChange(of: isPlaybackEnded) { _, ended in if ended { isPlaying = false } }
    .onDisappear { detach() }
  }

  private func togglePlay() {
    guard let player else { return }
    if isPlaying {
      player.pause()
    } else {
      if isPlaybackEnded || (duration > 0 && current >= duration - 0.25) {
        player.seek(to: .zero)
        isPlaybackEnded = false
      }
      player.playImmediately(atRate: rate)
    }
  }

  private func attach(_ next: AVPlayer?) {
    guard next !== observedPlayer else { return }
    detach()
    observedPlayer = next
    current = 0
    duration = 0
    guard let next else { return }
    // 没点播放之前时间观察者不会报出总时长，右边会一直是 0:00；直接从音频文件读一次。
    if let asset = next.currentItem?.asset {
      Task { @MainActor in
        if let total = try? await asset.load(.duration).seconds, total.isFinite, total > 0, observedPlayer === next {
          duration = total
        }
      }
    }
    timeObserver = next.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
    ) { time in
      MainActor.assumeIsolated {
        current = max(0, time.seconds.isFinite ? time.seconds : 0)
        isPlaying = next.rate != 0
        if let item = next.currentItem {
          let total = item.duration.seconds
          if total.isFinite, total > 0 { duration = total }
        }
      }
    }
  }

  private func detach() {
    if let timeObserver, let observedPlayer { observedPlayer.removeTimeObserver(timeObserver) }
    timeObserver = nil
    observedPlayer = nil
  }

  static func format(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
    let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
  }
}

private struct PlaybackReplayOverlay: View {
  let player: AVPlayer?
  @Binding var isPlaybackEnded: Bool

  var body: some View {
    if isPlaybackEnded, let player {
      ZStack {
        Color.black.opacity(0.32)
        Button("重新播放") {
          MediaPlaybackRestart.playOrRestart(player)
          isPlaybackEnded = false
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .accessibilityIdentifier("history-video-replay")
      }
    }
  }
}

private struct PlayerSpaceKeyToggle: NSViewRepresentable {
  let player: AVPlayer?
  var onPlaybackEnded: (() -> Void)? = nil
  var onDidRestart: (() -> Void)? = nil

  func makeNSView(context: Context) -> CatcherView { CatcherView() }

  func updateNSView(_ nsView: CatcherView, context: Context) {
    nsView.onPlaybackEnded = onPlaybackEnded
    nsView.onDidRestart = onDidRestart
    nsView.player = player
  }

  final class CatcherView: NSView {
    var onPlaybackEnded: (() -> Void)?
    var onDidRestart: (() -> Void)?
    var player: AVPlayer? {
      didSet { attachEndObserverIfNeeded() }
    }
    private var monitor: Any?
    private var endObserver: NSObjectProtocol?
    private var observedItem: AVPlayerItem?

    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil {
        removeMonitor()
        detachEndObserver()
      } else {
        installMonitor()
        attachEndObserverIfNeeded()
      }
    }

    private func attachEndObserverIfNeeded() {
      let item = player?.currentItem
      guard item !== observedItem else { return }
      detachEndObserver()
      observedItem = item
      guard let item else { return }
      endObserver = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime,
        object: item,
        queue: .main
      ) { [weak self] _ in
        // `queue: .main` 保证在主线程，但闭包本身是 nonisolated——把这条保证写下来。
        MainActor.assumeIsolated { self?.onPlaybackEnded?() }
      }
    }

    private func detachEndObserver() {
      if let endObserver {
        NotificationCenter.default.removeObserver(endObserver)
      }
      endObserver = nil
      observedItem = nil
    }

    private func installMonitor() {
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
        guard let self, let window = self.window, event.window === window else { return event }

        // 点击输入框外的区域时结束输入焦点：搜索框（SwiftUI FocusState）
        // 会一直持有 first responder，点静态内容不会自动交出，空格便
        // 永远打进搜索框而到不了播放器。
        if event.type == .leftMouseDown {
          if let editor = window.firstResponder as? NSText, editor.isEditable {
            let point = window.contentView?.convert(event.locationInWindow, from: nil) ?? .zero
            let hit = window.contentView?.hitTest(point)
            if !(hit is NSText), !(hit is NSTextField), hit !== editor.delegate as? NSView {
              window.makeFirstResponder(nil)
            }
          }
          return event
        }

        guard event.keyCode == 49, // Space
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let player = self.player else { return event }
        // 正在输入的文本框、以及真的把空格当激活键的控件，自己消费空格。
        //
        // 这里不能笼统地放行 NSControl：NSTableView 也是 NSControl 子类，而
        // macOS 上 SwiftUI 的 List 底层正是它。抓取完成后列表刷新、新条目被
        // 选中，first responder 就落在列表上，空格于是被让给滚动视图当翻页
        // 用——屏幕一闪一闪就是不播放，必须先点几下视频把 first responder
        // 抢给 AVPlayerView 才有反应。
        switch window.firstResponder {
        case let text as NSText where text.isEditable:
          // 搜索框空着只是叼着光标（macOS 会把窗口里第一个文本控件设成
          // initialFirstResponder），此时空格的意图是播放而不是打字。真在
          // 输入的搜索词仍旧能正常敲空格。
          if text.string.isEmpty { break }
          return event
        case is NSButton, is NSTextField, is NSComboBox,
             is NSPopUpButton, is NSSegmentedControl: return event
        default: break
        }
        let wasAtEnd = MediaPlaybackRestart.isAtEnd(
          currentTime: player.currentTime(),
          duration: player.currentItem?.duration ?? .invalid
        )
        MediaPlaybackRestart.playOrRestart(player)
        if wasAtEnd { self.onDidRestart?() }
        return nil
      }
    }

    private func removeMonitor() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }
  }
}

/// 读过的视频尺寸和封面留在内存里。切回看过的一条时第一帧就是成品，不再先闪一块
/// 黑底「正在读取视频尺寸…」、再闪一帧黑画面才换成封面（2026-10-04 走查：切到「视频」
/// 分区，1.5 秒里详情区换了四个样子）。
@MainActor enum VideoCardMemory {
  static var geometry: [URL: PlaybackSurfaceGeometry] = [:]
  static let posters: NSCache<NSURL, NSImage> = {
    let cache = NSCache<NSURL, NSImage>()
    cache.countLimit = 40
    return cache
  }()
}

/// 拆出本文件后不再是 file-private —— 使用方 HistoryContentView 已不同文件。
struct HistoryVideoPlayerCard: View {
  // 错误色走主题，理由同其它视图：写死 .red 在低对比与高对比主题上都不成立。
  @Environment(\.appTheme) private var appTheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let fileURL: URL
  let media: MediaAsset?
  let taskID: TaskID
  var model: HistoryViewModel
  @State private var player: AVPlayer?
  @State private var surfaceGeometry: PlaybackSurfaceGeometry = .loading
  /// 既有版式按"有尺寸/没尺寸"分支，这里保持它的语义不变。
  private var videoDisplaySize: CGSize? { surfaceGeometry.displaySize }
  @State private var videoGeometryTask: Task<Void, Never>?
  @State private var saveFeedback: String?
  @State private var saveFeedbackTask: Task<Void, Never>?
  @State private var isSaveFailurePresented = false
  @State private var isPlaybackEnded = false
  @ObservedObject private var cinema = VideoCinemaController.shared
  @ObservedObject private var mini = MiniVideoPlayerController.shared
  @State private var isHoveringVideo = false
  /// 封面：视频十分之一处的一帧，播放前盖在播放器上（2026-10-04 走查：很多视频从黑场淡入，
  /// 首帧是一整块黑，35 分钟的视频在页面上就是一个黑框）。一开始播放就撤掉。
  @State private var posterImage: NSImage?
  @State private var hasStartedPlayback = false
  @State private var posterTask: Task<Void, Never>?

  /// 本卡的播放器正被影院 overlay 放大：卡内显示占位，避免双重渲染。
  private var isInCinema: Bool { cinema.isPresenting(player: player) }
  /// 正在右上角小窗里播：卡内同样只留占位。
  private var isInMini: Bool { mini.isShowing(player: player) }
  private var miniOwnerID: String { "\(taskID.rawValue)|\(fileURL.path)" }

  init(fileURL: URL, media: MediaAsset?, taskID: TaskID, model: HistoryViewModel) {
    self.fileURL = fileURL
    self.media = media
    self.taskID = taskID
    self.model = model
    _surfaceGeometry = State(initialValue: VideoCardMemory.geometry[fileURL] ?? .loading)
    _posterImage = State(initialValue: VideoCardMemory.posters.object(forKey: fileURL as NSURL))
  }

  @ViewBuilder private var posterOverlay: some View {
    if let posterImage, !hasStartedPlayback {
      ZStack {
        Image(nsImage: posterImage)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color.black)
        Image(systemName: "play.fill")
          .font(.system(size: 22, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 60, height: 60)
          .background(.black.opacity(0.5), in: Circle())
      }
      .contentShape(Rectangle())
      .onTapGesture {
        hasStartedPlayback = true
        player?.play()
      }
      .help("播放")
      .accessibilityLabel("播放")
      .accessibilityAddTraits(.isButton)
      .accessibilityIdentifier("history-video-poster")
      .transition(.opacity)
    }
  }

  /// 取视频十分之一处（最多第 30 秒）的一帧当封面；整段很短或取不到就不盖。
  private func loadPoster(_ url: URL) {
    posterTask?.cancel()
    posterImage = VideoCardMemory.posters.object(forKey: url as NSURL)
    hasStartedPlayback = false
    guard posterImage == nil else { return }
    posterTask = Task { @MainActor in
      let asset = AVURLAsset(url: url)
      guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 4 else { return }
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 1600, height: 1600)
      generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
      generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
      let at = CMTime(seconds: min(30, duration.seconds * 0.1), preferredTimescale: 600)
      guard let frame = try? await generator.image(at: at).image, !Task.isCancelled else { return }
      // 一打开就点了播放（或按了空格）的，不再补盖封面。
      guard player?.timeControlStatus != .playing, (player?.currentTime().seconds ?? 0) < 0.5 else { return }
      let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
      VideoCardMemory.posters.setObject(image, forKey: url as NSURL)
      posterImage = image
    }
  }

  private func updateMiniPlayer(cardVisible: Bool) {
    guard let player, let videoDisplaySize else { return }
    if cardVisible {
      mini.hide(ownerID: miniOwnerID)
    } else if player.timeControlStatus == .playing, !isInCinema {
      mini.show(
        player: player,
        aspectRatio: VideoDisplayGeometry.aspectRatio(displaySize: videoDisplaySize),
        ownerID: miniOwnerID
      )
    }
  }

  /// 视频右上角、悬停才出现的两个小按钮：另存一份（文件）、放大（观看）。
  /// 原来在视频下面单独占一行（2026-10-04 详情页精简）。
  @ViewBuilder private var videoCornerActions: some View {
    if let videoDisplaySize, player != nil, isHoveringVideo || saveFeedback != nil {
      HStack(spacing: 6) {
        if let saveFeedback {
          Label(saveFeedback, systemImage: "checkmark.circle.fill")
            .themedFont(.caption, weight: .medium)
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.55), in: Capsule())
            .accessibilityIdentifier("history-video-save-feedback")
        }
        if isHoveringVideo {
          Button("另存一份", systemImage: "square.and.arrow.down", action: saveToLocalFile)
            .buttonStyle(VideoCornerButtonStyle())
            .disabled(!LocalMediaExport.isSupportedLocalFile(fileURL))
            .help("把这段视频另存一份到别的位置")
            .accessibilityIdentifier("history-video-save-local")
          Button {
            guard let player else { return }
            cinema.present(
              player: player,
              aspectRatio: VideoDisplayGeometry.aspectRatio(displaySize: videoDisplaySize)
            )
          } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }
            .buttonStyle(VideoCornerButtonStyle())
            .help("双击视频也可放大")
            .accessibilityIdentifier("history-video-cinema")
            .accessibilityLabel("放大")
        }
      }
      .padding(8)
      .transition(.opacity)
    }
  }

  private var spaceKeyToggle: PlayerSpaceKeyToggle {
    PlayerSpaceKeyToggle(
      player: player,
      onPlaybackEnded: { isPlaybackEnded = true },
      onDidRestart: { isPlaybackEnded = false }
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      // 这张卡只管播放和文件。时长、体积写进标题下面那行来源信息（2026-10-04 详情页精简：
      // 原来这里单独一行，正文前面叠了九层）；转写和总结、翻译一起在正文表头。
      playerSurface
        // 滚出可视区还在播：交给正文区右上角的小窗接着放（见 MiniVideoPlayerController）。
        .onScrollVisibilityChange(threshold: 0.15) { visible in
          updateMiniPlayer(cardVisible: visible)
        }

      // 纯音频的「另存一份」在播放条最右端；存好后在这里短暂说一声。
      if videoDisplaySize == nil, let saveFeedback {
        Label(saveFeedback, systemImage: "checkmark.circle.fill")
          .themedFont(.caption, weight: .medium)
          .foregroundStyle(appTheme.success)
          .accessibilityIdentifier("history-video-save-feedback")
      }
    }
    .onAppear {
      if player == nil {
        player = AVPlayer(url: fileURL)
      }
      isPlaybackEnded = false
      loadVideoGeometry(fileURL)
      loadPoster(fileURL)
    }
    .onChange(of: fileURL) { oldURL, newURL in
      if isInCinema { cinema.dismiss() }
      mini.release(ownerID: "\(taskID.rawValue)|\(oldURL.path)")
      // 换了一条：鼠标不一定动过，悬停状态不能从上一条带过来。
      isHoveringVideo = false
      player?.pause()
      player = AVPlayer(url: newURL)
      isPlaybackEnded = false
      loadVideoGeometry(newURL)
      loadPoster(newURL)
    }
    // 阅读区点了时间码：把播放位置跳过去。
    //
    // 请求走 ViewModel 中转——播放器是这张卡的 `@State`，阅读区够不到它。
    // `MediaSeekRequest` 每次带一个新 id，所以连点同一个时间码也会触发；
    // 只比秒数的话第二次点击值没变，`onChange` 不响应，表现成「点了没反应」。
    // 空格、点时间码等别的方式开始播放时也撤掉封面。
    .onReceive(
      (player?.publisher(for: \.timeControlStatus).eraseToAnyPublisher()
        ?? Empty<AVPlayer.TimeControlStatus, Never>().eraseToAnyPublisher())
        .receive(on: DispatchQueue.main)
    ) { status in
      guard status == .playing, !hasStartedPlayback else { return }
      withAnimation(DesignTokens.Motion.resolved(DesignTokens.Motion.quick, reduceMotion: reduceMotion)) {
        hasStartedPlayback = true
      }
    }
    .onChange(of: model.mediaSeekRequest) { _, request in
      hasStartedPlayback = true
      guard let request, let player else { return }
      let time = CMTime(seconds: request.seconds, preferredTimescale: 600)
      Task { await MediaPlaybackRestart.seek(player, to: time) }
    }
    .onDisappear {
      if isInCinema { cinema.dismiss() }
      mini.release(ownerID: miniOwnerID)
      player?.pause()
      posterTask?.cancel()
      videoGeometryTask?.cancel()
      videoGeometryTask = nil
      saveFeedbackTask?.cancel()
      saveFeedbackTask = nil
    }
    .alert("无法保存视频", isPresented: $isSaveFailurePresented) {
      Button("知道了", role: .cancel) {}
    } message: {
      Text("原本机视频没有被改动。请检查保存位置的权限或可用空间后重试。")
    }
  }

  @MainActor
  private func saveToLocalFile() {
    guard LocalMediaExport.isSupportedLocalFile(fileURL) else {
      isSaveFailurePresented = true
      return
    }

    let panel = NSSavePanel()
    panel.title = "另存一份视频"
    panel.prompt = "保存"
    panel.nameFieldStringValue = fileURL.lastPathComponent
    panel.allowedContentTypes = [LocalMediaExport.contentType(for: fileURL)]
    panel.allowsOtherFileTypes = false
    panel.canCreateDirectories = true
    panel.isExtensionHidden = false

    guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

    do {
      try LocalMediaExport.copyLocalFile(from: fileURL, to: destinationURL)
      saveFeedbackTask?.cancel()
      saveFeedback = "已保存"
      saveFeedbackTask = Task { @MainActor in
        do {
          try await Task.sleep(nanoseconds: 2_200_000_000)
        } catch {
          return
        }
        guard !Task.isCancelled else { return }
        saveFeedback = nil
        saveFeedbackTask = nil
      }
    } catch {
      isSaveFailurePresented = true
    }
  }

  @ViewBuilder private var playerSurface: some View {
    if let videoDisplaySize {
      if isInCinema || isInMini {
        // 影院放大或小窗播放期间，卡内显示占位；播放器只存在于 overlay。
        // 空格监视器保留在占位上，影院里空格依旧切换同一个播放器。
        RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
          .fill(Color.black.opacity(0.85))
          .aspectRatio(VideoDisplayGeometry.aspectRatio(displaySize: videoDisplaySize), contentMode: .fit)
          .frame(
            maxWidth: VideoDisplayGeometry.inlineMaximumWidth(displaySize: videoDisplaySize),
            maxHeight: VideoDisplayGeometry.inlineMaximumHeight,
            alignment: .leading
          )
          .background(spaceKeyToggle.allowsHitTesting(false))
          .overlay {
            VStack(spacing: 6) {
              Image(systemName: "rectangle.on.rectangle").font(.title2).foregroundStyle(.white.opacity(0.7))
              Text(isInCinema ? "正在放大播放…" : "正在小窗播放").themedFont(.caption).foregroundStyle(.white.opacity(0.7))
            }
          }
      } else {
        VideoPlayer(player: player)
          .linkDigestVideoSurface(player: player)
          .aspectRatio(VideoDisplayGeometry.aspectRatio(displaySize: videoDisplaySize), contentMode: .fit)
          // 竖屏视频（9:16）的黑底必须收到视频自身宽度，否则两侧就是死黑边。
          // 横屏仍被阅读区宽度约束，表现与之前一致。
          .frame(
            maxWidth: VideoDisplayGeometry.inlineMaximumWidth(displaySize: videoDisplaySize),
            maxHeight: VideoDisplayGeometry.inlineMaximumHeight,
            alignment: .leading
          )
          .background(Color.black)
          .background(VideoScrollWheelAnchor().allowsHitTesting(false))
          .background(spaceKeyToggle.allowsHitTesting(false))
          .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
              .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
              .allowsHitTesting(false)
          )
          .overlay {
            PlaybackReplayOverlay(player: player, isPlaybackEnded: $isPlaybackEnded)
          }
          .overlay { posterOverlay }
          // 按钮挂在视频自己的框上：竖屏视频收窄后也贴着视频右上角，不会甩到阅读区右边。
          .overlay(alignment: .topTrailing) { videoCornerActions }
          .onHover { hovering in
            withAnimation(DesignTokens.Motion.resolved(DesignTokens.Motion.quick, reduceMotion: reduceMotion)) {
              isHoveringVideo = hovering
            }
          }
          .videoCinemaDoubleClick {
            guard let player else { return }
            cinema.present(
              player: player,
              aspectRatio: VideoDisplayGeometry.aspectRatio(displaySize: videoDisplaySize)
            )
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityIdentifier("history-video-player")
      }
    } else if surfaceGeometry == .loading {
      // 本机文件读尺寸通常几十毫秒：占位只是一块浅底，不写字、不铺黑，
      // 免得每次打开视频都先闪一块黑框和一行「正在读取」。
      RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        .fill(Color.primary.opacity(0.05))
        .frame(height: 220)
        .accessibilityLabel("正在读取视频尺寸")
        .accessibilityIdentifier("history-video-geometry-placeholder")
    } else {
      // 没有画面可显示时给一条可播放的音频条，而不是继续转圈。转写照常可用，
      // 它本来就只需要声音。
      VStack(alignment: .leading, spacing: 8) {
        // 本来就是录音时不必解释「没有画面」（2026-09-23）；只有读不出画面的视频才说明一句。
        if surfaceGeometry != .audioOnly {
          Label("读不出画面，仅按声音播放", systemImage: "waveform")
            .themedFont(.callout)
            .foregroundStyle(.secondary)
        }
        // 纯音频不用系统视频控件：那条 64pt 的黑底条在白色阅读页上是整页最重的一块
        //（2026-09-23）。换成跟主题走的浅色播放条，播完直接回到可重播状态。
        LightAudioPlaybackBar(
          player: player, theme: appTheme, isPlaybackEnded: $isPlaybackEnded,
          onSaveCopy: LocalMediaExport.isSupportedLocalFile(fileURL) ? { saveToLocalFile() } : nil
        )
          .background(spaceKeyToggle.allowsHitTesting(false))
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityIdentifier("history-audio-only-player")
    }
  }

  /// 必须落到一个确定状态。旧实现在拿不到视频轨时直接 return，界面就永远停在
  /// "正在读取视频尺寸…"——纯音轨的媒体每次都会这样。
  private func loadVideoGeometry(_ url: URL) {
    videoGeometryTask?.cancel()
    if let known = VideoCardMemory.geometry[url] {
      surfaceGeometry = known
      return
    }
    surfaceGeometry = .loading
    videoGeometryTask = Task { @MainActor in
      let asset = RemotePlaybackAsset.make(url: url)
      var videoTrack: (naturalSize: CGSize, preferredTransform: CGAffineTransform)?
      if let track = try? await asset.loadTracks(withMediaType: .video).first,
         let naturalSize = try? await track.load(.naturalSize),
         let preferredTransform = try? await track.load(.preferredTransform) {
        videoTrack = (naturalSize, preferredTransform)
      }
      let hasAudioTrack = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
      guard !Task.isCancelled else { return }
      let geometry = VideoDisplayGeometry.surfaceGeometry(
        videoTrack: videoTrack,
        hasAudioTrack: hasAudioTrack
      )
      VideoCardMemory.geometry[url] = geometry
      surfaceGeometry = geometry
    }
  }

  static func formatByteSize(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
  }

  /// 「4:18:26」「2:17」。原来一律写分钟，四小时的课程显示成「258:26」，要心算才知道多长。
  static func formatDuration(_ seconds: Double) -> String {
    // 向下取整，和播放条右端的总时长同一个写法：原来四舍五入，标题下写 15:46、播放条写 15:45（2026-10-04 走查）。
    let total = max(0, Int(seconds.isFinite ? seconds.rounded(.down) : 0))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let remainder = total % 60
    return hours > 0
      ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
      : String(format: "%d:%02d", minutes, remainder)
  }

  /// 标题下面那行来源信息里的媒体一段：「4:18:26 · 1.11 GB 原文件」。
  /// 导入的本机文件只记了位置（有书签），没复制进汲作：写「原文件」，免得以为又占了一份硬盘。
  static func bylineText(for media: MediaAsset?) -> String? {
    guard let media else { return nil }
    var parts: [String] = []
    if let duration = media.durationSeconds, duration > 0 { parts.append(formatDuration(duration)) }
    if media.byteSize > 0 {
      parts.append(formatByteSize(media.byteSize) + (media.fileBookmark != nil ? " 原文件" : " 已存本机"))
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

/// Streaming video card for persisted browser captures whose V2 media
/// descriptor was mapped to `CaptureMedia`. Plays the ephemeral HTTPS URL
/// without requiring a local download. If the URL has expired or playback
/// fails, the user can reopen the source page in the browser.
private struct HistoryStreamingMediaCard: View {
  @Environment(\.appTheme) private var appTheme
  let media: CaptureMedia
  let sourceURL: String
  var model: HistoryViewModel
  @StateObject private var playback = RemotePreviewPlayerController()
  @State private var videoDisplaySize: CGSize?
  @State private var videoGeometryTask: Task<Void, Never>?
  @State private var playerStatusTask: Task<Void, Never>?
  @State private var playbackFailed = false
  @State private var isPlaybackEnded = false
  @ObservedObject private var cinema = VideoCinemaController.shared

  /// 本卡的播放器正被影院 overlay 放大：卡内显示占位，避免双重渲染。
  private var isInCinema: Bool { cinema.isPresenting(player: playback.player) }

  private var streamingAspectRatio: CGFloat {
    videoDisplaySize.map { VideoDisplayGeometry.aspectRatio(displaySize: $0) } ?? (16.0 / 9.0)
  }

  private var videoURL: URL? {
    guard let url = URL(string: media.videoURL),
          url.scheme?.lowercased() == "https" else { return nil }
    return url
  }

  private var companionAudioURL: URL? {
    guard let raw = media.companionAudioURL,
          let url = URL(string: raw),
          url.scheme?.lowercased() == "https" else { return nil }
    return url
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Label("视频速览", systemImage: "play.rectangle.fill")
          .themedFont(.headline)
        Text("联网播放")
          .themedFont(.caption, weight: .medium)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Color.secondary.opacity(0.1), in: Capsule())
        Spacer(minLength: 0)
        if let author = media.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
          Text(author).themedFont(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        if let durationSeconds = media.durationSeconds, durationSeconds > 0 {
          Text(Self.formatDuration(durationSeconds))
            .themedFont(.caption, monospacedDigit: true)
            .foregroundStyle(.secondary)
        }
      }

      if playbackFailed {
        VStack(alignment: .leading, spacing: 6) {
          Label("没能播放，播放地址可能过期了。", systemImage: "exclamationmark.triangle.fill")
            .themedFont(.caption, weight: .medium)
            .foregroundStyle(appTheme.warning)
          HStack(spacing: 8) {
            Button(HistorySessionMediaPresentation.openSourceActionTitle, action: openInBrowser)
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
            DisclosureGroup(HistorySessionMediaPresentation.technicalDetailsTitle) {
              Text("播放地址只在保存当时有效，不会存进资料库；重新打开\(ProductDisplay.name)或地址过期后，请回到浏览器重新保存。")
                .themedFont(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }
            .themedFont(.caption2)
            .foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("history-video-streaming-failed")
      } else if videoURL != nil {
        if isInCinema {
          // 影院放大期间，卡内显示占位；播放器只存在于 overlay。
          RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            .fill(Color.black.opacity(0.85))
            .aspectRatio(streamingAspectRatio, contentMode: .fit)
            .frame(
              maxWidth: VideoDisplayGeometry.inlineMaximumHeight * streamingAspectRatio,
              maxHeight: VideoDisplayGeometry.inlineMaximumHeight,
              alignment: .leading
            )
            .background(
              PlayerSpaceKeyToggle(
                player: playback.player,
                onPlaybackEnded: { isPlaybackEnded = true },
                onDidRestart: { isPlaybackEnded = false }
              ).allowsHitTesting(false)
            )
            .overlay {
              VStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle").font(.title2).foregroundStyle(.white.opacity(0.7))
                Text("正在放大播放…").themedFont(.caption).foregroundStyle(.white.opacity(0.7))
              }
            }
        } else {
          VideoPlayer(player: playback.player)
            .linkDigestVideoSurface(player: playback.player)
            .aspectRatio(streamingAspectRatio, contentMode: .fit)
            .frame(
              maxWidth: VideoDisplayGeometry.inlineMaximumHeight * streamingAspectRatio,
              maxHeight: VideoDisplayGeometry.inlineMaximumHeight,
              alignment: .leading
            )
            .background(Color.black)
            .background(VideoScrollWheelAnchor().allowsHitTesting(false))
            .background(
              PlayerSpaceKeyToggle(
                player: playback.player,
                onPlaybackEnded: { isPlaybackEnded = true },
                onDidRestart: { isPlaybackEnded = false }
              ).allowsHitTesting(false)
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            .overlay {
              PlaybackReplayOverlay(player: playback.player, isPlaybackEnded: $isPlaybackEnded)
            }
            .videoCinemaDoubleClick {
              guard let player = playback.player else { return }
              cinema.present(player: player, aspectRatio: streamingAspectRatio)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("history-video-streaming-player")
        }
      }

      HStack(spacing: 10) {
        Button("打开原页面", action: openInBrowser)
          .buttonStyle(.bordered)
          .controlSize(.small)
          .accessibilityIdentifier("history-video-streaming-open-browser")
        Spacer(minLength: 0)
        // 「放大」是所有视频卡的固定能力。
        if let player = playback.player, !playbackFailed, !isInCinema {
          Button {
            cinema.present(player: player, aspectRatio: streamingAspectRatio)
          } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }
            .buttonStyle(.link)
            .themedFont(.caption)
            .help("双击视频也可放大")
            .accessibilityIdentifier("history-video-streaming-cinema")
            .accessibilityLabel("放大")
        }
      }
    }
    .padding(14)
    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
    )
    .onAppear {
      if let url = videoURL {
        playback.prepare(url: url, companionAudioURL: companionAudioURL)
        loadVideoGeometry(url)
        monitorPlayerStatus()
      }
    }
    .onDisappear {
      if isInCinema { cinema.dismiss() }
      // 这里原本是 release()，而 release() 会 parkedPlayers.removeAll()。
      // 切换历史条目必然触发 onDisappear，于是那份 4 条驻留缓存每次都被清空，
      // 切回来还得重连——驻留等于没做。park 只收起当前这个，保留其余。
      playback.parkAndIdle()
      videoGeometryTask?.cancel()
      videoGeometryTask = nil
      playerStatusTask?.cancel()
      playerStatusTask = nil
    }
  }

  private func openInBrowser() {
    if let url = URL(string: sourceURL) {
      NSWorkspace.shared.open(url)
    }
  }

  private func loadVideoGeometry(_ url: URL) {
    videoGeometryTask?.cancel()
    videoGeometryTask = Task { @MainActor in
      let asset = RemotePlaybackAsset.make(url: url)
      guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let naturalSize = try? await track.load(.naturalSize),
            let preferredTransform = try? await track.load(.preferredTransform),
            !Task.isCancelled else { return }
      let displaySize = VideoDisplayGeometry.displaySize(
        naturalSize: naturalSize,
        preferredTransform: preferredTransform
      )
      guard displaySize.width > 0, displaySize.height > 0 else { return }
      videoDisplaySize = displaySize
    }
  }

  private func monitorPlayerStatus() {
    playerStatusTask?.cancel()
    // 与详情卡同一策略：prepare 窗口短轮询，item 就位后事件驱动挂起，
    // 不再在 ready 稳态下每 300ms 唤醒主线程。
    playerStatusTask = Task { @MainActor in
      while !Task.isCancelled {
        // 准备阶段就失败时 player 一直是 nil：原来这里会每 50ms 醒一次、只要卡片
        // 还在屏幕上就永远醒下去（空闲时主线程每秒 20 次唤醒），界面也一直停在
        // 加载态。和详情卡同一个判断：失败就停，并把失败说出来。
        if case .failed = playback.preparePhase {
          playbackFailed = true
          return
        }
        guard let item = playback.player?.currentItem else {
          try? await Task.sleep(nanoseconds: 50_000_000)
          continue
        }
        switch await playback.observePlaybackOutcome(of: item) {
        case .failed:
          if playback.fallbackToLegacyIfNeeded() {
            continue
          }
          playbackFailed = true
          return
        case .reanchor:
          continue
        }
      }
    }
  }

  private static func formatDuration(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let minutes = total / 60
    let remainder = total % 60
    return String(format: "%d:%02d", minutes, remainder)
  }
}

/// Geometry-only helper so rotation and fit behavior can be tested without AVKit.
/// 播放面的几何状态。**只有音轨的媒体读不出画面尺寸**——B 站的 DASH 把画面和
/// 声音拆成两条流，抓取拿到的是声音那条——所以"没有画面"必须与"仍在读取"分开，

/// Copies an already-cached local video to a user-selected destination. This
/// component deliberately has no remote URL or downloader responsibility.
///
/// 本机导入的音视频引用的是原文件（2026-09-29），后缀不再只有 mp4/mov：
/// mp3、wav、m4v… 也要能播、能转写、能另存一份。
enum LocalMediaExport {
  private static let allowedExtensions: Set<String> = LocalFileImportReader.mediaExtensions.union(["mp4", "mov", "m4a"])

  static func contentType(for url: URL) -> UTType {
    switch url.pathExtension.lowercased() {
    case "mov": .quickTimeMovie
    case "mp4": .mpeg4Movie
    case let ext: UTType(filenameExtension: ext) ?? .data
    }
  }

  static func isSupportedLocalFile(
    _ url: URL,
    fileManager: FileManager = .default
  ) -> Bool {
    guard url.isFileURL,
          allowedExtensions.contains(url.pathExtension.lowercased()) else { return false }
    var isDirectory: ObjCBool = false
    return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
  }

  static func copyLocalFile(
    from sourceURL: URL,
    to destinationURL: URL,
    fileManager: FileManager = .default
  ) throws {
    let sourceExtension = sourceURL.pathExtension.lowercased()
    guard isSupportedLocalFile(sourceURL, fileManager: fileManager),
          destinationURL.isFileURL,
          destinationURL.pathExtension.lowercased() == sourceExtension else {
      throw CocoaError(.fileReadUnsupportedScheme)
    }

    let source = sourceURL.standardizedFileURL
    let destination = destinationURL.standardizedFileURL
    guard source != destination else { return }

    let temporaryURL = destination.deletingLastPathComponent().appendingPathComponent(
      ".linkdigest-export-\(UUID().uuidString).\(destination.pathExtension)"
    )
    defer { try? fileManager.removeItem(at: temporaryURL) }

    try fileManager.copyItem(at: source, to: temporaryURL)
    if fileManager.fileExists(atPath: destination.path) {
      _ = try fileManager.replaceItemAt(destination, withItemAt: temporaryURL)
    } else {
      try fileManager.moveItem(at: temporaryURL, to: destination)
    }
  }
}

/// 视频角上的小按钮：半透明黑底白字，压在任何画面上都看得清。
struct VideoCornerButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .labelStyle(.titleAndIcon)
      .themedFont(.caption, weight: .medium)
      .foregroundStyle(.white)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(.black.opacity(configuration.isPressed ? 0.75 : 0.55), in: Capsule())
      .contentShape(Capsule())
  }
}
