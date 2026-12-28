import AppKit
import Combine
import CryptoKit
import Foundation
import LinkDigestMCPKit
import SwiftUI
import LinkDigestAdapters
import LinkDigestCore

protocol ClipboardReading: Sendable { func string() -> String? }

struct NSPasteboardClipboardReader: ClipboardReading {
  func string() -> String? { NSPasteboard.general.string(forType: .string) }
}

enum ManualLinkState: Equatable { case idle, fetching, saving, failed(String) }

/// 「添加网页链接」里对自动模型调用的事前说明。
///
/// 这里按真正会发出的远程步骤计数，不能再把「自动总结」当成整条自动管线的
/// 同义词：总结和脑图同时打开时就是两次独立调用。视频转写后的文稿整理取决于
/// 页面有没有媒体，因此单独写成条件项，不拿一个看似精确的数字误导用户。
struct AutomaticModelCallDisclosure: Equatable {
  let autoSummarize: Bool
  let autoMindMap: Bool
  let mayAutoTidyVideoTranscript: Bool

  var message: String? {
    var steps: [String] = []
    if autoSummarize { steps.append("总结") }
    if autoMindMap { steps.append("脑图") }

    var parts: [String] = []
    if !steps.isEmpty {
      parts.append(
        "添加后将自动保存并执行\(steps.joined(separator: "、"))，预计产生 \(steps.count) 次模型调用。"
      )
    }
    if mayAutoTidyVideoTranscript {
      parts.append("如果链接包含视频并完成自动转写，文稿整理还会额外产生 1 次模型调用。")
    }
    guard !parts.isEmpty else { return nil }
    parts.append("可在设置的「处理流程」里关闭。")
    return parts.joined()
  }
}

/// Normalizes text the user explicitly submits into one web URL.
///
/// Sharing sheets often copy a sentence plus one link (Douyin is a common
/// example). Accepting that explicit input is different from automatically
/// surfacing arbitrary clipboard text: `safeClipboardSuggestion` below remains
/// deliberately strict and still accepts only a clipboard value that is itself
/// an HTTPS URL.
enum ExplicitWebLinkInput {
  /// 句尾标点不属于 URL。
  ///
  /// 从中文正文里复制链接时，末尾常带一个「。」或「，」。`URL(string:)` 会把它
  /// 百分号编码后照单全收——`…/claude-code。` 变成 `…/claude-code%E3%80%82`，
  /// scheme 和 host 都合法，于是「直接命中」这条路径把它当成有效链接放过去，
  /// 抓取时才报「网页暂时无法打开」，而错在多了一个字符。
  ///
  /// 不剥右括号和右方括号：Wikipedia 这类地址里它们是路径的一部分。
  private static let trailingSentencePunctuation = CharacterSet(charactersIn: "。，、；：！？…·．,;:!?\"'“”‘’「」『』《》〉·")

  static func singleURL(from rawValue: String) -> URL? {
    var trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    while let last = trimmed.unicodeScalars.last,
          trailingSentencePunctuation.contains(last) {
      trimmed = String(trimmed.unicodeScalars.dropLast())
    }
    guard !trimmed.isEmpty else { return nil }
    // 「整串就是一个裸链接」才走直接命中。
    //
    // 这里原来只做 `validatedWebURL(trimmed)`，而 `URL(string:)` 会把空白和汉字
    // 百分号编码后照单全收——「链接 + 换行 + 一整句中文」整段都能通过 scheme 与
    // host 校验，于是根本走不到下面那条按词边界识别的 detector 路径，抓取时才报
    // 「网页暂时无法打开」。
    //
    // 判据只看空白，不看汉字：原样汉字既可能是被吞进来的正文，也可能是路径本身
    // （中文维基那种）。而「整串没有任何空白」说明这是刻意粘进来的一个地址，
    // 此时汉字该原样保留；一旦出现空白就说明周围还有别的字，交给 detector 按词
    // 边界切，那条路径再负责把紧贴的中文正文截掉。
    let containsWhitespace = trimmed.unicodeScalars.contains {
      CharacterSet.whitespacesAndNewlines.contains($0)
    }
    if !containsWhitespace, let direct = validatedWebURL(trimmed) { return direct }

    let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
    guard let detector = try? NSDataDetector(
      types: NSTextCheckingResult.CheckingType.link.rawValue
    ) else { return nil }

    var unique: [String: URL] = [:]
    detector.enumerateMatches(in: trimmed, options: [], range: range) { match, _, _ in
      guard let match, let detected = match.url else { return }
      // 中文紧跟在链接后面而中间没有空格时，NSDataDetector 会把正文一起吃进去：
      // `…/vibe-hub-skill帮我安装` 整串被当成一个链接，百分号编码后 scheme 和
      // host 仍然合法，于是一路放行到抓取才报「网页暂时无法打开」。
      //
      // 换行或空格分隔时它是对的，所以这里只处理「紧贴」这一种。
      let candidate: URL = {
        guard let matchRange = Range(match.range, in: trimmed) else { return detected }
        let raw = String(trimmed[matchRange])
        let cut = Self.truncatedAtRawCJK(raw)
        guard cut != raw, let trimmedURL = validatedWebURL(cut) else { return detected }
        return trimmedURL
      }()
      guard let url = validatedWebURL(candidate.absoluteString) else { return }
      unique[url.absoluteString] = url
    }
    guard unique.count == 1 else { return nil }
    return unique.values.first
  }

  /// 在第一个**未编码**的中日韩字符处截断。
  ///
  /// 判据是「原样的汉字」而不是「任何汉字」：从浏览器地址栏复制中文维基这类地址，
  /// 拿到的是 `%E7%BC%96%E7%A8%8B…` 这种百分号编码形式，不受影响；而中文正文
  /// 紧跟链接时是原样汉字，那几乎一定是句子而不是路径。
  ///
  /// 代价是手打的原样中文 URL 会被截短。这种输入本来就不常见，且真要抓时把地址
  /// 从浏览器复制一次即可；反过来放过它，则每次中文紧贴链接都会静默抓失败。
  static func truncatedAtRawCJK(_ value: String) -> String {
    var result = String.UnicodeScalarView()
    for scalar in value.unicodeScalars {
      if isRawCJK(scalar) { break }
      result.append(scalar)
    }
    return String(result)
  }

  private static func isRawCJK(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3000...0x303F,   // CJK 标点
         0x3040...0x30FF,   // 假名
         0x3400...0x4DBF,   // 扩展 A
         0x4E00...0x9FFF,   // 基本汉字
         0xAC00...0xD7AF,   // 谚文
         0xF900...0xFAFF,   // 兼容汉字
         0xFF00...0xFFEF,   // 全角形式
         0x20000...0x2FA1F: // 扩展 B 及以后
      return true
    default:
      return false
    }
  }

  private static func validatedWebURL(_ value: String) -> URL? {
    guard let url = URL(string: value),
          ["http", "https"].contains(url.scheme?.lowercased()),
          let host = url.host, !host.isEmpty
    else { return nil }
    return url
  }
}

struct ClipboardLinkSuggestion: Equatable {
  let canonicalURL: String
  let host: String

  var displayURL: String { canonicalURL }
}

enum RemoteMarkdownImageStagingPolicy {
  static let minimumProseCharacterCount = 40

  static func isSubstantiveWeChatArticle(platform: String?, markdown: String) -> Bool {
    guard platform == "wechat" else { return false }
    var prose = MarkdownNoteFrontmatter.parse(markdown).body
    for pattern in [
      #"!\[[^\]]*\]\([^)]*\)"#,
      #"<img\b[^>]*>"#,
      #"https?://[^\s)>]+"#,
    ] {
      prose = prose.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
    }
    let visibleCount = prose.unicodeScalars.count { CharacterSet.alphanumerics.contains($0) }
    return visibleCount >= minimumProseCharacterCount
  }

  /// 抖音图文帖（无视频 media，正文内联远程图片）需要下载图片；
  /// 抖音视频帖（有 media）不下载正文图片，避免刮到无关缩略图。
  static func isDouyinImagePost(_ document: CapturedDocument) -> Bool {
    guard document.platform == "douyin", document.media == nil else { return false }
    return document.text.range(of: #"!\[[^\]]*\]\(https?://[^)]*douyinpic\.com/"#, options: .regularExpression) != nil
  }

  /// X 帖子的正文图片（含引用推文的配图）都来自 pbs.twimg.com。它们是内容，
  /// 与帖子是否附带视频无关——带视频的推文同样要下载正文图片。
  static func isXPostWithBodyImages(_ document: CapturedDocument) -> Bool {
    guard document.platform == "x" else { return false }
    return document.text.range(
      of: #"!\[[^\]]*\]\(https?://[^)]*pbs\.twimg\.com/"#,
      options: .regularExpression
    ) != nil
  }

  static func allows(_ document: CapturedDocument) -> Bool {
    if document.platform == "douyin" { return isDouyinImagePost(document) }
    if isXPostWithBodyImages(document) { return true }
    guard document.media != nil else { return true }
    return isSubstantiveWeChatArticle(platform: document.platform, markdown: document.text)
  }
}

/// 抓取队列运行期间的系统活动声明。
///
/// 抓取在后台（凌晨自动化、屏幕熄灭、窗口不在前台）时，App Nap 会把进程降到低优先级，
/// WKWebView 的页面加载随之变慢：20 秒的抖音渲染兜底经常就在这个时段差一点没渲染完。
/// 队列有活时声明一次 `.userInitiated`（含阻止空闲睡眠），队列清空立即释放，
/// 不会让一个空队列永久按住系统不休眠。
struct CaptureQueueActivity {
  let begin: @MainActor () -> NSObjectProtocol
  let end: @MainActor (NSObjectProtocol) -> Void

  static let live = CaptureQueueActivity(
    begin: {
      ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated],
        reason: "Saving queued links"
      )
    },
    end: { ProcessInfo.processInfo.endActivity($0) }
  )
}

@MainActor
final class ManualLinkViewModel: ObservableObject {
  @Published var input = ""
  @Published private(set) var state: ManualLinkState = .idle
  @Published var isPresented = false
  @Published private(set) var clipboardSuggestion: ClipboardLinkSuggestion?
  /// 重复链接确认：默认拦截，用户确认「仍要重新抓取」后放行一次。
  @Published var isDuplicatePromptPresented = false
  /// 排队抓取：提交即入队关窗，进度在列表顶部展示。
  @Published private(set) var pendingCaptures: [PendingCapture] = []
  /// 主页导入批次与执行队列分离：执行完成后卡片仍留在原位，可阅读、收起或单项重试。
  @Published private(set) var profileImportBatches: [ProfileImportBatch] = []
  /// 每条批量作品成功提交后才增加。历史界面据此刷新列表与统计，但保持当前阅读。
  @Published private(set) var profileImportCompletionRevision = 0
  /// 内容已入库、但博主归属没写上时的说明。不能把它说成「没保存」。
  @Published private(set) var captureNotice: String?
  /// 浏览器扩展回传的主页候选选择页。只活在内存里，打开不等于已入库。
  @Published private(set) var browserProfileImportToken: BrowserProfileImportToken?
  @Published private(set) var browserProfileImportModel: DouyinProfileImportViewModel?
  @Published private(set) var browserProfileImportConflict: BrowserProfileImportConflict?
  /// 当前可见的导入 sheet。关掉即释放，避免扩展回传再叠一张候选页。
  private(set) weak var activeProfileImportModel: DouyinProfileImportViewModel?

  struct BrowserProfileImportToken: Identifiable, Equatable {
    let id: UUID
  }

  struct BrowserProfileImportConflict: Equatable {
    let currentAuthorID: String
    let incomingAuthorID: String
    let incoming: XProfileCandidatesRequest

    var message: String {
      "正在选择 @\(currentAuthorID) 的作品，勾选尚未保存。换成 @\(incomingAuthorID) 会丢掉当前勾选。"
    }
  }
  /// 博主表或作品关联刚写完。历史界面用它刷新计数和当前博主列表，不经过 ingest 的早到通知。
  @Published private(set) var creatorAssociationRevision = 0

  struct PendingCapture: Identifiable, Equatable {
    enum Phase: Equatable { case queued, fetching, saving, failed(String) }
    let id: UUID
    let urlString: String
    var phase: Phase
    let requestedAction: CaptureRequestedAction?
    let downloadsVideo: Bool
    let suppressesAutomaticEnrichment: Bool
    let creatorID: CreatorID?
    let profileImportBatchID: UUID?
    let profileImportSeed: ProfileImportCandidateSeed?
    /// 保存后按设置条数读评论写进正文（博主批量保存的「同时抓取评论」）。
    /// 不进批次持久化：App 中途重启后续抓的条目只保存正文。
    var includesComments: Bool = false
    /// 失败时的错误码（只用于诊断计数和 MCP 返回，不含链接）。
    var failureCode: String?
    /// 原样重试不会有不同结果（缺访问码、分享链接已失效）：界面不给「重试」，给「换链接」。
    var needsNewLink = false
    /// 这一条正在等浏览器扩展代抓（不是汲作自己在读）。MCP 据此说「正在用浏览器抓取」。
    var isBrowserRelaying = false

    init(
      id: UUID,
      urlString: String,
      phase: Phase,
      requestedAction: CaptureRequestedAction? = nil,
      downloadsVideo: Bool = true,
      suppressesAutomaticEnrichment: Bool = false,
      creatorID: CreatorID? = nil,
      profileImportBatchID: UUID? = nil,
      profileImportSeed: ProfileImportCandidateSeed? = nil
    ) {
      self.id = id
      self.urlString = urlString
      self.phase = phase
      self.requestedAction = requestedAction
      self.downloadsVideo = downloadsVideo
      self.suppressesAutomaticEnrichment = suppressesAutomaticEnrichment
      self.creatorID = creatorID
      self.profileImportBatchID = profileImportBatchID
      self.profileImportSeed = profileImportSeed
    }
  }

  /// 博主导入面板「同时抓取评论」的当前选择；入队时未显式传参就用它。
  var profileImportIncludesComments = false

  private(set) var captureDownloadStatuses: [String: String] = [:]
  private(set) var completedCaptureIDs: [String: TaskID] = [:]

  /// 抓取成败计数。生产用 `.shared`；测试里它是 nil，需要验证时自己传临时目录的实例。
  var outcomeStore: CaptureOutcomeStore? = .shared
  /// 批量/AI 加入的视频下载落地后调用（只传任务编号）。是否自动转写由接收方按用户设置决定。
  var onBatchVideoDownloaded: (@MainActor (TaskID) -> Void)?
  /// 后台补评论落库后通知历史视图刷新当前打开的详情页，使「评论」页签即时出现。
  var onCommentsAttached: (@MainActor (TaskID) -> Void)?

  /// 浏览器代抓。为 nil 时（测试/未接线）抓取失败就是失败，行为与以前一致。
  var browserRelay: (any BrowserCaptureRelaying)?

  private var allowsDuplicateSubmit = false
  private var queueWorker: Task<Void, Never>?
  private var activeCaptureID: UUID?
  private var activeCaptureTask: Task<CurrentCapture, Error>?

  private let captureService: ManualLinkCaptureService
  private let weChatCapture: any WeChatWebCapturing
  private let douyinCapture: (any DouyinWebCapturing)?
  private let clipboard: any ClipboardReading
  private let imageCache: GitHubREADMEImageCache?
  private let imageResources: (any SafeResourceFetching)?
  /// X 用 MSE 播放、正文也是客户端渲染，直接抓 x.com 只会得到 SPA 外壳。
  /// 有解析器时，X 链接改走公开端点取回完整推文。
  private let xResolver: XTweetResolver?
  /// 每次抓取新建一个隐藏网页；为 nil 时（测试）只走 HTML 直读。
  private let makeRenderedCapture: (@MainActor () -> any RenderedPageCapturing)?
  private let onMediaCaptured: ((CaptureMedia, TaskID, ContentSnapshotID, String) async -> Void)?
  private let profileImportJournal: (any ProfileImportBatchJournalStoring)?
  private let captureQueueActivity: CaptureQueueActivity
  /// 笔记写作窗口复用同一个 ingestor：两条路都是「往库里加一条记录」，
  /// 没有理由维护两套落库逻辑。
  private(set) var ingestor: CaptureIngestService?
  private var history: HistoryApplicationService?
  private var task: Task<Void, Never>?
  private var hasCheckedCurrentActivePhase = false
  private var lastClipboardCanonicalURL: String?
  private var lastHandledClipboardCanonicalURL: String?
  private var pendingClipboardSuggestion: ClipboardLinkSuggestion?
  private let defaults: UserDefaults
  private static let ignoredClipboardHashesKey = "capture.ignoredClipboardLinkHashes"
  private static let ignoredClipboardHashLimit = 200

  init(
    captureService: ManualLinkCaptureService = .init(fetcher: ProxyAwareWebPageFetcher()),
    weChatCapture: any WeChatWebCapturing = WeChatWKWebViewCaptureService(),
    douyinCapture: (any DouyinWebCapturing)? = nil,
    clipboard: any ClipboardReading = NSPasteboardClipboardReader(),
    imageCache: GitHubREADMEImageCache? = nil,
    imageResources: (any SafeResourceFetching)? = nil,
    xResolver: XTweetResolver? = nil,
    makeRenderedCapture: (@MainActor () -> any RenderedPageCapturing)? = nil,
    onMediaCaptured: ((CaptureMedia, TaskID, ContentSnapshotID, String) async -> Void)? = nil,
    profileImportJournal: (any ProfileImportBatchJournalStoring)? = nil,
    captureQueueActivity: CaptureQueueActivity = .live,
    userDefaults: UserDefaults = .standard
  ) {
    self.captureService = captureService
    self.weChatCapture = weChatCapture
    self.douyinCapture = douyinCapture
    self.clipboard = clipboard
    self.imageCache = imageCache
    self.imageResources = imageResources
    self.xResolver = xResolver
    self.makeRenderedCapture = makeRenderedCapture
    self.onMediaCaptured = onMediaCaptured
    self.profileImportJournal = profileImportJournal
    self.captureQueueActivity = captureQueueActivity
    self.defaults = userDefaults
    profileImportBatches = (try? profileImportJournal?.load()) ?? []
  }

  deinit {
    task?.cancel()
    queueWorker?.cancel()
    activeCaptureTask?.cancel()
  }

  var isFetching: Bool { if case .fetching = state { true } else { false } }
  var isSaving: Bool { if case .saving = state { true } else { false } }
  /// The only cancellable phase is network reading. Once the synchronous
  /// repository commit starts, reporting cancellation would misstate history.
  var canCancelFetch: Bool { isFetching }
  var isBusy: Bool { isFetching || isSaving }
  var errorMessage: String? { if case let .failed(message) = state { message } else { nil } }
  var fetchingMessage: String {
    guard let url = ExplicitWebLinkInput.singleURL(from: input),
          WeChatWebCapturePolicy.isCandidate(url)
    else { return "正在安全读取网页…" }
    return "正在保存…"
  }
  var canOpen: Bool { !isBusy && ingestor != nil }

  /// 新建一条空白笔记。
  ///
  /// 走的是与手动链接**完全相同**的 `ingest(_:)` 落库路径——笔记只是「正文由用户自己
  /// 写」的一条记录，没有理由为它另开一条写入口。这样标签、搜索、翻译、总结、导出
  /// 全部自动可用，也不会出现两套落库逻辑各自演化的问题。
  /// 打开「今天」的笔记，没有就建一条。
  ///
  /// 幂等由 canonical URL 保证（同一天同一个值 + tasks 的 UNIQUE 约束），所以这里
  /// 不需要先查一次再决定——那在竞态下会产生两条。重复调用只会回到同一条。
  func openTodayNote(
    onOpened: (@MainActor (TaskID) -> Void)? = nil,
    onFailure: (@MainActor (String) -> Void)? = nil
  ) {
    guard let ingestor else {
      onFailure?("资料库还在打开，请稍等几秒再试。")
      return
    }
    Task {
      do {
        let dailyURL = try UserNoteDocument.dailyURL()
        if let existing = try history?.taskID(matchingCanonicalURL: dailyURL) {
          await MainActor.run { onOpened?(existing) }
          return
        }
        let document = try UserNoteDocument.makeDaily()
        let capture = try await ingestor.ingest(document)
        await MainActor.run { onOpened?(capture.taskID) }
      } catch {
        // 原始错误只进日志，界面只说人话与下一步（2026-10-01）。
        AppLog.error(.storage, "open_today_note_failed", code: "NOTE_OPEN_FAILED", ["error": String(describing: error)])
        await MainActor.run { onFailure?("今天的笔记没能打开，请稍后再试；一直不行就重新打开\(ProductDisplay.name)。") }
      }
    }
  }

  /// 新建一条笔记。
  ///
  /// **不复用 `isBusy` 做门禁**：它由 `state` 派生，而 `state` 被手动链接的抓取流程
  /// 共用。抓取一旦把 state 停在 `.fetching`/`.saving`，`guard !isBusy` 就会让新建
  /// 笔记**完全没有反应**——没有提示、没有日志，用户只会觉得按钮是死的。
  /// 新建笔记是一次本地写入，和抓取排队没有关系，不该被它挡住。
  ///
  /// 失败也必须有声音：错误经 `onFailure` 交给调用方，用主界面确定可见的通道呈现，
  /// 而不是写进只在抓取弹窗里显示的 `state`。
  /// 建一条空白笔记。
  ///
  /// `title` 供工作台用：新建一件创作时，正文笔记直接以灵感原句命名，
  /// 列表里一眼能认出是哪个念头，而不是又一条「无标题笔记」。
  func createNote(
    title: String? = nil,
    onCreated: (@MainActor (TaskID) -> Void)? = nil,
    onFailure: (@MainActor (String) -> Void)? = nil
  ) {
    guard let ingestor else {
      onFailure?("资料库还在打开，请稍等几秒再试。")
      return
    }
    Task {
      do {
        let document = try UserNoteDocument.make(title: title)
        let capture = try await ingestor.ingest(document)
        await MainActor.run { onCreated?(capture.taskID) }
      } catch {
        AppLog.error(.storage, "create_note_failed", code: "NOTE_CREATE_FAILED", ["error": String(describing: error)])
        await MainActor.run {
          onFailure?("笔记没能新建，请稍后再试；一直不行就重新打开\(ProductDisplay.name)。")
        }
      }
    }
  }
  /// 为工作台建一份稿件。
  ///
  /// 和 `createNote` 走同一条落库通道,区别只在 origin 与 scheme——
  /// 稿件属于「过程」,不该出现在「我的笔记」里。
  func createPieceDraft(
    title: String? = nil,
    onCreated: (@MainActor (TaskID) -> Void)? = nil,
    onFailure: (@MainActor (String) -> Void)? = nil
  ) {
    guard let ingestor else {
      onFailure?("资料库还在打开，请稍等几秒再试。")
      return
    }
    Task {
      do {
        let document = try PieceDraftDocument.make(title: title)
        let capture = try await ingestor.ingest(document)
        await MainActor.run { onCreated?(capture.taskID) }
      } catch {
        AppLog.error(.storage, "create_piece_draft_failed", code: "PIECE_CREATE_FAILED", ["error": String(describing: error)])
        await MainActor.run {
          onFailure?("稿件没能新建，请稍后再试；一直不行就重新打开\(ProductDisplay.name)。")
        }
      }
    }
  }

  var canSubmit: Bool {
    !isBusy && ingestor != nil && ExplicitWebLinkInput.singleURL(from: input) != nil
  }

  /// 按钮变灰时同时说明原因，避免用户只能靠反复点击猜输入格式。
  var inputValidationMessage: String? {
    guard !isBusy else { return nil }
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard ExplicitWebLinkInput.singleURL(from: input) == nil else { return nil }
    return "请输入一条完整网页链接，或只包含一条链接的分享文案。"
  }

  func configure(history: HistoryApplicationService?, storageWriteGate: StorageWriteGate, nowMilliseconds: @escaping @Sendable () -> Int64, captureSink: @escaping CaptureIngestService.CaptureSink) {
    self.history = history
    ingestor = .init(
      history: history,
      storageWriteGate: storageWriteGate,
      nowMilliseconds: nowMilliseconds,
      captureSink: captureSink,
      afterCommit: { [imageCache] document, accepted in
        // GitHub adapter stages into the same cache; also pull any absolute HTTPS images.
        // promote is idempotent for empty staging dirs.
        imageCache?.promote(captureID: document.requestID, taskID: accepted.taskID, snapshotID: accepted.snapshotID)
      }
    )
    presentPendingClipboardSuggestionIfEligible()
  }

  /// The App is the only owner of scenePhase. This model remains the only
  /// owner of ClipboardReading, so every foreground check has one audited read.
  func handleScenePhase(_ phase: ScenePhase) {
    guard phase == .active else {
      hasCheckedCurrentActivePhase = false
      return
    }
    guard !hasCheckedCurrentActivePhase else { return }
    hasCheckedCurrentActivePhase = true
    inspectClipboardOnce()
  }

  /// On macOS `scenePhase` tracks window visibility, not app activation:
  /// switching from another app back to LinkDigest leaves it at `.active`, so
  /// the scenePhase path fired once at launch and never again. Copying a link
  /// elsewhere and returning is exactly the flow this feature exists for, and
  /// `NSApplication.didBecomeActiveNotification` is the signal that actually
  /// fires for it. Still one audited read per activation.
  func handleApplicationDidBecomeActive() {
    hasCheckedCurrentActivePhase = true
    inspectClipboardOnce()
  }

  func ignoreClipboardSuggestion() {
    guard let suggestion = clipboardSuggestion else { return }
    lastHandledClipboardCanonicalURL = suggestion.canonicalURL
    persistIgnoredClipboardHash(suggestion.canonicalURL)
    clipboardSuggestion = nil
  }

  func captureClipboardSuggestion() {
    guard let suggestion = clipboardSuggestion, !isBusy, ingestor != nil, let history else { return }
    do {
      let canonical = try CanonicalURL(suggestion.canonicalURL)
      guard !(try history.containsCanonicalURL(canonical)) else {
        lastHandledClipboardCanonicalURL = suggestion.canonicalURL
        clipboardSuggestion = nil
        return
      }
    } catch {
      lastHandledClipboardCanonicalURL = suggestion.canonicalURL
      clipboardSuggestion = nil
      return
    }
    lastHandledClipboardCanonicalURL = suggestion.canonicalURL
    clipboardSuggestion = nil
    input = suggestion.canonicalURL
    state = .idle
    isPresented = true
    submit()
  }

  private func inspectClipboardOnce() {
    // Never publish or log the returned string. It survives only long enough
    // to decide whether it is a syntactically safe HTTPS URL.
    guard isClipboardLinkDetectionEnabled else {
      lastClipboardCanonicalURL = nil
      clipboardSuggestion = nil
      pendingClipboardSuggestion = nil
      return
    }
    guard let candidate = safeClipboardSuggestion(from: clipboard.string()) else {
      lastClipboardCanonicalURL = nil
      lastHandledClipboardCanonicalURL = nil
      clipboardSuggestion = nil
      pendingClipboardSuggestion = nil
      return
    }
    if candidate.canonicalURL != lastClipboardCanonicalURL {
      if lastClipboardCanonicalURL != nil {
        removeIgnoredClipboardHash(candidate.canonicalURL)
      }
      lastClipboardCanonicalURL = candidate.canonicalURL
      lastHandledClipboardCanonicalURL = nil
      clipboardSuggestion = nil
    }
    guard lastHandledClipboardCanonicalURL != candidate.canonicalURL else { return }
    if ignoredClipboardHashes.contains(Self.clipboardHash(candidate.canonicalURL)) {
      lastHandledClipboardCanonicalURL = candidate.canonicalURL
      clipboardSuggestion = nil
      pendingClipboardSuggestion = nil
      return
    }
    pendingClipboardSuggestion = candidate
    presentPendingClipboardSuggestionIfEligible()
  }

  private func presentPendingClipboardSuggestionIfEligible() {
    guard let candidate = pendingClipboardSuggestion,
          lastHandledClipboardCanonicalURL != candidate.canonicalURL,
          let history
    else { return }
    do {
      let canonical = try CanonicalURL(candidate.canonicalURL)
      guard !(try history.containsCanonicalURL(canonical)) else {
        lastHandledClipboardCanonicalURL = candidate.canonicalURL
        pendingClipboardSuggestion = nil
        clipboardSuggestion = nil
        return
      }
      clipboardSuggestion = candidate
      pendingClipboardSuggestion = nil
      scheduleClipboardSuggestionAutoDismiss(for: candidate.canonicalURL)
    } catch {
      // History errors fail closed. Clipboard contents must not surface as an
      // error or be retained while storage availability is uncertain.
      pendingClipboardSuggestion = nil
      clipboardSuggestion = nil
    }
  }

  /// 剪贴板提示停留多久后自动收起（2026-09-24 Syc 走查：一直挂在列表底部，挡住最后一条）。
  static let clipboardSuggestionLifetime: Duration = .seconds(12)
  private var clipboardAutoDismissTask: Task<Void, Never>?

  /// 到时间还没点「抓取 / 忽略」就收起。只算「这次看过了」：同一条链接不再冒出来，
  /// 但不写进永久忽略名单——复制一条新链接照常提示。
  private func scheduleClipboardSuggestionAutoDismiss(for canonicalURL: String) {
    clipboardAutoDismissTask?.cancel()
    clipboardAutoDismissTask = Task { [weak self] in
      try? await Task.sleep(for: Self.clipboardSuggestionLifetime)
      guard !Task.isCancelled, let self, self.clipboardSuggestion?.canonicalURL == canonicalURL else { return }
      self.lastHandledClipboardCanonicalURL = canonicalURL
      self.clipboardSuggestion = nil
    }
  }

  private var isClipboardLinkDetectionEnabled: Bool {
    if defaults.object(forKey: ProviderSettingsView.clipboardLinkDetectionKey) == nil { return true }
    return defaults.bool(forKey: ProviderSettingsView.clipboardLinkDetectionKey)
  }

  private var ignoredClipboardHashes: [String] {
    defaults.stringArray(forKey: Self.ignoredClipboardHashesKey) ?? []
  }

  private static func clipboardHash(_ canonicalURL: String) -> String {
    SHA256.hash(data: Data(canonicalURL.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func persistIgnoredClipboardHash(_ canonicalURL: String) {
    var hashes = ignoredClipboardHashes
    let hash = Self.clipboardHash(canonicalURL)
    hashes.removeAll { $0 == hash }
    hashes.append(hash)
    if hashes.count > Self.ignoredClipboardHashLimit {
      hashes.removeFirst(hashes.count - Self.ignoredClipboardHashLimit)
    }
    defaults.set(hashes, forKey: Self.ignoredClipboardHashesKey)
  }

  private func removeIgnoredClipboardHash(_ canonicalURL: String) {
    let hash = Self.clipboardHash(canonicalURL)
    let hashes = ignoredClipboardHashes.filter { $0 != hash }
    defaults.set(hashes, forKey: Self.ignoredClipboardHashesKey)
  }

  private func safeClipboardSuggestion(from rawValue: String?) -> ClipboardLinkSuggestion? {
    guard let rawValue else { return nil }
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          url.scheme?.lowercased() == "https",
          let host = url.host?.lowercased(), !host.isEmpty,
          url.user == nil, url.password == nil,
          url.port == nil || url.port == 443,
          let canonical = try? CanonicalURL(trimmed)
    else { return nil }
    return .init(canonicalURL: canonical.value, host: host)
  }

  func open() { guard !isBusy, ingestor != nil else { return }; state = .idle; isPresented = true }

  /// Opens the existing capture sheet with one historical source prefilled.
  /// Submission still goes through the duplicate confirmation and the same
  /// adapter/ingest queue, so recapture cannot silently overwrite a snapshot.
  func openForRecapture(_ rawURL: String) {
    guard !isBusy, ingestor != nil,
          let url = ExplicitWebLinkInput.singleURL(from: rawURL)
    else { return }
    input = url.absoluteString
    state = .idle
    isPresented = true
  }

  func readClipboardAndOpen() {
    guard !isBusy, ingestor != nil else { return }
    guard let value = clipboard.string()?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
      state = .failed("剪贴板里没有可用链接。"); isPresented = true; return
    }
    guard let url = ExplicitWebLinkInput.singleURL(from: value) else {
      state = .failed("剪贴板里的内容不是有效网页链接。"); isPresented = true; return
    }
    input = url.absoluteString; state = .idle; isPresented = true
  }

  private func markClipboardURLHandled(_ rawURL: String) {
    guard let canonical = try? CanonicalURL(rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
    lastHandledClipboardCanonicalURL = canonical.value
    if clipboardSuggestion?.canonicalURL == canonical.value { clipboardSuggestion = nil }
    if pendingClipboardSuggestion?.canonicalURL == canonical.value { pendingClipboardSuggestion = nil }
  }

  func submit() {
    guard !isBusy, ingestor != nil else { return }
    guard let submittedURL = ExplicitWebLinkInput.singleURL(from: input) else {
      state = .failed("请输入一条完整网页链接，或只包含一条链接的分享文案。")
      isPresented = true
      return
    }
    let value = submittedURL.absoluteString
    // 重复检测：同一链接已在库中时先提示，避免静默重抓浪费请求与 token；
    // 用户确认后仍可继续（新抓取会并入原条目成为最新快照）。
    if !allowsDuplicateSubmit, let history,
       let canonical = try? CanonicalURL(value.trimmingCharacters(in: .whitespacesAndNewlines)),
       (try? history.containsCanonicalURL(canonical)) == true {
      isDuplicatePromptPresented = true
      return
    }
    let recaptureExisting = allowsDuplicateSubmit
    allowsDuplicateSubmit = false
    markClipboardURLHandled(value)
    // 入队即关窗：抓取进度移到列表顶部排队区，用户可以继续浏览。
    // 确认重复后的 recapture 只保存新快照：不下载视频、不自动增强。
    // 普通输入不得继承这次意图。
    if recaptureExisting {
      pendingCaptures.append(PendingCapture(
        id: UUID(),
        urlString: value,
        phase: .queued,
        requestedAction: .save,
        downloadsVideo: false,
        suppressesAutomaticEnrichment: true
      ))
    } else {
      pendingCaptures.append(PendingCapture(id: UUID(), urlString: value, phase: .queued))
    }
    state = .idle
    isPresented = false
    input = ""
    kickCaptureQueue()
  }

  /// Explicit MCP submissions share the existing serial capture worker.
  func enqueueMCPLinks(_ urls: [String], downloadsVideo: Bool) throws -> [[String: String]] {
    guard ingestor != nil, history != nil else { throw MCPFailure("not_ready", "保存服务还没准备好") }
    let normalized = try urls.map { raw -> String in
      guard let url = ExplicitWebLinkInput.singleURL(from: raw), url.user == nil, url.password == nil else {
        throw MCPFailure("invalid_url", "请输入公开网页链接，不要包含账号凭据")
      }
      try PublicWebURLPolicy(resolver: { _ in [] }).validateSyntax(url)
      if ProfileImportPlatform.fromProfileURL(url) != nil { throw MCPFailure("profile_url", "博主主页请先调用 discover_creator") }
      return url.absoluteString
    }
    var results: [[String: String]] = []
    for value in normalized {
      let savedID = completedCaptureIDs[value] ?? (try? CanonicalURL(value)).flatMap { try? history?.taskID(forCanonicalURL: $0) }
      if let id = savedID, (try? history?.detail(taskID: id)) != nil {
        results.append(["url": value, "status": "already_saved", "task_id": id.rawValue]); continue
      }
      if let index = pendingCaptureIndex(matching: value) {
        let pending = pendingCaptures[index]
        guard case let .failed(reason) = pending.phase else {
          results.append(["url": value, "status": "already_queued"]); continue
        }
        // 原样重试不会有不同结果的失败（缺访问码、分享链接已失效）：不重排队，
        // 把真实错误码交回调用方，让它换链接，而不是在同一个链接上反复空转。
        guard !pending.needsNewLink else {
          var entry = [
            "url": value,
            "status": "failed",
            "error_code": pending.failureCode ?? "unknown",
            "needs_new_link": "true",
            "message": reason,
          ]
          appendAccessTokenHint(&entry, for: value)
          results.append(entry)
          continue
        }
        // 其余失败（超时、网络、被拦）在 MCP 重新提交时等同用户在界面上点「重试」：
        // 复用原排队项重新跑。以前这里一律返回 already_queued，一条失败条目就把
        // 同一条链接永久堵死，每天重送也永远存不进来。
        pendingCaptures[index].phase = .queued
        pendingCaptures[index].failureCode = nil
        pendingCaptures[index].needsNewLink = false
        if let batchID = pending.profileImportBatchID,
           let location = profileImportItemLocation(batchID: batchID, itemID: pending.id) {
          profileImportBatches[location.batch].items[location.item].phase = .queued
          persistProfileImportBatches()
        }
        var entry = ["url": value, "status": "queued", "retried": "true"]
        appendAccessTokenHint(&entry, for: value)
        results.append(entry)
        continue
      }
      pendingCaptures.append(PendingCapture(id: UUID(), urlString: value, phase: .queued,
        requestedAction: .save, downloadsVideo: downloadsVideo, suppressesAutomaticEnrichment: true))
      var entry = ["url": value, "status": "queued"]
      appendAccessTokenHint(&entry, for: value)
      results.append(entry)
    }
    kickCaptureQueue()
    return results
  }

  /// 小红书裸链接（没有 xsec_token，或 `xsec_token=` 是空值）未登录时多半打不开。
  /// 登录态下能不能抓没验证过，所以照常排队，但提前告诉调用方：失败时不要原样重试，
  /// 改用博主页发现 + 保存。
  private func appendAccessTokenHint(_ entry: inout [String: String], for value: String) {
    guard let url = URL(string: value), XiaohongshuURL.isBareNoteLink(url) else { return }
    entry["warning"] = "missing_access_token"
    entry["hint"] = "这个小红书链接没有访问码（xsec_token），很可能保存失败。请改用 jizuo_discover_creator 找到博主主页作品再 jizuo_save_works，或让用户复制 App 里的完整分享链接。"
  }

  /// 同一链接的排队项：原字符串相同，或规范化后相同（MCP 常给带参数/不带参数的变体）。
  private func pendingCaptureIndex(matching value: String) -> Int? {
    let canonical = try? CanonicalURL(value)
    return pendingCaptures.firstIndex { pending in
      pending.urlString == value
        || (canonical != nil && (try? CanonicalURL(pending.urlString)) == canonical)
    }
  }

  func confirmDuplicateSubmit() {
    isDuplicatePromptPresented = false
    allowsDuplicateSubmit = true
    submit()
  }

  func cancelDuplicateSubmit() {
    isDuplicatePromptPresented = false
    allowsDuplicateSubmit = false
  }

  struct BookmarksEnqueueOutcome: Equatable {
    let queued: Int
    let skipped: Int
  }

  typealias ProfileImportEnqueueOutcome = BookmarksEnqueueOutcome

  /// Backward-compatible URL-only entry point. New profile importers should use
  /// candidate seeds so all selected cards can reserve their preview in one frame.
  @discardableResult
  func enqueueProfileImport(
    canonicalURLs: [String],
    downloadsVideo: Bool,
    creatorID: CreatorID? = nil,
    includesComments: Bool? = nil
  ) -> ProfileImportEnqueueOutcome {
    enqueueProfileImport(
      candidates: canonicalURLs.map { rawURL in
        let canonical = URL(string: rawURL).flatMap(ProfileImportPlatform.canonicalWork) ?? rawURL
        return ProfileImportCandidateSeed(
          workID: URL(string: canonical)?.lastPathComponent ?? canonical,
          authorID: "",
          canonicalURL: canonical,
          captureURL: URL(string: rawURL).flatMap(ProfileImportPlatform.fromWorkURL) == .xiaohongshu && rawURL != canonical ? rawURL : nil
        )
      },
      downloadsVideo: downloadsVideo,
      creatorID: creatorID,
      includesComments: includesComments
    )
  }

  /// 存完后顺带存几条评论，nil 表示不存。博主批量保存只看它自己的「同时抓取评论」；
  /// 单条链接按「设置 → 收集 · 汲 → 评论」的自动保存，和扩展保存同一套规则。
  private func commentLimitAfterSave(pageURL: URL, includesComments: Bool, followsAutoSave: Bool) -> Int? {
    let preferences = CapturePreferencesStore.standard()
    if includesComments {
      let platformLimit = CommentCapture.platform(for: pageURL).map(preferences.commentLimit(forPlatform:)) ?? 0
      return platformLimit > 0 ? platformLimit : preferences.commentLimit
    }
    return followsAutoSave ? preferences.autoSaveCommentLimit(for: pageURL) : nil
  }

  /// 作品已入库后补评论：读不到只记一句提示，不把整条抓取判失败。
  private func attachComments(pageURL url: URL, limit: Int, taskID: TaskID, snapshotID: ContentSnapshotID) async {
    guard CommentCapture.platform(for: url) != nil, let history else { return }
    let savedCount = (try? history.detail(taskID: taskID).snapshots.first(where: { $0.id == snapshotID }))
      .flatMap { MarkdownNoteFrontmatter.parse($0.bodyText).comments }
    var collection = try? await CommentFetchService().fetch(url: url, limit: limit)
    if collection?.comments.isEmpty ?? true {
      // 页面或帖子信息明说没有评论：没什么可补，也不用提示。
      if CommentCapture.pageSaysNoComments(expectedCount: collection?.expectedCount, savedCount: savedCount) { return }
      // 偶尔评论区还没加载出来就读完了（X 2026-10-02 一次读到 0 条，手动重读有 5 条）：
      // 隔几秒用新网页再读一次。
      try? await Task.sleep(for: .seconds(3))
      if let retry = try? await CommentFetchService().fetch(url: url, limit: limit) { collection = retry }
    }
    guard let collection,
          !collection.comments.isEmpty,
          let snapshot = try? history.detail(taskID: taskID).snapshots.first(where: { $0.id == snapshotID })
    else {
      captureNotice = CaptureRouteGuidance.commentsMissedNotice(for: url)
      return
    }
    let body = CommentCapture.replacingComments(
      in: snapshot.bodyText,
      expectedCount: collection.expectedCount,
      selected: Array(collection.comments.prefix(limit))
    )
    if (try? history.updateSnapshotBodyText(
      taskID: taskID,
      snapshotID: snapshotID,
      bodyText: body,
      updatedAtMilliseconds: Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    )) != nil {
      onCommentsAttached?(taskID)
    }
    if collection.loginRequired == true {
      captureNotice = CaptureRouteGuidance.commentsLoginWallNotice(for: url)
    }
  }

  /// 主页导入只接收已经在候选页中由用户勾选的单条作品。所有有效项先一次性
  /// 建卡，再启动串行 worker；因此第 1 条开始抓取时其余 4 条也已经可见。
  @discardableResult
  func enqueueProfileImport(
    candidates: [ProfileImportCandidateSeed],
    downloadsVideo: Bool,
    creatorID: CreatorID? = nil,
    includesComments: Bool? = nil
  ) -> ProfileImportEnqueueOutcome {
    let includesComments = includesComments ?? profileImportIncludesComments
    guard ingestor != nil else { return .init(queued: 0, skipped: candidates.count) }
    var queued = 0
    var skipped = 0
    var queuedURLs = Set(pendingCaptures.compactMap { pending in
      pending.profileImportSeed?.canonicalURL
        ?? URL(string: pending.urlString).flatMap(ProfileImportPlatform.canonicalWork)
    })
    // 只有还活着的卡片挡住重复提交；失败/已取消/中断的卡片要能被重新提交放回队列。
    queuedURLs.formUnion(profileImportBatches.flatMap { $0.items.filter { !$0.phase.canRetry }.map(\.seed.canonicalURL) })
    let batchID = UUID()
    var items: [ProfileImportBatchItem] = []
    var pending: [PendingCapture] = []

    for seed in candidates {
      guard !seed.workID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let url = URL(string: seed.canonicalURL),
            let canonical = ProfileImportPlatform.canonicalWork(url),
            URL(string: canonical)?.lastPathComponent.caseInsensitiveCompare(seed.workID) == .orderedSame
      else {
        skipped += 1
        continue
      }
      if !queuedURLs.insert(canonical).inserted {
        skipped += 1
        continue
      }
      if let history,
         let value = try? CanonicalURL(canonical),
         (try? history.containsCanonicalURL(value)) == true {
        skipped += 1
        continue
      }
      // 同一作品已经有失败/取消的卡片：重新提交等于在卡片上点「重试」，复用那张卡，
      // 不再建一张新的失败卡（旧行为会永久跳过，自动化每天重送也存不进来）。
      if let location = retryableProfileImportLocation(canonicalURL: canonical) {
        enqueueProfileImportRetry(
          batchIndex: location.batch,
          itemIndex: location.item,
          startsWorker: false
        )
        queued += 1
        continue
      }
      let captureURL: String = {
        guard let raw = seed.captureURL,
              let value = URL(string: raw), ProfileImportPlatform.safe(value),
              ProfileImportPlatform.canonicalWork(value) == canonical
        else { return canonical }
        return raw
      }()
      let normalized = ProfileImportCandidateSeed(
        workID: seed.workID,
        authorID: seed.authorID,
        canonicalURL: canonical,
        captureURL: captureURL == canonical ? nil : captureURL,
        previewText: seed.previewText,
        coverURL: seed.coverURL,
        publishedText: seed.publishedText,
        likes: seed.likes,
        comments: seed.comments,
        collects: seed.collects,
        views: seed.views
      )
      let itemID = UUID()
      items.append(.init(id: itemID, seed: normalized, phase: .queued))
      var capture = PendingCapture(
        id: itemID,
        urlString: captureURL,
        phase: .queued,
        requestedAction: .save,
        downloadsVideo: downloadsVideo,
        suppressesAutomaticEnrichment: true,
        creatorID: creatorID,
        profileImportBatchID: batchID,
        profileImportSeed: normalized
      )
      capture.includesComments = includesComments
      pending.append(capture)
      queued += 1
    }
    if !items.isEmpty {
      profileImportBatches.insert(ProfileImportBatch(
        id: batchID,
        createdAtMilliseconds: Int64((Date().timeIntervalSince1970 * 1_000).rounded()),
        downloadsVideo: downloadsVideo,
        creatorID: creatorID,
        isCollapsed: false,
        items: items
      ), at: 0)
      pendingCaptures.append(contentsOf: pending)
      persistProfileImportBatches()
    }
    if queued > 0 { kickCaptureQueue() }
    return .init(queued: queued, skipped: skipped)
  }

  /// 批次里同一作品的可重试卡片（失败、已取消、中断）。
  /// 因缺访问码/链接失效而失败的卡不复用：旧卡里的抓取链接原样重跑还是失败，
  /// 这次重新提交带来的是新发现的链接，应建新卡用新链接。
  private func retryableProfileImportLocation(canonicalURL: String) -> (batch: Int, item: Int)? {
    for batchIndex in profileImportBatches.indices {
      if let itemIndex = profileImportBatches[batchIndex].items.firstIndex(where: {
        $0.seed.canonicalURL == canonicalURL && $0.phase.canRetry
          && !profileImportItemsNeedingNewLink.contains($0.id)
      }) {
        return (batchIndex, itemIndex)
      }
    }
    return nil
  }

  func ensureProfileCreator(authorID: String, profileURL: String, displayName: String?) -> CreatorID? {
    guard let url = URL(string: profileURL), let platform = ProfileImportPlatform.fromProfileURL(url) else { return nil }
    return ensureDouyinCreator(authorID: authorID, profileURL: profileURL, displayName: displayName, platform: platform.host)
  }

  func ensureDouyinCreator(
    authorID: String,
    profileURL: String,
    displayName: String?,
    avatarURL: String? = nil,
    platform: String = "douyin.com"
  ) -> CreatorID? {
    ensureCreator(
      platform: platform,
      authorID: authorID,
      profileURL: profileURL,
      displayName: displayName,
      avatarURL: avatarURL
    )
  }

  /// 跨平台共用的博主落库入口：同一平台 + 主播 id 已有博主时复用那条，
  /// 这次给的名字和头像会更新它的资料。
  func ensureCreator(
    platform: String,
    authorID: String,
    profileURL: String,
    displayName: String?,
    avatarURL: String? = nil
  ) -> CreatorID? {
    guard let history,
          let identity = CreatorIdentity(platform: platform, authorID: authorID),
          let command = UpsertCreatorCommand(
            identity: identity,
            profileURL: profileURL,
            displayName: displayName,
            avatarURL: admittedCreatorAvatarURL(avatarURL),
            nowMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
          )
    else { return nil }
    do {
      let id = try history.upsertCreator(command).id
      bumpCreatorAssociationRevision()
      return id
    } catch {
      captureNotice = "博主没能记下。粘贴的主页链接还在，可以稍后重试。"
      return nil
    }
  }

  func refreshDouyinCreator(creatorID: CreatorID, displayName: String?, avatarURL: String?) {
    guard let history,
          let creator = try? history.creator(id: creatorID),
          let command = UpsertCreatorCommand(
            identity: creator.identity,
            profileURL: creator.profileURL,
            displayName: displayName ?? creator.displayName,
            avatarURL: admittedCreatorAvatarURL(avatarURL) ?? creator.avatarURL,
            nowMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000)
          )
    else { return }
    if (try? history.upsertCreator(command)) != nil {
      bumpCreatorAssociationRevision()
    }
  }

  func attachExistingCreatorWorks(creatorID: CreatorID, canonicalURLs: [String]) {
    guard let history, !canonicalURLs.isEmpty else { return }
    do {
      _ = try history.attachCreatorWorks(creatorID: creatorID, canonicalURLs: canonicalURLs)
      bumpCreatorAssociationRevision()
    } catch RepositoryFailure.invalidInput {
      captureNotice = "已保存的作品还在，但有些已经归在另一位博主名下，没有改归属。"
    } catch {
      captureNotice = "已保存的作品还在，但有些没能归入该博主。可稍后在博主页重试。"
    }
  }

  private func admittedCreatorAvatarURL(_ raw: String?) -> String? {
    guard let raw, DouyinProfilePreviewResource.admittedURL(raw) != nil else { return nil }
    return raw
  }

  private func bumpCreatorAssociationRevision() {
    creatorAssociationRevision += 1
  }

  func dismissCaptureNotice() { captureNotice = nil }

  @discardableResult
  func presentProfileCandidates(_ request: XProfileCandidatesRequest) -> Int {
    guard !request.items.isEmpty, request.items.count <= XProfileCandidatesRequest.maximumItems else { return 0 }
    let accepted = request.items.count
    let visible = activeProfileImportModel ?? browserProfileImportModel
    if let model = visible {
      if Self.isSameXAuthor(model, as: request) {
        _ = model.mergeExternalCandidates(request)
        presentBrowserSheetIfNeeded(for: model)
        NSApp.activate(ignoringOtherApps: true)
        return accepted
      }
      if !model.selectedIDs.isEmpty {
        browserProfileImportConflict = .init(
          currentAuthorID: model.currentAuthorID ?? "",
          incomingAuthorID: request.authorID,
          incoming: request
        )
        NSApp.activate(ignoringOtherApps: true)
        return accepted
      }
      if model === activeProfileImportModel {
        model.presentExternalCandidates(request)
        NSApp.activate(ignoringOtherApps: true)
        return accepted
      }
    }
    let model = DouyinProfileImportViewModel(manualLink: self)
    model.presentExternalCandidates(request)
    browserProfileImportModel = model
    browserProfileImportConflict = nil
    browserProfileImportToken = .init(id: UUID())
    NSApp.activate(ignoringOtherApps: true)
    return accepted
  }

  func attachVisibleProfileImport(_ model: DouyinProfileImportViewModel) {
    activeProfileImportModel = model
  }

  func detachVisibleProfileImport(_ model: DouyinProfileImportViewModel) {
    if activeProfileImportModel === model {
      activeProfileImportModel = nil
      browserProfileImportConflict = nil
    }
    if browserProfileImportModel === model {
      browserProfileImportModel = nil
      browserProfileImportToken = nil
      browserProfileImportConflict = nil
    }
  }

  func dismissBrowserProfileImport() {
    browserProfileImportModel?.stop()
    browserProfileImportModel = nil
    browserProfileImportToken = nil
    browserProfileImportConflict = nil
  }

  func cancelIncomingBrowserProfile() {
    browserProfileImportConflict = nil
  }

  func replaceIncomingBrowserProfile() {
    guard let incoming = browserProfileImportConflict?.incoming else { return }
    replaceIncomingBrowserProfile(incoming)
  }

  func replaceIncomingBrowserProfile(_ incoming: XProfileCandidatesRequest) {
    if let model = activeProfileImportModel {
      model.presentExternalCandidates(incoming)
      browserProfileImportConflict = nil
      return
    }
    let model = browserProfileImportModel ?? DouyinProfileImportViewModel(manualLink: self)
    model.presentExternalCandidates(incoming)
    browserProfileImportModel = model
    browserProfileImportConflict = nil
    if browserProfileImportToken == nil {
      browserProfileImportToken = .init(id: UUID())
    }
  }

  private func presentBrowserSheetIfNeeded(for model: DouyinProfileImportViewModel) {
    if model === activeProfileImportModel { return }
    if browserProfileImportToken == nil {
      browserProfileImportToken = .init(id: UUID())
    }
  }

  private static func isSameXAuthor(_ model: DouyinProfileImportViewModel, as request: XProfileCandidatesRequest) -> Bool {
    guard model.platform == .x else { return false }
    if model.currentAuthorID == request.authorID { return true }
    guard model.currentAuthorID == nil else { return false }
    return DouyinProfileImportViewModel.parsedXAuthorID(from: model.input) == request.authorID
  }

  func containsProfileImportURL(_ rawURL: String) -> Bool {
    guard let history,
          let url = URL(string: rawURL),
          let canonical = ProfileImportPlatform.canonicalWork(url),
          let value = try? CanonicalURL(canonical)
    else { return false }
    return (try? history.containsCanonicalURL(value)) == true
  }

  /// 收藏夹同步：把一批推文 id 转成 x.com 链接塞进抓取队列，已在库的静默跳过
  /// （批量场景不能对每条弹重复确认框）。抓取本身复用既有的串行 worker——
  /// X 链接会在 performCapture 里走公开端点取回完整推文。
  @discardableResult
  func enqueueXBookmarks(_ tweetIDs: [String]) -> BookmarksEnqueueOutcome {
    guard ingestor != nil else { return .init(queued: 0, skipped: 0) }
    var queued = 0
    var skipped = 0
    var queuedURLs = Set(pendingCaptures.map(\.urlString))
    let requested = Set(tweetIDs.filter(XBookmarksSyncRequest.isValidTweetID))
    let alreadyInLibrary = (try? history?.existingXTweetIDs(in: requested)) ?? []
    for id in tweetIDs {
      guard XBookmarksSyncRequest.isValidTweetID(id) else { skipped += 1; continue }
      if alreadyInLibrary.contains(id) {
        skipped += 1
        continue
      }
      let urlString = XBookmarksSyncRequest.statusURLString(forTweetID: id)
      // 同一条已在本次队列里（滚动重复采到）也跳过。
      if !queuedURLs.insert(urlString).inserted { skipped += 1; continue }
      pendingCaptures.append(PendingCapture(id: UUID(), urlString: urlString, phase: .queued))
      queued += 1
    }
    if queued > 0 { kickCaptureQueue() }
    return .init(queued: queued, skipped: skipped)
  }

  func retryPendingCapture(_ id: UUID) {
    if let batchID = pendingCaptures.first(where: { $0.id == id })?.profileImportBatchID {
      retryProfileImportItem(batchID: batchID, itemID: id)
      return
    }
    guard let index = pendingCaptures.firstIndex(where: { $0.id == id }),
          case .failed = pendingCaptures[index].phase,
          !pendingCaptures[index].needsNewLink else { return }
    pendingCaptures[index].phase = .queued
    kickCaptureQueue()
  }

  /// 「换链接」：把失败的这条移出队列，打开添加窗口并带上原链接，让用户直接改成完整链接再保存。
  func replacePendingCaptureLink(_ id: UUID) {
    guard let pending = pendingCaptures.first(where: { $0.id == id }),
          pending.needsNewLink, pending.profileImportBatchID == nil else { return }
    // 添加窗口打不开（正忙、资料库没就绪、链接读不出来）就保留这一条，不能先删后失败。
    guard !isBusy, ingestor != nil, ExplicitWebLinkInput.singleURL(from: pending.urlString) != nil else {
      captureNotice = "添加窗口正忙，暂时打不开。这条先留着，稍后再点「换链接」。"
      return
    }
    pendingCaptures.removeAll { $0.id == id }
    openForRecapture(pending.urlString)
  }

  func removePendingCapture(_ id: UUID) {
    if let batchID = pendingCaptures.first(where: { $0.id == id })?.profileImportBatchID {
      cancelProfileImportItem(batchID: batchID, itemID: id)
      return
    }
    if activeCaptureID == id { activeCaptureTask?.cancel() }
    pendingCaptures.removeAll { $0.id == id }
  }

  func toggleProfileImportBatch(_ batchID: UUID) {
    guard let index = profileImportBatches.firstIndex(where: { $0.id == batchID }) else { return }
    profileImportBatches[index].isCollapsed.toggle()
    persistProfileImportBatches()
  }


  func cancelProfileImportItem(batchID: UUID, itemID: UUID) {
    guard let location = profileImportItemLocation(batchID: batchID, itemID: itemID),
          profileImportBatches[location.batch].items[location.item].phase.canCancel
    else { return }
    if activeCaptureID == itemID { activeCaptureTask?.cancel() }
    pendingCaptures.removeAll { $0.id == itemID }
    profileImportBatches[location.batch].items[location.item].phase = .cancelled
    persistProfileImportBatches()
  }

  /// 博主批次里「缺访问码/已失效」的失败项：原样重试结果不会变，行上不给「重试」。
  /// 只在本次运行里记着（失败原因本身仍写在行上）；重启后按已存的失败状态照旧显示。
  private(set) var profileImportItemsNeedingNewLink: Set<UUID> = []

  func profileImportItemNeedsNewLink(_ itemID: UUID) -> Bool {
    profileImportItemsNeedingNewLink.contains(itemID)
  }

  func retryProfileImportItem(batchID: UUID, itemID: UUID) {
    guard !profileImportItemsNeedingNewLink.contains(itemID) else { return }
    guard let location = profileImportItemLocation(batchID: batchID, itemID: itemID),
          profileImportBatches[location.batch].items[location.item].phase.canRetry
    else { return }
    enqueueProfileImportRetry(batchIndex: location.batch, itemIndex: location.item)
  }

  func resumeProfileImportBatch(_ batchID: UUID) {
    guard let batchIndex = profileImportBatches.firstIndex(where: { $0.id == batchID }) else { return }
    let interrupted = profileImportBatches[batchIndex].items.indices.filter {
      profileImportBatches[batchIndex].items[$0].phase == .interrupted
    }
    for itemIndex in interrupted {
      enqueueProfileImportRetry(batchIndex: batchIndex, itemIndex: itemIndex, startsWorker: false)
    }
    kickCaptureQueue()
  }

  private func enqueueProfileImportRetry(
    batchIndex: Int,
    itemIndex: Int,
    startsWorker: Bool = true
  ) {
    let batch = profileImportBatches[batchIndex]
    let item = batch.items[itemIndex]
    if let history,
       let canonical = try? CanonicalURL(item.seed.canonicalURL),
       let existing = try? history.taskID(forCanonicalURL: canonical) {
      profileImportBatches[batchIndex].items[itemIndex].phase = .completed(existing)
      if let creatorID = batch.creatorID {
        do {
          try history.attachCreatorWork(creatorID: creatorID, taskID: existing)
        } catch {
          captureNotice = "这条内容已经保存，但没能归入该博主。可稍后重试。"
        }
      }
      profileImportCompletionRevision += 1
      persistProfileImportBatches()
      return
    }
    pendingCaptures.removeAll { $0.id == item.id }
    profileImportBatches[batchIndex].items[itemIndex].phase = .queued
    pendingCaptures.append(PendingCapture(
      id: item.id,
      urlString: item.seed.captureURL ?? item.seed.canonicalURL,
      phase: .queued,
      requestedAction: .save,
      downloadsVideo: batch.downloadsVideo,
      suppressesAutomaticEnrichment: true,
      creatorID: batch.creatorID,
      profileImportBatchID: batch.id,
      profileImportSeed: item.seed
    ))
    persistProfileImportBatches()
    if startsWorker { kickCaptureQueue() }
  }

  private func updatePendingPhase(_ id: UUID, _ phase: PendingCapture.Phase) {
    guard let index = pendingCaptures.firstIndex(where: { $0.id == id }) else { return }
    pendingCaptures[index].phase = phase
    guard let batchID = pendingCaptures[index].profileImportBatchID,
          let location = profileImportItemLocation(batchID: batchID, itemID: id)
    else { return }
    switch phase {
    case .queued: profileImportBatches[location.batch].items[location.item].phase = .queued
    case .fetching: profileImportBatches[location.batch].items[location.item].phase = .fetching
    case .saving: profileImportBatches[location.batch].items[location.item].phase = .saving
    case let .failed(message): profileImportBatches[location.batch].items[location.item].phase = .failed(message)
    }
    persistProfileImportBatches()
  }

  /// 串行处理：微信捕获走同一个 WKWebView 服务，不做并发。
  private func kickCaptureQueue() {
    guard queueWorker == nil else { return }
    // 队列存活期间声明一次活动（阻止 App Nap 把页面加载拖慢），队列空了立刻释放。
    let activity = captureQueueActivity
    let handle = activity.begin()
    queueWorker = Task { [weak self] in
      defer {
        self?.queueWorker = nil
        activity.end(handle)
      }
      while let self, let next = self.pendingCaptures.first(where: { $0.phase == .queued }) {
        self.updatePendingPhase(next.id, .fetching)
        self.activeCaptureID = next.id
        let work = Task {
          try await self.performCapture(
            value: next.urlString,
            pendingID: next.id,
            requestedAction: next.requestedAction,
            downloadsVideo: next.downloadsVideo,
            suppressesAutomaticEnrichment: next.suppressesAutomaticEnrichment,
            creatorID: next.creatorID,
            navigationIntent: next.profileImportBatchID == nil ? .reveal : .keepCurrent,
            includesComments: next.includesComments,
            followsCommentAutoSave: next.profileImportBatchID == nil && next.creatorID == nil
          )
        }
        self.activeCaptureTask = work
        do {
          let captured = try await work.value
          if let batchID = next.profileImportBatchID,
             let location = self.profileImportItemLocation(batchID: batchID, itemID: next.id) {
            self.profileImportBatches[location.batch].items[location.item].phase = .completed(captured.taskID)
            self.profileImportCompletionRevision += 1
            self.persistProfileImportBatches()
          }
          self.pendingCaptures.removeAll { $0.id == next.id }
        } catch let failure as BrowserCaptureRelayFailure {
          self.recordCaptureFailure(urlString: next.urlString, code: failure.code)
          // 页面在浏览器里落地成平台错误页时，真正该告诉调用方的是那次抓取的错误码
          // （例如小红书缺访问码），这样 needs_new_link 和重试策略才是对的。
          let underlying = failure.underlyingCaptureError
          self.updatePendingPhase(next.id, .failed(failure.userMessage))
          if let index = self.pendingCaptures.firstIndex(where: { $0.id == next.id }) {
            self.pendingCaptures[index].failureCode = underlying.map { String(describing: $0) } ?? failure.code
            self.pendingCaptures[index].needsNewLink = underlying?.needsDifferentLink ?? false
            self.pendingCaptures[index].isBrowserRelaying = false
          }
        } catch let error as ManualLinkError {
          if error != .cancelled { self.recordCaptureFailure(urlString: next.urlString, code: String(describing: error)) }
          self.updatePendingPhase(next.id, .failed(
            CaptureRouteGuidance.failureMessage(for: error, url: URL(string: next.urlString))
          ))
          if let index = self.pendingCaptures.firstIndex(where: { $0.id == next.id }) {
            self.pendingCaptures[index].failureCode = String(describing: error)
            self.pendingCaptures[index].needsNewLink = error.needsDifferentLink
          }
          if next.profileImportBatchID != nil, error.needsDifferentLink {
            self.profileImportItemsNeedingNewLink.insert(next.id)
          }
        } catch is CancellationError {
          if let batchID = next.profileImportBatchID,
             let location = self.profileImportItemLocation(batchID: batchID, itemID: next.id),
             self.profileImportBatches[location.batch].items[location.item].phase.isActive {
            self.profileImportBatches[location.batch].items[location.item].phase = .cancelled
            self.persistProfileImportBatches()
          }
          self.pendingCaptures.removeAll { $0.id == next.id }
        } catch {
          // 入库阶段的失败（写库被拒）已由 CaptureIngestService 记过，这里不重复记。
          if !(error is StorageWriteGateFailure) { self.recordCaptureFailure(urlString: next.urlString, code: "unexpected") }
          self.updatePendingPhase(next.id, .failed("这条链接没能保存，资料库没有任何改动，可以再试一次。"))
        }
        self.activeCaptureID = nil
        self.activeCaptureTask = nil
      }
    }
  }

  /// 抓取阶段的失败（还没走到入库）计入诊断计数：平台和错误码，不含链接。
  private func recordCaptureFailure(urlString: String, code: String) {
    outcomeStore?.recordFailure(platform: CaptureOutcomeStore.platformToken(forURLString: urlString), code: code)
  }

  /// 单条链接的完整捕获流程；由队列 worker 串行调用。
  private func performCapture(
    value: String,
    pendingID: UUID,
    requestedAction: CaptureRequestedAction?,
    downloadsVideo: Bool,
    suppressesAutomaticEnrichment: Bool,
    creatorID: CreatorID? = nil,
    navigationIntent: CaptureNavigationIntent = .reveal,
    includesComments: Bool = false,
    followsCommentAutoSave: Bool = false
  ) async throws -> CurrentCapture {
    guard let ingestor else { throw ManualLinkError.network }
    var capturedDocument: CapturedDocument?
    var transcriptNotice: String?
    var browserRelayed = false
    var relayedEnvelope: CaptureWireEnvelope?
    do {
      let document: CapturedDocument
      let notice: String?
      do {
        // 调试开关：默认空数组，命令行写入命中的 host 时直接走代抓，用来验真实链路。
        if browserRelay != nil, BrowserCaptureDebugSwitch(defaults: defaults).forcesRelay(value) {
          throw ManualLinkError.extensionCaptureRequired
        }
        (document, notice) = try await readCapturedDocument(value: value)
      } catch let error as ManualLinkError
        where browserRelay != nil && BrowserCaptureRelayPolicy.shouldRelay(error) {
        // 汲作自己读不到（要登录、被验证页挡住、超时、只拿到壳）：不再让用户手动来，
        // 换成在用户浏览器里后台开一个标签，由扩展把这一页抓回来。
        setBrowserRelayActive(pendingID, true)
        let relayed: RelayedCapture
        do {
          relayed = try await browserRelay!.capture(urlString: value, pendingID: pendingID)
        } catch {
          setBrowserRelayActive(pendingID, false)
          throw error
        }
        setBrowserRelayActive(pendingID, false)
        document = relayed.document
        relayedEnvelope = relayed.envelope
        notice = nil
        browserRelayed = true
      }
      transcriptNotice = notice
      capturedDocument = document
      try Task.checkCancellation()
      // Substantive WeChat articles keep their inline images even when they
      // also carry an embedded-video descriptor. Pure video captures do not.
      if RemoteMarkdownImageStagingPolicy.allows(document),
         let imageCache, let resources = imageResources {
        if document.platform == "wechat", let articleURL = URL(string: document.url) {
          let note = MarkdownNoteFrontmatter.parse(document.text)
          await imageCache.stageWeChatImages(
            bodyImageURLs: MarkdownRemoteImageReferences.absoluteHTTPSURLs(in: note.body).map(\.absoluteString),
            coverImageURL: nil,
            articleURL: articleURL,
            captureID: document.requestID,
            resources: resources
          )
        } else {
          // Existing generic/GitHub staging keeps its broader policy unchanged.
          await imageCache.stageRemoteMarkdownImages(
            markdown: document.text,
            captureID: document.requestID,
            resources: resources
          )
        }
      }
      // Image staging is an await point. A user cancellation during that work
      // must be observed before the irreversible history commit begins.
      try Task.checkCancellation()
      // A committed SQLite write cannot honestly be reported as cancelled.
      updatePendingPhase(pendingID, .saving)
      let accepted: CurrentCapture
      if let relayedEnvelope {
        // 代抓内容的「来源」要按浏览器抓取记，入库仍用队列的意图（下载/不抢焦点）。
        accepted = try await ingestor.ingest(
          document: document,
          envelope: relayedEnvelope,
          requestedAction: requestedAction,
          suppressesAutomaticEnrichment: suppressesAutomaticEnrichment,
          navigationIntent: navigationIntent
        )
      } else {
        accepted = try await ingestor.ingest(
          document,
          requestedAction: requestedAction,
          suppressesAutomaticEnrichment: suppressesAutomaticEnrichment,
          navigationIntent: navigationIntent
        )
      }
      if let creatorID {
        do {
          guard let history else { throw RepositoryFailure.unavailable }
          try history.attachCreatorWork(creatorID: creatorID, taskID: accepted.taskID)
          if navigationIntent == .reveal {
            bumpCreatorAssociationRevision()
          }
        } catch RepositoryFailure.invalidInput {
          captureNotice = "这条内容已保存，但已经归在另一位博主名下，没有改归属。"
        } catch {
          captureNotice = "这条内容已保存，但没能归入该博主。可在「全部博主」里稍后重试。"
        }
      }
      if completedCaptureIDs.count >= 100, let evicted = completedCaptureIDs.keys.first {
        completedCaptureIDs.removeValue(forKey: evicted)
        captureDownloadStatuses.removeValue(forKey: evicted)
      }
      let relayedMedia: CaptureMedia? = {
        guard case let .v2(envelope) = relayedEnvelope else { return nil }
        return CurrentCaptureMediaPreview.favoriteMedia(envelope.media)
      }()
      let mediaToDownload = document.media ?? relayedMedia
      let mediaPageURL: String = {
        if case let .v2(envelope) = relayedEnvelope, !envelope.media.pageURL.isEmpty {
          return envelope.media.pageURL
        }
        return document.url
      }()
      completedCaptureIDs[value] = accepted.taskID
      captureDownloadStatuses[value] = downloadsVideo ? (mediaToDownload == nil ? "no_media_found" : "unavailable") : "not_requested"
      markClipboardURLHandled(value)
      // Signed media URLs must be downloaded in the same flow; never stored for later.
      if downloadsVideo, let media = mediaToDownload, let onMediaCaptured {
        // Pass page URL so CDN downloads can set a public Referer (no cookies).
        captureDownloadStatuses[value] = "downloading"
        await onMediaCaptured(media, accepted.taskID, accepted.snapshotID, mediaPageURL)
        let stored = try? history?.detail(taskID: accepted.taskID).media
        captureDownloadStatuses[value] = stored?.snapshotID == accepted.snapshotID ? "completed" : "failed"
        // 批量/AI 加入的条目不走「新内容自动处理」，这里单独把落地的视频交给本机转写队列。
        // 同一链接重抓换过视频时管线也不会再跑，走同一条队列。
        // 入队前先按当前视频判一次：已经有当前转写（同一视频重下）就不排，
        // 否则队列里会闪一下「已转写」。
        if captureDownloadStatuses[value] == "completed",
           let detail = try? history?.detail(taskID: accepted.taskID),
           !VideoTranscriptScope(detail).hasCurrentTranscript,
           suppressesAutomaticEnrichment || requestedAction == .save
             || VideoTranscriptScope(detail).videoChanged {
          onBatchVideoDownloaded?(accepted.taskID)
        }
      }
      // 扩展代抓时评论已按同一份设置一起送回来了，不再由 App 重读一遍覆盖它。
      // 短链（v.douyin.com）认不出平台，换成抓到的页面地址再认。
      if !browserRelayed,
         let pageURL = [value, document.url].lazy.compactMap(URL.init(string:)).first(where: { CommentCapture.platform(for: $0) != nil }),
         let limit = commentLimitAfterSave(pageURL: pageURL, includesComments: includesComments, followsAutoSave: followsCommentAutoSave) {
        await attachComments(pageURL: pageURL, limit: limit, taskID: accepted.taskID, snapshotID: accepted.snapshotID)
      }
      // 字幕是视频的主要内容：缺了就说清楚，比评论的提示更要紧。
      if let transcriptNotice { captureNotice = transcriptNotice }
      return accepted
    } catch {
      if let capturedDocument { imageCache?.discardStaged(captureID: capturedDocument.requestID) }
      throw error
    }
  }

  /// 浏览器扩展抓入的 X 帖子若因页面未展开（「显示更多」/「Show more」）或 DOM 改版缺失结构化元信息，
  /// 在后台用公开/匿名 GraphQL 端点静默补齐完整正文、配图与引用卡，并保留扩展已抓到的评论段。
  func enrichDegradedXBrowserCaptureIfNeeded(_ capture: CurrentCapture) async {
    guard capture.allowsAutomaticEnrichment,
          capture.document.platform == "x",
          capture.document.sourceLabel == "Current page DOM",
          let xResolver,
          let ingestor,
          let tweetID = XTweetResolver.tweetID(from: capture.document.url)
    else { return }

    let parsed = MarkdownNoteFrontmatter.parse(capture.document.text)
    let split = CommentsTabSplit.split(parsed.body)
    let trimmedBody = split.article.trimmingCharacters(in: .whitespacesAndNewlines)
    let lacksAuthor = parsed.author?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
    let looksUnexpanded = trimmedBody.hasSuffix("显示更多")
      || trimmedBody.hasSuffix("Show more")
      || capture.document.completeness != "full_article"
    guard lacksAuthor || looksUnexpanded else { return }

    guard let resolved = await xResolver.resolveTweet(id: tweetID) else { return }
    let baseDoc = resolved.capturedDocument(
      createdAt: ISO8601DateFormatter().string(from: Date())
    )
    let enrichedText: String = {
      guard !split.comments.isEmpty else { return baseDoc.text }
      return "\(baseDoc.text)\n\n\(split.comments)"
    }()
    let enrichedDoc = CapturedDocument(
      requestID: UUID().uuidString.lowercased(),
      createdAt: baseDoc.createdAt,
      origin: baseDoc.origin,
      url: baseDoc.url,
      title: baseDoc.title,
      platform: baseDoc.platform,
      method: baseDoc.method,
      text: enrichedText,
      completeness: baseDoc.completeness,
      capturedAt: baseDoc.capturedAt,
      sourceLabel: baseDoc.sourceLabel,
      usedCookie: false,
      media: baseDoc.media
    )
    if RemoteMarkdownImageStagingPolicy.allows(enrichedDoc),
       let imageCache, let resources = imageResources {
      await imageCache.stageRemoteMarkdownImages(
        markdown: enrichedDoc.text,
        captureID: enrichedDoc.requestID,
        resources: resources
      )
    }
    guard let accepted = try? await ingestor.ingest(
      enrichedDoc,
      suppressesAutomaticEnrichment: true,
      navigationIntent: capture.navigationIntent
    ) else { return }
    imageCache?.promote(
      captureID: enrichedDoc.requestID,
      taskID: accepted.taskID,
      snapshotID: accepted.snapshotID
    )
  }

  /// 从链接读出页面。App 自己的直读/渲染路径都在这；全部失败时由调用方决定要不要代抓。
  private func readCapturedDocument(value: String) async throws -> (document: CapturedDocument, notice: String?) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if let xResolver, let tweetID = XTweetResolver.tweetID(from: trimmed) {
      // X 直抓只有 SPA 外壳；改用公开端点取回整条推文（正文/图片/视频直链）。
      guard let tweet = await xResolver.resolveTweet(id: tweetID) else {
        throw ManualLinkError.network
      }
      return (tweet.capturedDocument(createdAt: ISO8601DateFormatter().string(from: Date())), nil)
    }
    if let url = URL(string: trimmed),
       WeChatWebCapturePolicy.isCandidate(url) {
      return (try await weChatCapture.capture(url: url), nil)
    }
    if let url = URL(string: trimmed),
       DouyinURL.matches(url),
       let douyinCapture {
      do {
        return (try await captureService.capture(urlString: value), nil)
      } catch ManualLinkError.extensionCaptureRequired {
        // Public Douyin HTML is often only a client-rendered shell. Keep the
        // public adapter first, then fall back to the App's isolated WebKit
        // session instead of saving shell chrome or making the user repeat
        // the same URL through the extension.
        return (try await douyinCapture.capture(url: url), nil)
      }
    }
    if let url = URL(string: trimmed),
       RenderedPageExtraction.isYouTubeWatch(url),
       let makeRenderedCapture {
      let result = try await youTubeCapture(url: url, value: value, makeRendered: makeRenderedCapture)
      return (result.document, result.notice)
    }
    if let url = URL(string: trimmed),
       RenderedPageCapturePolicy.prefersRendering(url),
       let makeRenderedCapture {
      return (try await renderedOrDirectCapture(url: url, value: value, rendered: makeRenderedCapture()), nil)
    }
    return (try await captureService.capture(urlString: value), nil)
  }

  private func setBrowserRelayActive(_ id: UUID, _ active: Bool) {
    guard let index = pendingCaptures.firstIndex(where: { $0.id == id }) else { return }
    pendingCaptures[index].isBrowserRelaying = active
  }

  /// YouTube：字幕是视频的主要内容。视频有字幕却没取到（字幕接口被拦、文字记录面板没加载出来）
  /// 时，换一个新的隐藏网页再取一次；还取不到才用已拿到的标题简介（或 HTML 直读），并在保存后
  /// 提示，不悄悄存一个缺字幕的版本（2026-10-02：App 里抓 YouTube 约四分之一没字幕）。
  private func youTubeCapture(
    url: URL,
    value: String,
    makeRendered: @MainActor () -> any RenderedPageCapturing
  ) async throws -> (document: CapturedDocument, notice: String?) {
    var best: CapturedDocument?
    var trackCount: Int?
    var lastError: Error?
    for attempt in 0..<2 {
      if attempt > 0 { try await Task.sleep(for: .seconds(3)) }
      try Task.checkCancellation()
      let rendered = makeRendered()
      do {
        let document = try await rendered.capture(url: url)
        if let count = rendered.captionTrackCount { trackCount = count }
        if RenderedPageExtraction.hasTranscript(document) { return (document, nil) }
        if best.map({ document.characterCount > $0.characterCount }) ?? true { best = document }
      } catch ManualLinkError.cancelled {
        throw ManualLinkError.cancelled
      } catch {
        lastError = error
      }
      // 视频本来就没有字幕：再取一次也不会有。
      if trackCount == 0 { break }
    }
    let notice = RenderedPageExtraction.missingTranscriptNotice(captionTrackCount: trackCount)
    if let best, best.characterCount >= 300 { return (best, notice) }
    do {
      return (try await captureService.capture(urlString: value), notice)
    } catch {
      if let best { return (best, notice) }
      throw lastError ?? error
    }
  }

  /// 先在隐藏网页里跑扩展同款提取；打不开、被拦或只拿到很少的字时，再用 HTML 直读
  /// 补一次，取字多的那份。验证页、登录墙这类明确结论不再被直读结果掩盖。
  private func renderedOrDirectCapture(
    url: URL,
    value: String,
    rendered: any RenderedPageCapturing
  ) async throws -> CapturedDocument {
    let renderedResult: Result<CapturedDocument, Error>
    do {
      renderedResult = .success(try await rendered.capture(url: url))
    } catch ManualLinkError.cancelled {
      throw ManualLinkError.cancelled
    } catch {
      renderedResult = .failure(error)
    }
    try Task.checkCancellation()
    if case let .success(document) = renderedResult, document.characterCount >= 300 {
      return document
    }
    if !RenderedPageCapturePolicy.allowsDirectFallback(url) {
      return try renderedResult.get()
    }
    do {
      let direct = try await captureService.capture(urlString: value)
      if case let .success(document) = renderedResult, document.characterCount >= direct.characterCount {
        return document
      }
      return direct
    } catch {
      if case let .success(document) = renderedResult { return document }
      if case let .failure(renderedError) = renderedResult,
         let manual = renderedError as? ManualLinkError,
         [.loginRequired, .verificationRequired].contains(manual) {
        throw manual
      }
      throw error
    }
  }

  private func profileImportItemLocation(batchID: UUID, itemID: UUID) -> (batch: Int, item: Int)? {
    guard let batch = profileImportBatches.firstIndex(where: { $0.id == batchID }),
          let item = profileImportBatches[batch].items.firstIndex(where: { $0.id == itemID })
    else { return nil }
    return (batch, item)
  }

  /// 批次日志是全量 JSON 重写：每条作品每次状态变化都写一遍，50 条导入就是 200 次
  /// 主线程编码加原子写盘。合并 300ms 内的变化，编码和写盘放到后台。
  private var profileImportJournalSaveTask: Task<Void, Never>?
  private func persistProfileImportBatches() {
    guard let profileImportJournal else { return }
    profileImportJournalSaveTask?.cancel()
    profileImportJournalSaveTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, let self else { return }
      // 日志对象不是 Sendable，写盘留在主线程；合并后一批状态变化只写一次，
      // 已经把 200 次写压到个位数。
      do {
        try profileImportJournal.save(self.profileImportBatches)
      } catch {
        self.captureNotice = "批次进度暂时无法保存；本次保存仍会继续，但重启后可能无法恢复。"
      }
    }
  }

  func cancelFetch() { guard canCancelFetch else { return }; task?.cancel(); task = nil; state = .idle }
  func dismiss() {
    if isFetching { cancelFetch(); isPresented = false }
    else if !isSaving { isPresented = false }
  }
}
