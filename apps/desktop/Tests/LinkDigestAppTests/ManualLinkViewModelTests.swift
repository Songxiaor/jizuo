import AppKit
import Foundation
import XCTest
@testable import LinkDigestAdapters
@testable import LinkDigestApp
@testable import LinkDigestCore

/// 卡住一次同步写事务的闸门。
///
/// 这里原来是 actor + `Task.detached`：写事务闭包是同步的、跑在协作线程上，为了
/// 告诉测试「我进来了」必须先起一个 Task，再阻塞等它跑完。协作线程池不保证在
/// 已有线程被阻塞时立刻再开一条，于是那个通知任务可能永远排不上号——测试没有
/// 任何输出地永久挂起，只能靠整轮超时被杀掉。
///
/// 现在「进入」和「放行」都走纯 DispatchSemaphore，不需要任何 Swift 并发调度；
/// 等待方用 `awaitSignal` 轮询，谁也不按住谁。
private final class ManualVMCommitGate: @unchecked Sendable {
  fileprivate let enteredSignal = DispatchSemaphore(value: 0)
  private let releaseSignal = DispatchSemaphore(value: 0)

  func enterAndWaitForRelease() {
    enteredSignal.signal()
    releaseSignal.wait()
  }

  func waitForEntry(
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    try await awaitSignal(enteredSignal, label: "写事务进入", file: file, line: line)
  }

  func release() { releaseSignal.signal() }
}

private final class ManualVMBlockingCommit: @unchecked Sendable {
  private let gate: ManualVMCommitGate

  init(gate: ManualVMCommitGate) { self.gate = gate }

  func block() { gate.enterAndWaitForRelease() }
}

private final class ManualVMWriteCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func increment() { lock.withLock { value += 1 } }
  var count: Int { lock.withLock { value } }
}

private final class ManualVMRepository: HistoryRepository, @unchecked Sendable {
  let accessMode: HistoryRepositoryAccessMode = .writable
  private let lock = NSLock()
  private let blockingCommit: ManualVMBlockingCommit?
  private var accepted: [CapturedDocument] = []
  private var existingCanonicalURLs: Set<String>
  private var canonicalLookupCount = 0
  private var canonicalLookupFailure: RepositoryFailure?
  init(blockingCommit: ManualVMBlockingCommit? = nil, existingCanonicalURLs: Set<String> = []) {
    self.blockingCommit = blockingCommit
    self.existingCanonicalURLs = existingCanonicalURLs
  }
  func acceptCapture(_ command: AcceptCaptureCommand) throws -> AcceptCaptureResult {
    blockingCommit?.block()
    lock.withLock { accepted.append(command.document) }
    return .init(taskID: TaskID(), snapshotID: ContentSnapshotID(), taskWasCreated: true, snapshotWasCreated: true, deliveryWasReplayed: false)
  }
  var acceptedDocuments: [CapturedDocument] { lock.withLock { accepted } }
  func createRun(_: CreateRunCommand) throws -> CreateRunResult { throw RepositoryFailure.invalidInput }
  func markRunRunning(_: MarkRunRunningCommand) throws { throw RepositoryFailure.invalidInput }
  func savePartialArtifact(_: SavePartialArtifactCommand) throws { throw RepositoryFailure.invalidInput }
  func finishRun(_: FinishRunCommand) throws { throw RepositoryFailure.invalidInput }
  func recoverInterruptedRuns(at _: Int64) throws -> Int { 0 }
  func containsCanonicalURL(_ canonicalURL: CanonicalURL) throws -> Bool {
    try lock.withLock {
      canonicalLookupCount += 1
      if let canonicalLookupFailure { throw canonicalLookupFailure }
      return existingCanonicalURLs.contains(canonicalURL.value)
    }
  }
  func existingXTweetIDs(in tweetIDs: Set<String>) throws -> Set<String> {
    try lock.withLock {
      if let canonicalLookupFailure { throw canonicalLookupFailure }
      let wanted = Set(tweetIDs.filter(XBookmarksSyncRequest.isValidTweetID))
      var found = Set<String>()
      for url in existingCanonicalURLs {
        if let id = XBookmarksSyncRequest.tweetID(fromCanonicalURL: url), wanted.contains(id) {
          found.insert(id)
        }
      }
      return found
    }
  }
  var lookupCount: Int { lock.withLock { canonicalLookupCount } }
  func addCanonicalURL(_ value: String) { _ = lock.withLock { existingCanonicalURLs.insert(value) } }
  func failCanonicalLookup(with failure: RepositoryFailure) { lock.withLock { canonicalLookupFailure = failure } }
  func historyPage(limit _: Int, after _: HistoryPageCursor?) throws -> HistoryPage { throw RepositoryFailure.notFound }
  func detail(taskID _: TaskID) throws -> HistoryDetailProjection { throw RepositoryFailure.notFound }
  func exportProjection(taskID _: TaskID) throws -> HistoryExportProjection { throw RepositoryFailure.notFound }
  func deleteTask(taskID _: TaskID) throws { throw RepositoryFailure.notFound }

  private var attachedPairs: [(CreatorID, TaskID)] = []
  private var creatorsByIdentity: [CreatorIdentity: CreatorSummary] = [:]
  func upsertCreator(_ command: UpsertCreatorCommand) throws -> CreatorSummary {
    lock.withLock {
      if var existing = creatorsByIdentity[command.identity] {
        existing = .init(
          id: existing.id,
          identity: existing.identity,
          profileURL: command.profileURL,
          displayName: command.displayName ?? existing.displayName,
          avatarURL: command.avatarURL ?? existing.avatarURL,
          pinnedRank: existing.pinnedRank,
          savedWorkCount: existing.savedWorkCount,
          createdAtMilliseconds: existing.createdAtMilliseconds,
          updatedAtMilliseconds: command.nowMilliseconds
        )
        creatorsByIdentity[command.identity] = existing
        return existing
      }
      let created = CreatorSummary(
        id: CreatorID(),
        identity: command.identity,
        profileURL: command.profileURL,
        displayName: command.displayName,
        avatarURL: command.avatarURL,
        pinnedRank: nil,
        savedWorkCount: 0,
        createdAtMilliseconds: command.nowMilliseconds,
        updatedAtMilliseconds: command.nowMilliseconds
      )
      creatorsByIdentity[command.identity] = created
      return created
    }
  }
  func attachCreatorWork(creatorID: CreatorID, taskID: TaskID) throws {
    lock.withLock { attachedPairs.append((creatorID, taskID)) }
  }
  var attachedCreatorWorks: [(CreatorID, TaskID)] { lock.withLock { attachedPairs } }
}

private final class ManualVMClipboard: ClipboardReading, @unchecked Sendable {
  private var value: String?; private let lock = NSLock(); private var count = 0
  init(_ value: String?) { self.value = value }
  func string() -> String? { lock.withLock { count += 1 }; return value }
  var reads: Int { lock.withLock { count } }
  func set(_ value: String?) { lock.withLock { self.value = value } }
}

private struct ManualVMFetcher: WebPageFetcher {
  func fetch(url: URL) async throws -> WebPageFetchResult {
    .init(url: url, html: "<article>Manual view model fixture has enough article words to be extracted.</article>", contentType: "text/html")
  }
}

private final class ManualVMTrackingFetcher: WebPageFetcher, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [URL] = []

  func fetch(url: URL) async throws -> WebPageFetchResult {
    lock.withLock { values.append(url) }
    return .init(
      url: url,
      html: "<article>Generic server route keeps its existing extraction behavior.</article>",
      contentType: "text/html"
    )
  }

  var fetchedURLs: [URL] { lock.withLock { values } }
}

private struct ManualVMXhsMissingTokenAdapter: SourceAdapting {
  func takesOwnership(of url: URL) -> Bool { XiaohongshuURL.matches(url) }
  func capture(url _: URL) async throws -> CapturedDocument {
    throw ManualLinkError.shareLinkMissingToken
  }
}

private struct ManualVMDouyinShellAdapter: SourceAdapting {
  func takesOwnership(of url: URL) -> Bool { DouyinURL.matches(url) }
  func capture(url _: URL) async throws -> CapturedDocument {
    throw ManualLinkError.extensionCaptureRequired
  }
}

@MainActor
private final class ManualVMDouyinCapture: DouyinWebCapturing {
  private(set) var capturedURLs: [URL] = []

  func capture(url: URL) async throws -> CapturedDocument {
    capturedURLs.append(url)
    return CapturedDocument(
      createdAt: "2026-07-27T00:00:00Z",
      origin: .manualLink,
      url: "https://www.douyin.com/video/7661288207509769506",
      title: "食伤生财真相：盲派讲透",
      platform: "douyin",
      method: "douyin_rendered_webkit",
      text: """
        ---
        author: "青山言"
        aweme_id: "7661288207509769506"
        ---

        # 食伤生财真相：盲派讲透
        """,
      completeness: "best_effort",
      capturedAt: "2026-07-27T00:00:00Z",
      sourceLabel: "fixture"
    )
  }
}

private actor ManualVMMediaCallbackCounter {
  private(set) var count = 0
  func increment() { count += 1 }
}

@MainActor
private final class ManualVMFlakyDouyinMediaCapture: DouyinWebCapturing {
  private(set) var attempts = 0

  func capture(url: URL) async throws -> CapturedDocument {
    attempts += 1
    if attempts == 1 { throw ManualLinkError.network }
    return CapturedDocument(
      createdAt: "2026-09-05T00:00:00Z",
      origin: .manualLink,
      url: url.absoluteString,
      title: "批量主页作品",
      platform: "douyin",
      method: "douyin_rendered_webkit",
      text: "# 批量主页作品",
      completeness: "best_effort",
      capturedAt: "2026-09-05T00:00:00Z",
      sourceLabel: "fixture",
      media: .init(platform: "douyin", videoURL: "https://media.example.test/video.mp4")
    )
  }
}

@MainActor
private final class ManualVMBlockingDouyinCapture: DouyinWebCapturing {
  private var started = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func capture(url: URL) async throws -> CapturedDocument {
    started = true
    let pending = waiters
    waiters.removeAll()
    pending.forEach { $0.resume() }
    try await Task.sleep(for: .seconds(30))
    throw ManualLinkError.network
  }

  func waitForStart() async {
    if started { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

@MainActor
private final class ManualVMWeChatCapture: WeChatWebCapturing {
  private(set) var capturedURLs: [URL] = []
  private let result: CapturedDocument?

  init(result: CapturedDocument? = nil) { self.result = result }

  func capture(url: URL) async throws -> CapturedDocument {
    capturedURLs.append(url)
    if let result { return result }
    return CapturedDocument(
      createdAt: "2026-07-21T00:00:00Z",
      origin: .manualLink,
      url: url.absoluteString,
      title: "WeChat fixture",
      platform: "wechat",
      method: "wkwebview_inline_js",
      text: "Rendered WeChat fixture body.",
      completeness: "best_effort",
      capturedAt: "2026-07-21T00:00:00Z",
      sourceLabel: "手动链接（公众号内置网页）"
    )
  }
}

private final class ManualVMGitHubResource: SafeResourceFetching, @unchecked Sendable {
  private let values: [String: SafeResourceResponse]
  init(_ values: [String: SafeResourceResponse]) { self.values = values }
  func fetchResource(_ request: SafeResourceRequest) async throws -> SafeResourceResponse {
    values[request.url.absoluteString] ?? .init(url: request.url, statusCode: 404, contentType: "application/json", body: Data())
  }
}

private actor ManualVMBlockingImageResource: SafeResourceFetching {
  private var didStart = false
  private var startWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func fetchResource(_ request: SafeResourceRequest) async throws -> SafeResourceResponse {
    didStart = true
    let waiters = startWaiters
    startWaiters.removeAll()
    waiters.forEach { $0.resume() }
    await withCheckedContinuation { releaseWaiters.append($0) }
    return .init(
      url: request.url,
      statusCode: 404,
      contentType: "application/octet-stream",
      body: Data()
    )
  }

  func waitForStart() async {
    guard !didStart else { return }
    await withCheckedContinuation { startWaiters.append($0) }
  }

  func release() {
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    waiters.forEach { $0.resume() }
  }
}

private actor ManualVMSink {
  private(set) var values: [CurrentCapture] = []
  private var valueWaiters: [CheckedContinuation<[CurrentCapture], Never>] = []

  func receive(_ value: CurrentCapture) {
    values.append(value)
    let waiters = valueWaiters
    valueWaiters.removeAll()
    waiters.forEach { $0.resume(returning: values) }
  }

  func waitForValues(count: Int) async -> [CurrentCapture] {
    guard values.count < count else { return values }
    return await withCheckedContinuation { valueWaiters.append($0) }
  }

  func snapshot() -> [CurrentCapture] { values }
}

@MainActor
final class ManualLinkViewModelTests: XCTestCase {
  /// 被测代码会调用 `NSApp.activate`；xctest 进程里没有应用对象，`NSApp` 为空直接崩溃，
  /// 整组测试只能跳过。先建好共享应用对象。
  override func setUp() {
    super.setUp()
    _ = NSApplication.shared
  }

  /// The whole point of the feature is "copy a link in WeChat, come back here".
  /// On macOS that app switch does not move `scenePhase`, so wiring the check to
  /// scenePhase alone made the banner fire once at launch and never again —
  /// which is exactly how it shipped and failed. App activation must re-check
  /// even though scenePhase never left `.active`.
  func testReturningToTheAppRechecksTheClipboardEvenWhenScenePhaseNeverChanged() {
    let clipboard = ManualVMClipboard("https://example.test/first")
    let model = makeModel(clipboard: clipboard)

    model.handleScenePhase(.active)
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/first")

    // User leaves, copies something else, comes back. scenePhase stays .active.
    model.ignoreClipboardSuggestion()
    clipboard.set("https://example.test/second")
    model.handleApplicationDidBecomeActive()

    XCTAssertEqual(clipboard.reads, 2, "Activation must trigger a fresh read")
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/second")
  }

  func testActivationStillDropsNonURLClipboardWithoutPublishingIt() {
    let clipboard = ManualVMClipboard("我的验证码是 482913，请勿告诉他人")
    let model = makeModel(clipboard: clipboard)

    model.handleApplicationDidBecomeActive()

    XCTAssertNil(model.clipboardSuggestion, "Non-URL clipboard text must never surface")
    XCTAssertEqual(model.input, "")
    XCTAssertEqual(model.state, .idle)
  }

  func testActiveSceneReadsOnceAndDropsNonHTTPSClipboardWithoutPublishingIt() {
    let clipboard = ManualVMClipboard("https://Example.test/article#private")
    let model = makeModel(clipboard: clipboard)

    model.handleScenePhase(.active)
    model.handleScenePhase(.active)

    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/article")
    XCTAssertEqual(model.clipboardSuggestion?.host, "example.test")
    XCTAssertEqual(model.input, "")
    XCTAssertEqual(model.state, .idle)

    model.handleScenePhase(.background)
    clipboard.set("http://example.test/private")
    model.handleScenePhase(.active)
    XCTAssertEqual(clipboard.reads, 2)
    XCTAssertNil(model.clipboardSuggestion)
    XCTAssertEqual(model.input, "")
    XCTAssertEqual(model.state, .idle)
  }

  func testIgnoreResetsWhenClipboardChangesAndHistoryCanonicalMatchNeverPrompts() {
    let clipboard = ManualVMClipboard("https://example.test/first")
    let repository = ManualVMRepository(existingCanonicalURLs: ["https://example.test/already"])
    let model = makeModel(clipboard: clipboard, repository: repository)

    model.handleScenePhase(.active)
    model.ignoreClipboardSuggestion()
    XCTAssertNil(model.clipboardSuggestion)

    model.handleScenePhase(.background)
    clipboard.set("https://example.test/second")
    model.handleScenePhase(.active)
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/second")

    model.handleScenePhase(.background)
    clipboard.set("https://example.test/first")
    model.handleScenePhase(.active)
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/first")

    model.handleScenePhase(.background)
    clipboard.set("https://EXAMPLE.test/already#fragment")
    model.handleScenePhase(.active)
    XCTAssertNil(model.clipboardSuggestion)
    XCTAssertGreaterThanOrEqual(repository.lookupCount, 3)
  }

  func testIgnoredClipboardHashSurvivesAFreshViewModelAndHonorsDetectionSwitch() {
    let suite = "capture.ignored.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }

    let clipboard = ManualVMClipboard("https://example.test/ignored")
    let first = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: clipboard,
      userDefaults: defaults
    )
    first.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    first.handleScenePhase(.active)
    XCTAssertEqual(first.clipboardSuggestion?.canonicalURL, "https://example.test/ignored")
    first.ignoreClipboardSuggestion()
    XCTAssertNil(first.clipboardSuggestion)

    let second = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: clipboard,
      userDefaults: defaults
    )
    second.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    second.handleScenePhase(.active)
    XCTAssertNil(second.clipboardSuggestion, "忽略必须按链接哈希持久化，重启后不再提示")

    defaults.set(false, forKey: ProviderSettingsView.clipboardLinkDetectionKey)
    clipboard.set("https://example.test/another")
    let disabled = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: clipboard,
      userDefaults: defaults
    )
    disabled.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    disabled.handleScenePhase(.active)
    XCTAssertNil(disabled.clipboardSuggestion, "开关关闭时不得检测剪贴板链接")
  }

  func testIgnoreSurvivesBackgroundAndActiveWithoutASecondLookupForUnchangedClipboard() {
    let clipboard = ManualVMClipboard("https://example.test/first")
    let repository = ManualVMRepository()
    let model = makeModel(clipboard: clipboard, repository: repository)
    model.handleScenePhase(.active)
    model.ignoreClipboardSuggestion()
    XCTAssertEqual(repository.lookupCount, 1)

    model.handleScenePhase(.background)
    model.handleScenePhase(.active)
    XCTAssertEqual(clipboard.reads, 2)
    XCTAssertEqual(repository.lookupCount, 1)
    XCTAssertNil(model.clipboardSuggestion)
  }

  func testLookupFailureAndSensitiveClipboardTextFailClosedWithoutPublishingOrWriting() {
    let failingClipboard = ManualVMClipboard("https://example.test/private")
    let failingRepository = ManualVMRepository()
    failingRepository.failCanonicalLookup(with: .unavailable)
    let failingModel = makeModel(clipboard: failingClipboard, repository: failingRepository)
    failingModel.handleScenePhase(.active)
    XCTAssertEqual(failingClipboard.reads, 1)
    XCTAssertEqual(failingRepository.lookupCount, 1)
    XCTAssertNil(failingModel.clipboardSuggestion)
    XCTAssertEqual(failingModel.input, "")
    XCTAssertNil(failingModel.errorMessage)
    XCTAssertTrue(failingRepository.acceptedDocuments.isEmpty)

    let sensitiveClipboard = ManualVMClipboard("验证码 840193 password=not-a-url")
    let sensitiveRepository = ManualVMRepository()
    let sensitiveModel = makeModel(clipboard: sensitiveClipboard, repository: sensitiveRepository)
    sensitiveModel.handleScenePhase(.active)
    XCTAssertEqual(sensitiveClipboard.reads, 1)
    XCTAssertEqual(sensitiveRepository.lookupCount, 0)
    XCTAssertNil(sensitiveModel.clipboardSuggestion)
    XCTAssertEqual(sensitiveModel.input, "")
    XCTAssertNil(sensitiveModel.errorMessage)
    XCTAssertTrue(sensitiveRepository.acceptedDocuments.isEmpty)
  }

  func testActiveBeforeConfigureDefersExactLookupWithoutSecondClipboardRead() {
    let clipboard = ManualVMClipboard("https://example.test/deferred")
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: clipboard)
    model.handleScenePhase(.active)
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(repository.lookupCount, 0)
    XCTAssertNil(model.clipboardSuggestion)

    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { _ in })
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(repository.lookupCount, 1)
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/deferred")
  }

  func testCaptureRechecksHistoryAndDoesNotFetchWhenSuggestionBecameExisting() {
    let clipboard = ManualVMClipboard("https://mp.weixin.qq.com/s/late-history")
    let genericFetcher = ManualVMTrackingFetcher()
    let weChatCapture = ManualVMWeChatCapture()
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(captureService: .init(fetcher: genericFetcher), weChatCapture: weChatCapture, clipboard: clipboard)
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { _ in })
    model.handleScenePhase(.active)
    repository.addCanonicalURL("https://mp.weixin.qq.com/s/late-history")

    model.captureClipboardSuggestion()
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertNil(model.clipboardSuggestion)
    XCTAssertEqual(model.input, "")
    XCTAssertFalse(model.isPresented)
    XCTAssertTrue(weChatCapture.capturedURLs.isEmpty)
    XCTAssertTrue(genericFetcher.fetchedURLs.isEmpty)
    XCTAssertTrue(repository.acceptedDocuments.isEmpty)
  }

  func testCaptureRecheckFailureDismissesSuggestionWithoutClipboardReadOrCapture() {
    let clipboard = ManualVMClipboard("https://mp.weixin.qq.com/s/recheck-failure")
    let genericFetcher = ManualVMTrackingFetcher()
    let weChatCapture = ManualVMWeChatCapture()
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(captureService: .init(fetcher: genericFetcher), weChatCapture: weChatCapture, clipboard: clipboard)
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { _ in })
    model.handleScenePhase(.active)
    XCTAssertNotNil(model.clipboardSuggestion)
    repository.failCanonicalLookup(with: .unavailable)

    model.captureClipboardSuggestion()
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertNil(model.clipboardSuggestion)
    XCTAssertEqual(model.input, "")
    XCTAssertEqual(model.state, .idle)
    XCTAssertNil(model.errorMessage)
    XCTAssertFalse(model.isPresented)
    XCTAssertTrue(weChatCapture.capturedURLs.isEmpty)
    XCTAssertTrue(genericFetcher.fetchedURLs.isEmpty)
    XCTAssertTrue(repository.acceptedDocuments.isEmpty)
  }

  func testClipboardSuggestionCaptureDoesNotReadAgainAndUsesExistingWeChatAndGenericRoutes() async {
    let clipboard = ManualVMClipboard("https://mp.weixin.qq.com/s/rendered")
    let genericFetcher = ManualVMTrackingFetcher()
    let weChatCapture = ManualVMWeChatCapture()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(captureService: .init(fetcher: genericFetcher), weChatCapture: weChatCapture, clipboard: clipboard)
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { await sink.receive($0) })

    model.handleScenePhase(.active)
    model.captureClipboardSuggestion()
    _ = await sink.waitForValues(count: 1)
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(weChatCapture.capturedURLs.map(\.absoluteString), ["https://mp.weixin.qq.com/s/rendered"])
    XCTAssertTrue(genericFetcher.fetchedURLs.isEmpty)
    for _ in 0..<100 where model.isBusy { await Task.yield() }
    XCTAssertFalse(model.isBusy)

    model.handleScenePhase(.background)
    clipboard.set("https://example.test/article")
    model.handleScenePhase(.active)
    model.captureClipboardSuggestion()
    _ = await sink.waitForValues(count: 2)
    XCTAssertEqual(clipboard.reads, 2)
    XCTAssertEqual(genericFetcher.fetchedURLs.map(\.absoluteString), ["https://example.test/article"])
  }

  func testWeChatUsesRenderedBackendWhileOtherHostsKeepGenericFetcher() async {
    let genericFetcher = ManualVMTrackingFetcher()
    let weChatCapture = ManualVMWeChatCapture()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: genericFetcher),
      weChatCapture: weChatCapture,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )

    model.open()
    model.input = "https://mp.weixin.qq.com/s/rendered"
    model.submit()
    _ = await sink.waitForValues(count: 1)
    XCTAssertEqual(weChatCapture.capturedURLs.map(\.absoluteString), ["https://mp.weixin.qq.com/s/rendered"])
    XCTAssertTrue(genericFetcher.fetchedURLs.isEmpty)
    XCTAssertEqual(repository.acceptedDocuments.first?.method, "wkwebview_inline_js")

    model.open()
    model.input = "https://example.test/article"
    model.submit()
    _ = await sink.waitForValues(count: 2)
    XCTAssertEqual(genericFetcher.fetchedURLs.map(\.absoluteString), ["https://example.test/article"])
    XCTAssertEqual(weChatCapture.capturedURLs.count, 1)
  }

  func testWeChatFetchingUsesMinimalProgressMessage() {
    let model = makeModel(clipboard: ManualVMClipboard(nil))
    model.input = "https://mp.weixin.qq.com/s/article"
    XCTAssertEqual(model.fetchingMessage, "正在保存…")
    model.input = "https://example.test/article"
    XCTAssertEqual(model.fetchingMessage, "正在安全读取网页…")
  }

  func testRemoteImageStagingKeepsSubstantiveWeChatArticlesWithEmbeddedVideo() {
    let article = capturedDocument(
      platform: "wechat",
      text: "公众号正文有足够的实质内容，并且包含一张正文图片和一个内嵌视频。这里继续补充真实段落，用于确认文章主体不是封面或视频海报。",
      hasMedia: true
    )
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.allows(article))
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(platform: "wechat", text: "短文", hasMedia: true)))
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(
      platform: "wechat",
      text: "![](https://mmbiz.qpic.cn/mmbiz_jpg/this-is-a-very-long-image-only-cdn-path/640?wx_fmt=jpeg)",
      hasMedia: true
    )))
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(platform: "douyin", text: article.text, hasMedia: true)))
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(platform: "generic", text: article.text, hasMedia: true)))
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(platform: "generic", text: article.text, hasMedia: false)))

    // 抖音图文帖（无视频 media，正文内联 douyinpic 图片）应放行图片下载；
    // 抖音视频帖或纯文字帖不放行。
    let imagePost = capturedDocument(
      platform: "douyin",
      text: "# 韩系穿搭合集\n\n今天分享几套 OOTD。\n\n![](https://p3-sign.douyinpic.com/tos-cn-i-0813c001/abc.webp?x=1)\n\n![](https://p6-sign.douyinpic.com/tos-cn-i-0813c001/def.webp?y=2)",
      hasMedia: false
    )
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.allows(imagePost))
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.isDouyinImagePost(imagePost))
    // 图文帖有视频 media 时不算图文帖。
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(
      platform: "douyin", text: imagePost.text, hasMedia: true
    )))
    // 抖音纯文字帖（无 douyinpic 图片）不放行。
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.allows(capturedDocument(
      platform: "douyin", text: "# 视频标题\n\n一段文案", hasMedia: false
    )))

    // X 帖子的正文图片（含引用配图）来自 pbs.twimg.com，即使帖子带视频也要下载。
    let xWithVideoAndImage = capturedDocument(
      platform: "x",
      text: "正文\n\n![](https://pbs.twimg.com/media/abc.jpg)",
      hasMedia: true
    )
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.allows(xWithVideoAndImage))
    XCTAssertTrue(RemoteMarkdownImageStagingPolicy.isXPostWithBodyImages(xWithVideoAndImage))
    // 纯文字 X 帖子（无图）走原有分支：无 media 时仍放行、有 media 时不放行。
    XCTAssertFalse(RemoteMarkdownImageStagingPolicy.isXPostWithBodyImages(
      capturedDocument(platform: "x", text: "只有文字", hasMedia: true)
    ))
  }

  func testWeChatImageFailureIsFailOpenAndStillCommitsArticle() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("linkdigest-wechat-manual.\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let document = CapturedDocument(
      createdAt: "2026-07-21T00:00:00Z",
      origin: .manualLink,
      url: "https://mp.weixin.qq.com/s/article",
      title: "Fixture",
      platform: "wechat",
      method: "wkwebview_inline_js",
      text: "---\naccount_name: \"公众号\"\ncover_image: \"https://mmbiz.qpic.cn/cover.png\"\n---\n\n这是一段足够长的公众号正文，用来确认图片下载失败时仍然可以保存文章本身，而不是把增强资源当作正文入库的前置条件。\n\n![](https://mmbiz.qpic.cn/body.png)",
      completeness: "best_effort",
      capturedAt: "2026-07-21T00:00:00Z",
      sourceLabel: "fixture"
    )
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      weChatCapture: ManualVMWeChatCapture(result: document),
      clipboard: ManualVMClipboard(nil),
      imageCache: GitHubREADMEImageCache(applicationSupportRoot: root),
      imageResources: ManualVMGitHubResource([:])
    )
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { await sink.receive($0) })
    model.open(); model.input = document.url; model.submit()
    _ = await sink.waitForValues(count: 1)
    XCTAssertEqual(repository.acceptedDocuments.count, 1)
    XCTAssertEqual(repository.acceptedDocuments.first?.text, document.text)
  }

  func testClipboardIsReadOnlyOnExplicitClickAndInvalidValueShowsSafeError() {
    let clipboard = ManualVMClipboard("not a URL")
    let model = makeModel(clipboard: clipboard)
    XCTAssertEqual(clipboard.reads, 0)
    model.open()
    XCTAssertEqual(clipboard.reads, 0)
    model.readClipboardAndOpen()
    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertTrue(model.isPresented)
    XCTAssertEqual(model.errorMessage, "剪贴板里的内容不是有效网页链接。")
  }

  func testExplicitClipboardReadExtractsTheSingleURLFromDouyinShareText() {
    let clipboard = ManualVMClipboard(
      "1.53 复制打开抖音，看看【呜呼bomb的图文作品】非常推荐git上这个讲Harness的课程《lea... https://v.douyin.com/ez9W9I65x-U/ QxF:/ Q@k.Ch 04/17 :7pm"
    )
    let model = makeModel(clipboard: clipboard)

    model.readClipboardAndOpen()

    XCTAssertEqual(clipboard.reads, 1)
    XCTAssertEqual(model.input, "https://v.douyin.com/ez9W9I65x-U/")
    XCTAssertTrue(model.isPresented)
    XCTAssertNil(model.errorMessage)
  }

  func testConfirmedDuplicateRecaptureSavesWithoutDownloadOrEnrichment() throws {
    let existing = "https://www.douyin.com/video/7682114530020740387"
    let repository = ManualVMRepository(existingCanonicalURLs: [try CanonicalURL(existing).value])
    let model = makeModel(clipboard: ManualVMClipboard(nil), repository: repository)

    model.open()
    model.input = existing
    model.submit()
    XCTAssertTrue(model.isDuplicatePromptPresented)
    XCTAssertTrue(model.pendingCaptures.isEmpty)

    model.confirmDuplicateSubmit()
    XCTAssertFalse(model.isDuplicatePromptPresented)
    XCTAssertEqual(model.pendingCaptures.count, 1)
    XCTAssertEqual(model.pendingCaptures[0].requestedAction, .save)
    XCTAssertFalse(model.pendingCaptures[0].downloadsVideo)
    XCTAssertTrue(model.pendingCaptures[0].suppressesAutomaticEnrichment)

    model.open()
    model.input = "https://example.test/ordinary"
    model.submit()
    let ordinary = model.pendingCaptures.last
    XCTAssertEqual(ordinary?.urlString, "https://example.test/ordinary")
    XCTAssertNil(ordinary?.requestedAction)
    XCTAssertEqual(ordinary?.downloadsVideo, true)
    XCTAssertEqual(ordinary?.suppressesAutomaticEnrichment, false)
  }

  func testHistoricalRecapturePrefillsExistingCaptureSheetWithoutReadingClipboard() {
    let clipboard = ManualVMClipboard("https://private.example.test/clipboard")
    let model = makeModel(clipboard: clipboard)

    model.openForRecapture("https://www.douyin.com/note/7673819714897187302")

    XCTAssertTrue(model.isPresented)
    XCTAssertEqual(model.input, "https://www.douyin.com/note/7673819714897187302")
    XCTAssertEqual(model.state, .idle)
    XCTAssertEqual(clipboard.reads, 0)
  }

  func testAutomaticClipboardSuggestionDoesNotPublishDouyinShareText() {
    let clipboard = ManualVMClipboard(
      "复制打开抖音 https://v.douyin.com/UX1kjPiekmQ/ 这段文字不应自动显示"
    )
    let model = makeModel(clipboard: clipboard)

    model.handleApplicationDidBecomeActive()

    XCTAssertNil(model.clipboardSuggestion)
    XCTAssertEqual(model.input, "")
  }

  func testManualSubmitQueuesOnlyTheURLExtractedFromShareText() async {
    let tracker = ManualVMTrackingFetcher()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: tracker),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )

    model.open()
    model.input =
      "4.82 复制打开抖音，看看【青山言的作品】 https://v.douyin.com/UX1kjPiekmQ/ 01/12 h@o.QK :8pm YMj:/"
    model.submit()
    _ = await sink.waitForValues(count: 1)

    XCTAssertEqual(tracker.fetchedURLs.map(\.absoluteString), ["https://v.douyin.com/UX1kjPiekmQ/"])
    XCTAssertEqual(repository.acceptedDocuments.first?.url, "https://v.douyin.com/UX1kjPiekmQ/")
  }

  func testDouyinPublicShellFallsBackToRenderedCapture() async {
    let rendered = ManualVMDouyinCapture()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )

    model.open()
    model.input =
      "复制打开抖音【青山言的作品】 https://v.douyin.com/UX1kjPiekmQ/ 01/12"
    model.submit()
    _ = await sink.waitForValues(count: 1)

    XCTAssertEqual(rendered.capturedURLs.map(\.absoluteString), ["https://v.douyin.com/UX1kjPiekmQ/"])
    XCTAssertEqual(repository.acceptedDocuments.first?.url, "https://www.douyin.com/video/7661288207509769506")
    XCTAssertEqual(repository.acceptedDocuments.first?.method, "douyin_rendered_webkit")
  }

  func testShareTextWithMultipleWebLinksFailsClosed() {
    let model = makeModel(clipboard: ManualVMClipboard(nil))
    model.open()
    model.input = "比较 https://example.test/one 和 https://example.test/two"

    model.submit()

    XCTAssertTrue(model.isPresented)
    XCTAssertEqual(model.errorMessage, "请输入一条完整网页链接，或只包含一条链接的分享文案。")
    XCTAssertTrue(model.pendingCaptures.isEmpty)
  }

  func testSubmitMarksClipboardHandledSoReturningToAppDoesNotReshowSuggestion() {
    let clipboard = ManualVMClipboard("https://example.test/queued")
    let model = makeModel(clipboard: clipboard)

    model.handleApplicationDidBecomeActive()
    XCTAssertEqual(model.clipboardSuggestion?.canonicalURL, "https://example.test/queued")

    model.open()
    model.input = "https://example.test/queued"
    model.submit()

    model.handleApplicationDidBecomeActive()
    XCTAssertNil(
      model.clipboardSuggestion,
      "刚提交过的链接不应在切回窗口时再弹剪贴板建议，即使剪贴板里仍是同一条"
    )
  }

  func testManualSubmitCommitsThenPublishesManualDocument() async {
    let clipboard = ManualVMClipboard(nil)
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = makeModel(clipboard: clipboard, repository: repository, sink: sink)
    let sheetClosed = expectation(description: "sheet closes after publication")
    let presentationObserver = model.$isPresented.dropFirst().sink {
      if !$0 { sheetClosed.fulfill() }
    }
    model.open(); model.input = "https://example.test/article"; model.submit()
    let published = await sink.waitForValues(count: 1)
    await fulfillment(of: [sheetClosed], timeout: 1)
    presentationObserver.cancel()
    XCTAssertEqual(repository.acceptedDocuments.count, 1)
    XCTAssertEqual(repository.acceptedDocuments.first?.origin, .manualLink)
    XCTAssertEqual(published.count, 1)
    XCTAssertEqual(published.first?.document.origin, .manualLink)
    XCTAssertFalse(model.isPresented)
    XCTAssertEqual(model.state, .idle)
  }

  func testGitHubReadmeFixtureFlowsThroughManualIngestWithMarkdownBody() async {
    let api = URL(string: "https://api.github.com/repos/octo/learning/readme")!
    let resource = ManualVMGitHubResource([
      api.absoluteString: .init(url: api, statusCode: 200, contentType: "text/plain", body: Data("# Learning\n\nREADME body for summary.".utf8))
    ])
    let adapter = GitHubRepositorySourceAdapter(resources: resource)
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher(), sourceAdapters: [adapter]),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { await sink.receive($0) })
    model.open(); model.input = "https://github.com/octo/learning"; model.submit()
    let published = await sink.waitForValues(count: 1)
    XCTAssertEqual(repository.acceptedDocuments.first?.text, "# Learning\n\nREADME body for summary.")
    XCTAssertEqual(published.first?.document.method, "github_readme_api")
    XCTAssertEqual(published.first?.document.platform, "github")
  }

  /// 队列化契约（2026-07-24）：提交即入队关窗；保存进行中体现在队列条目的
  /// saving 阶段，发布仍必须等 commit 返回；成功后条目移出队列。
  func testQueuedSubmitClosesSheetImmediatelyAndPublishesOnlyAfterCommit() async throws {
    let commitGate = ManualVMCommitGate()
    let repository = ManualVMRepository(blockingCommit: .init(gate: commitGate))
    let sink = ManualVMSink()
    let model = makeModel(clipboard: ManualVMClipboard(nil), repository: repository, sink: sink)

    model.open(); model.input = "https://example.test/article"; model.submit()

    // 入队即关窗：用户不再守着弹窗等待。
    XCTAssertFalse(model.isPresented)
    XCTAssertEqual(model.input, "")
    XCTAssertEqual(model.pendingCaptures.count, 1)

    try await commitGate.waitForEntry()
    XCTAssertEqual(model.pendingCaptures.first?.phase, .saving)
    let valuesBeforeCommit = await sink.snapshot()
    XCTAssertTrue(valuesBeforeCommit.isEmpty, "CurrentCapture must not publish before commit returns")
    XCTAssertTrue(repository.acceptedDocuments.isEmpty, "the repository has not committed the document")

    commitGate.release()
    let published = await sink.waitForValues(count: 1)

    XCTAssertEqual(repository.acceptedDocuments.count, 1)
    XCTAssertEqual(published.count, 1)
    XCTAssertEqual(published.first?.document.origin, .manualLink)
    // 成功后条目移出队列。
    let clock = ContinuousClock(); let deadline = clock.now + .seconds(2)
    while !model.pendingCaptures.isEmpty, clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(model.pendingCaptures.isEmpty)
    XCTAssertEqual(model.state, .idle)
  }

  func testQueuedCaptureCancellationDoesNotRunWriteOperation() async throws {
    let storageWriteGate = StorageWriteGate(initialAvailability: .writable)
    let commitGate = ManualVMCommitGate()
    let blockingCommit = ManualVMBlockingCommit(gate: commitGate)
    let queuedWrites = ManualVMWriteCounter()
    // 第一条写事务会一直卡在闸门上。放到普通并发队列执行，阻塞的就不是协作线程
    // 池的线程——否则下面 `queued` 那条任务可能永远排不到线程，测试挂死。
    let blockingExecutor = BlockingWorkExecutor()
    let first = Task {
      try await withTaskExecutorPreference(blockingExecutor) {
        try await storageWriteGate.performCaptureWrite(
          operation: { blockingCommit.block() },
          mapFailure: { _ in .writeFailed }
        )
      }
    }
    try await commitGate.waitForEntry()

    let queued = Task {
      try await storageWriteGate.performCaptureWrite(
        operation: { queuedWrites.increment() },
        mapFailure: { _ in .writeFailed }
      )
    }
    await storageWriteGate.waitForQueuedCaptureAttempt()
    queued.cancel()
    do {
      _ = try await awaitValue(queued, label: "queued capture")
      XCTFail("a queued capture must finish as cancelled")
    } catch is CancellationError {
      // Expected: cancellation removes the waiter before repository work begins.
    }
    XCTAssertEqual(queuedWrites.count, 0)

    commitGate.release()
    _ = try await awaitValue(first, label: "blocking capture")
    XCTAssertEqual(queuedWrites.count, 0)
  }

  func testCancellingDuringImageStagingDoesNotCommitCapture() async {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("linkdigest-cancel-image-staging.\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let imageResource = ManualVMBlockingImageResource()
    let document = CapturedDocument(
      createdAt: "2026-09-07T00:00:00Z",
      origin: .manualLink,
      url: "https://mp.weixin.qq.com/s/cancel-during-images",
      title: "取消图片暂存",
      platform: "wechat",
      method: "fixture",
      text: "这是一段足够长的公众号正文，用来确保图片暂存已经真正开始，然后在落库之前取消当前任务。"
        + "\n\n![](https://mmbiz.qpic.cn/body.png)",
      completeness: "full_article",
      capturedAt: "2026-09-07T00:00:00Z",
      sourceLabel: "fixture"
    )
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      weChatCapture: ManualVMWeChatCapture(result: document),
      clipboard: ManualVMClipboard(nil),
      imageCache: GitHubREADMEImageCache(applicationSupportRoot: root),
      imageResources: imageResource
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )
    model.open()
    model.input = document.url
    model.submit()
    await imageResource.waitForStart()
    guard let activeID = model.pendingCaptures.first?.id else {
      return XCTFail("图片暂存开始时应保留活动队列项")
    }

    model.removePendingCapture(activeID)
    await imageResource.release()
    try? await Task.sleep(for: .milliseconds(100))

    XCTAssertTrue(repository.acceptedDocuments.isEmpty, "暂存 await 后必须先观察取消，不能进入 ingest")
    XCTAssertTrue(model.pendingCaptures.isEmpty)
    let published = await sink.snapshot()
    XCTAssertTrue(published.isEmpty)
  }

  func testProfileImportQueueSkipsInvalidExistingAndInBatchDuplicates() throws {
    let existing = "https://www.douyin.com/video/7000000000000000001"
    let repository = ManualVMRepository(existingCanonicalURLs: [try CanonicalURL(existing).value])
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )

    let outcome = model.enqueueProfileImport(
      canonicalURLs: [
        existing,
        "https://www.douyin.com/video/7000000000000000002?from=profile",
        "https://www.douyin.com/video/7000000000000000002",
        "https://www.douyin.com/user/not-a-work",
      ],
      downloadsVideo: false
    )

    XCTAssertEqual(outcome, .init(queued: 1, skipped: 3))
    XCTAssertEqual(model.pendingCaptures.count, 1)
    XCTAssertEqual(model.pendingCaptures[0].urlString, "https://www.douyin.com/video/7000000000000000002")
    XCTAssertEqual(model.pendingCaptures[0].requestedAction, .save)
    XCTAssertFalse(model.pendingCaptures[0].downloadsVideo)
    XCTAssertTrue(model.pendingCaptures[0].suppressesAutomaticEnrichment)
  }

  func testProfileImportReservesAllFiveCardsBeforeSerialCaptureCompletes() async {
    let rendered = ManualVMBlockingDouyinCapture()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )

    let candidates = (1...5).map { index in
      profileSeed("700000000000000000\(index)", preview: "第 \(index) 条")
    }
    let outcome = model.enqueueProfileImport(candidates: candidates, downloadsVideo: false)

    XCTAssertEqual(outcome, .init(queued: 5, skipped: 0))
    XCTAssertEqual(model.profileImportBatches.count, 1)
    XCTAssertEqual(model.profileImportBatches[0].items.map(\.seed.previewText), candidates.map(\.previewText))
    XCTAssertEqual(model.profileImportBatches[0].items.count, 5, "worker 启动前后都必须保留全部预留卡")
    XCTAssertEqual(model.pendingCaptures.count, 5, "执行队列必须串行，但不能延迟建其余卡")

    await rendered.waitForStart()
    XCTAssertEqual(model.profileImportBatches[0].items.count, 5)
    for item in model.profileImportBatches[0].items {
      model.cancelProfileImportItem(batchID: model.profileImportBatches[0].id, itemID: item.id)
    }
  }

  func testProfileImportFailureDoesNotBlockFollowingReservedCard() async {
    let rendered = ManualVMFlakyDouyinMediaCapture()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )

    _ = model.enqueueProfileImport(
      candidates: [profileSeed("7000000000000000011"), profileSeed("7000000000000000012")],
      downloadsVideo: false
    )
    let captures = await sink.waitForValues(count: 1)
    let clock = ContinuousClock(), deadline = clock.now + .seconds(2)
    while model.profileImportBatches[0].completedCount != 1, clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }

    if case .failed = model.profileImportBatches[0].items[0].phase {} else {
      XCTFail("第一条失败必须原位保留")
    }
    if case .completed = model.profileImportBatches[0].items[1].phase {} else {
      XCTFail("第一条失败不能阻塞第二条")
    }
    XCTAssertEqual(captures.first?.navigationIntent, .keepCurrent)
  }

  func testProfileImportFailureCanRetryAndDefaultDoesNotDownloadVideo() async {
    let rendered = ManualVMFlakyDouyinMediaCapture()
    let mediaCallbacks = ManualVMMediaCallbackCounter()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil),
      onMediaCaptured: { _, _, _, _ in await mediaCallbacks.increment() }
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )
    _ = model.enqueueProfileImport(
      canonicalURLs: ["https://www.douyin.com/video/7000000000000000003"],
      downloadsVideo: false
    )

    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while model.pendingCaptures.first.map({ if case .failed = $0.phase { true } else { false } }) != true,
          clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    guard let failedID = model.pendingCaptures.first?.id else {
      return XCTFail("首次失败后应保留单条队列项")
    }
    if case .failed = model.pendingCaptures[0].phase {} else { XCTFail("首次抓取应显示失败") }

    model.retryPendingCapture(failedID)
    let captures = await sink.waitForValues(count: 1)
    XCTAssertEqual(rendered.attempts, 2)
    XCTAssertEqual(captures.first?.requestedAction, .save)
    XCTAssertEqual(captures.first?.allowsAutomaticEnrichment, false)
    XCTAssertEqual(captures.first?.navigationIntent, .keepCurrent)
    let mediaCallbackCount = await mediaCallbacks.count
    XCTAssertEqual(mediaCallbackCount, 0)
  }

  func testRemovingActiveProfileImportCancelsRenderedCaptureWithoutSaving() async {
    let rendered = ManualVMBlockingDouyinCapture()
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    _ = model.enqueueProfileImport(
      canonicalURLs: ["https://www.douyin.com/video/7000000000000000004"],
      downloadsVideo: false
    )
    await rendered.waitForStart()
    guard let activeID = model.pendingCaptures.first?.id else {
      return XCTFail("应有正在读取的队列项")
    }

    model.removePendingCapture(activeID)
    try? await Task.sleep(for: .milliseconds(40))
    XCTAssertTrue(model.pendingCaptures.isEmpty)
    XCTAssertTrue(repository.acceptedDocuments.isEmpty)
    XCTAssertEqual(model.profileImportBatches.first?.items.first?.phase, .cancelled)
  }

  func testEnqueueXBookmarksSkipsInvalidAndInBatchDuplicatesAndQueuesTheRest() {
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 }, captureSink: { _ in }
    )
    let outcome = model.enqueueXBookmarks([
      "2080312096865271866",
      "2080312096865271866", // 滚动重复采到，跳过
      "not-a-number",        // 非法 id，跳过
      "1234567890123",
    ])
    XCTAssertEqual(outcome.queued, 2)
    XCTAssertEqual(outcome.skipped, 2)
    XCTAssertEqual(model.pendingCaptures.count, 2)
    // 队列里是 x.com 状态链接，抓取时会走 X 解析分支。
    XCTAssertTrue(model.pendingCaptures.allSatisfy { $0.urlString.hasPrefix("https://x.com/i/status/") })
  }

  func testEnqueueXBookmarksSilentlySkipsWhatIsAlreadyInLibrary() throws {
    // 已在库的推文全部静默跳过——批量场景不能对每条弹重复确认框。
    // 落库是 /用户名/status/id，入队查的是 id，两种 URL 必须算同一条。
    let seeded = try CanonicalURL("https://x.com/alice/status/1234567890123").value
    let repository = ManualVMRepository(existingCanonicalURLs: [seeded])
    let model = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 }, captureSink: { _ in }
    )
    let outcome = model.enqueueXBookmarks(["1234567890123"])
    XCTAssertEqual(outcome, .init(queued: 0, skipped: 1))
    XCTAssertTrue(model.pendingCaptures.isEmpty)
  }

  func testEnqueueXBookmarksAlsoSkipsIStatusFormAlreadyInLibrary() throws {
    let seeded = try CanonicalURL("https://x.com/i/status/1234567890123").value
    let repository = ManualVMRepository(existingCanonicalURLs: [seeded])
    let model = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 }, captureSink: { _ in }
    )
    let outcome = model.enqueueXBookmarks(["1234567890123"])
    XCTAssertEqual(outcome, .init(queued: 0, skipped: 1))
  }

  func testPresentProfileCandidatesMergesSameHomepageAndConflictsOnDifferentUnsavedSelection() {
    let model = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let alice = XProfileCandidatesRequest(
      requestId: "a1",
      profileURL: "https://x.com/alice",
      authorID: "alice",
      items: [.init(id: "1234567890123", url: "https://x.com/alice/status/1234567890123", previewText: "A")]
    )
    XCTAssertEqual(model.presentProfileCandidates(alice), 1)
    XCTAssertTrue(model.pendingCaptures.isEmpty)
    XCTAssertNil(model.browserProfileImportConflict)
    model.browserProfileImportModel?.toggleSelection("1234567890123")
    XCTAssertEqual(
      model.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "a2",
          profileURL: "https://x.com/alice",
          authorID: "alice",
          items: [
            .init(id: "1234567890123", url: "https://x.com/alice/status/1234567890123", previewText: "A"),
            .init(id: "1234567890456", url: "https://x.com/alice/status/1234567890456", previewText: "B"),
          ]
        )
      ),
      2
    )
    XCTAssertNil(model.browserProfileImportConflict)
    XCTAssertEqual(model.browserProfileImportModel?.selectedIDs, ["1234567890123"])
    XCTAssertEqual(model.browserProfileImportModel?.candidates.count, 2)

    XCTAssertEqual(
      model.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "b1",
          profileURL: "https://x.com/bob",
          authorID: "bob",
          items: [.init(id: "2234567890123", url: "https://x.com/bob/status/2234567890123", previewText: "C")]
        )
      ),
      1
    )
    XCTAssertEqual(model.browserProfileImportConflict?.incomingAuthorID, "bob")
    XCTAssertEqual(model.browserProfileImportModel?.currentAuthorID, "alice")
    XCTAssertEqual(model.browserProfileImportModel?.selectedIDs, ["1234567890123"])
    model.replaceIncomingBrowserProfile()
    XCTAssertNil(model.browserProfileImportConflict)
    XCTAssertEqual(model.browserProfileImportModel?.currentAuthorID, "bob")
    XCTAssertTrue(model.pendingCaptures.isEmpty)
  }

  func testReplaceUsesCapturedRequestAfterConflictWasCleared() {
    let host = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let visible = DouyinProfileImportViewModel(manualLink: host)
    visible.input = "https://x.com/alice"
    visible.start()
    visible.acceptNavigation(URL(string: "https://x.com/alice")!)
    _ = visible.merge(
      DouyinProfileDOMSnapshot(
        status: "ready",
        profileAuthorID: "alice",
        profileName: "Alice",
        activeTab: "Posts",
        candidates: [
          DouyinProfileDOMCandidate(
            url: "https://x.com/alice/status/1234567890123",
            authorID: "alice",
            previewText: "A",
            coverURL: nil,
            publishedText: "Now"
          )
        ]
      )
    )
    visible.toggleSelection("1234567890123")
    host.attachVisibleProfileImport(visible)
    XCTAssertEqual(
      host.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "ext-bob",
          profileURL: "https://x.com/bob",
          authorID: "bob",
          items: [.init(id: "2234567890123", url: "https://x.com/bob/status/2234567890123", previewText: "C")]
        )
      ),
      1
    )
    guard let captured = host.browserProfileImportConflict?.incoming else {
      return XCTFail("conflict should capture the incoming request")
    }
    XCTAssertEqual(captured.authorID, "bob")
    host.cancelIncomingBrowserProfile()
    XCTAssertNil(host.browserProfileImportConflict)
    XCTAssertEqual(visible.currentAuthorID, "alice")
    XCTAssertEqual(visible.selectedIDs, ["1234567890123"])
    host.replaceIncomingBrowserProfile(captured)
    XCTAssertNil(host.browserProfileImportConflict)
    XCTAssertEqual(visible.currentAuthorID, "bob")
    XCTAssertTrue(visible.selectedIDs.isEmpty)
    XCTAssertEqual(visible.candidates.map(\.workID), ["2234567890123"])
    XCTAssertTrue(host.pendingCaptures.isEmpty)
  }

  func testVisibleEmbeddedXImportAdoptsSameAuthorWithoutSecondSheet() {
    let host = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let visible = DouyinProfileImportViewModel(manualLink: host)
    visible.input = "https://x.com/alice"
    visible.start()
    visible.acceptNavigation(URL(string: "https://x.com/alice")!)
    _ = visible.merge(
      DouyinProfileDOMSnapshot(
        status: "ready",
        profileAuthorID: "alice",
        profileName: "Alice",
        activeTab: "Posts",
        candidates: [
          DouyinProfileDOMCandidate(
            url: "https://x.com/alice/status/1234567890123",
            authorID: "alice",
            previewText: "A",
            coverURL: nil,
            publishedText: "Now"
          )
        ]
      )
    )
    visible.toggleSelection("1234567890123")
    host.attachVisibleProfileImport(visible)
    XCTAssertEqual(
      host.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "ext-1",
          profileURL: "https://x.com/alice",
          authorID: "alice",
          profileName: "Alice",
          items: [
            .init(id: "1234567890123", url: "https://x.com/alice/status/1234567890123", previewText: "A"),
            .init(id: "1234567890456", url: "https://x.com/alice/status/1234567890456", previewText: "B"),
          ]
        )
      ),
      2
    )
    XCTAssertNil(host.browserProfileImportToken)
    XCTAssertNil(host.browserProfileImportModel)
    XCTAssertNil(host.browserProfileImportConflict)
    XCTAssertEqual(visible.discoverySource, .browserExtension)
    XCTAssertEqual(visible.selectedIDs, ["1234567890123"])
    XCTAssertEqual(visible.candidates.map(\.workID), ["1234567890123", "1234567890456"])
    XCTAssertTrue(host.pendingCaptures.isEmpty)
  }

  func testVisibleEmbeddedXImportConflictsOnDifferentAuthorWithSelection() {
    let host = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let visible = DouyinProfileImportViewModel(manualLink: host)
    visible.input = "https://x.com/alice"
    visible.start()
    visible.acceptNavigation(URL(string: "https://x.com/alice")!)
    _ = visible.merge(
      DouyinProfileDOMSnapshot(
        status: "ready",
        profileAuthorID: "alice",
        profileName: "Alice",
        activeTab: "Posts",
        candidates: [
          DouyinProfileDOMCandidate(
            url: "https://x.com/alice/status/1234567890123",
            authorID: "alice",
            previewText: "A",
            coverURL: nil,
            publishedText: "Now"
          )
        ]
      )
    )
    visible.toggleSelection("1234567890123")
    host.attachVisibleProfileImport(visible)
    XCTAssertEqual(
      host.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "ext-bob",
          profileURL: "https://x.com/bob",
          authorID: "bob",
          items: [.init(id: "2234567890123", url: "https://x.com/bob/status/2234567890123", previewText: "C")]
        )
      ),
      1
    )
    XCTAssertEqual(host.browserProfileImportConflict?.incomingAuthorID, "bob")
    XCTAssertEqual(visible.currentAuthorID, "alice")
    XCTAssertEqual(visible.selectedIDs, ["1234567890123"])
    XCTAssertNil(host.browserProfileImportToken)
    host.cancelIncomingBrowserProfile()
    XCTAssertNil(host.browserProfileImportConflict)
    XCTAssertEqual(visible.currentAuthorID, "alice")
  }

  func testDoesNotTreatDouyinSameAuthorIDAsXMerge() {
    let host = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let visible = DouyinProfileImportViewModel(manualLink: host)
    visible.input = "https://www.douyin.com/user/alice"
    visible.start()
    visible.acceptNavigation(URL(string: "https://www.douyin.com/user/alice")!)
    _ = visible.merge(
      DouyinProfileDOMSnapshot(
        status: "ready",
        profileAuthorID: "alice",
        profileName: "抖音爱丽丝",
        activeTab: "作品",
        candidates: [
          DouyinProfileDOMCandidate(
            url: "https://www.douyin.com/video/7000000000000000001",
            authorID: "alice",
            previewText: "抖音作品",
            coverURL: nil,
            publishedText: "Now"
          )
        ]
      )
    )
    visible.toggleSelection("7000000000000000001")
    host.attachVisibleProfileImport(visible)
    XCTAssertEqual(
      host.presentProfileCandidates(
        XProfileCandidatesRequest(
          requestId: "x-alice",
          profileURL: "https://x.com/alice",
          authorID: "alice",
          items: [.init(id: "1234567890123", url: "https://x.com/alice/status/1234567890123", previewText: "A")]
        )
      ),
      1
    )
    XCTAssertEqual(host.browserProfileImportConflict?.incomingAuthorID, "alice")
    XCTAssertEqual(visible.platform, .douyin)
    XCTAssertEqual(visible.currentAuthorID, "alice")
    XCTAssertEqual(visible.selectedIDs, ["7000000000000000001"])
    XCTAssertEqual(visible.discoverySource, .embeddedWebKit)
    XCTAssertNil(host.browserProfileImportToken)
  }

  func testDetachVisibleProfileImportClearsLifecycle() {
    let host = ManualLinkViewModel(captureService: .init(fetcher: ManualVMFetcher()), clipboard: ManualVMClipboard(nil))
    let visible = DouyinProfileImportViewModel(manualLink: host)
    visible.input = "https://x.com/alice"
    host.attachVisibleProfileImport(visible)
    XCTAssertTrue(host.activeProfileImportModel === visible)
    _ = host.presentProfileCandidates(
      XProfileCandidatesRequest(
        requestId: "ext-1",
        profileURL: "https://x.com/alice",
        authorID: "alice",
        items: [.init(id: "1234567890123", url: "https://x.com/alice/status/1234567890123", previewText: "A")]
      )
    )
    XCTAssertEqual(visible.candidates.count, 1)
    XCTAssertNil(host.browserProfileImportToken)
    host.detachVisibleProfileImport(visible)
    XCTAssertNil(host.activeProfileImportModel)
    XCTAssertNil(host.browserProfileImportModel)
    XCTAssertNil(host.browserProfileImportToken)
    XCTAssertNil(host.browserProfileImportConflict)
  }

  func testInvalidNonemptyInputExplainsWhySubmitIsDisabled() {
    let model = makeModel(clipboard: ManualVMClipboard(nil))
    model.input = "这不是网页链接"
    XCTAssertFalse(model.canSubmit)
    XCTAssertEqual(
      model.inputValidationMessage,
      "请输入一条完整网页链接，或只包含一条链接的分享文案。"
    )

    model.input = "https://example.test/article"
    XCTAssertTrue(model.canSubmit)
    XCTAssertNil(model.inputValidationMessage)
  }

  func testAutomaticModelCallDisclosureCountsIndependentRemoteSteps() {
    XCTAssertEqual(
      AutomaticModelCallDisclosure(
        autoSummarize: true,
        autoMindMap: true,
        mayAutoTidyVideoTranscript: false
      ).message,
      "添加后将自动保存并执行总结、脑图，预计产生 2 次模型调用。可在设置的「处理流程」里关闭。"
    )
    XCTAssertNil(
      AutomaticModelCallDisclosure(
        autoSummarize: false,
        autoMindMap: false,
        mayAutoTidyVideoTranscript: false
      ).message
    )
    XCTAssertTrue(
      AutomaticModelCallDisclosure(
        autoSummarize: false,
        autoMindMap: false,
        mayAutoTidyVideoTranscript: true
      ).message?.contains("额外产生 1 次模型调用") == true
    )
  }

  func testMissingTokenFailureIsRecordedAndRetryBlockedUntilNewLink() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CaptureOutcomeStore(applicationSupportRoot: root)
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher(), sourceAdapters: [ManualVMXhsMissingTokenAdapter()]),
      clipboard: ManualVMClipboard(nil)
    )
    model.outcomeStore = store
    model.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    let bare = "https://www.xiaohongshu.com/explore/65f0000000000000000000a1"
    let queued = try model.enqueueMCPLinks([bare], downloadsVideo: false)
    XCTAssertEqual(queued.first?["warning"], "missing_access_token")

    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while model.pendingCaptures.first.map({ if case .failed = $0.phase { true } else { false } }) != true,
          clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    let item = try XCTUnwrap(model.pendingCaptures.first)
    guard case .failed = item.phase else { return XCTFail("应当失败") }
    XCTAssertTrue(item.needsNewLink)
    XCTAssertEqual(item.failureCode, "shareLinkMissingToken")

    // 失败统计真的累加，且只存平台名与错误码，不存链接。
    let snap = store.snapshot()
    XCTAssertEqual(snap.platforms["xiaohongshu"]?.failed["shareLinkMissingToken"], 1)
    let text = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
    XCTAssertFalse(text.contains("65f0000000000000000000a1"))

    // 原样重试没用：保持失败，不重新排队。
    model.retryPendingCapture(item.id)
    guard case .failed = model.pendingCaptures.first?.phase else { return XCTFail("needsNewLink 时重试应被拦住") }

    // MCP 每天重送同一条裸链接时也一样：不重排，把真实错误码交回去让它换链接，
    // 而不是反复重抓或在 already_queued 上空转。
    let resubmitted = try model.enqueueMCPLinks([bare], downloadsVideo: false)
    XCTAssertEqual(resubmitted.first?["status"], "failed")
    XCTAssertEqual(resubmitted.first?["error_code"], "shareLinkMissingToken")
    XCTAssertEqual(resubmitted.first?["needs_new_link"], "true")
    XCTAssertEqual(resubmitted.first?["warning"], "missing_access_token")
    XCTAssertEqual(model.pendingCaptures.count, 1, "重提不能重复建项")

    // 「换链接」：窗口能打开才移除条目，并带上原链接。
    // （添加窗口现在不会停在 fetching/saving，遇忙保留条目的分支只做防御，测试里造不出来。）
    model.replacePendingCaptureLink(item.id)
    XCTAssertFalse(model.pendingCaptures.contains { $0.id == item.id }, "能打开时才移除")
    XCTAssertEqual(model.input, bare)
    XCTAssertTrue(model.isPresented)
  }

  private func makeModel(clipboard: ManualVMClipboard, repository: ManualVMRepository = ManualVMRepository(), sink: ManualVMSink = ManualVMSink()) -> ManualLinkViewModel {
    let suite = "manual-link-tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: clipboard,
      userDefaults: defaults
    )
    model.configure(history: HistoryApplicationService(repository: repository), storageWriteGate: StorageWriteGate(initialAvailability: .writable), nowMilliseconds: { 1 }, captureSink: { await sink.receive($0) })
    return model
  }

  func testProfileImportBindsCreatorAfterIngestNotAtEnqueue() async throws {
    let rendered = ManualVMDouyinCapture()
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(
        fetcher: ManualVMFetcher(),
        sourceAdapters: [ManualVMDouyinShellAdapter()]
      ),
      douyinCapture: rendered,
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )
    let creatorID = try XCTUnwrap(
      model.ensureDouyinCreator(
        authorID: "MS4wLjABAAAA-bind",
        profileURL: "https://www.douyin.com/user/MS4wLjABAAAA-bind",
        displayName: nil
      )
    )
    XCTAssertTrue(repository.attachedCreatorWorks.isEmpty, "入队时任务还不存在，不能先绑")
    _ = model.enqueueProfileImport(
      canonicalURLs: ["https://www.douyin.com/video/7661288207509769506"],
      downloadsVideo: false,
      creatorID: creatorID
    )
    XCTAssertEqual(model.pendingCaptures.first?.creatorID, creatorID)
    XCTAssertTrue(repository.attachedCreatorWorks.isEmpty, "抓取完成前不应查询并丢掉关联")
    let captures = await sink.waitForValues(count: 1)
    XCTAssertEqual(captures.count, 1)
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while (repository.attachedCreatorWorks.isEmpty || model.profileImportCompletionRevision == 0), clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(repository.attachedCreatorWorks.map(\.0), [creatorID])
    XCTAssertEqual(repository.attachedCreatorWorks.map(\.1), [captures[0].taskID])
    XCTAssertNil(model.captureNotice)
    XCTAssertGreaterThan(model.profileImportCompletionRevision, 0, "提交成功后才刷新批次计数与作品列表")
  }

  private func capturedDocument(platform: String, text: String, hasMedia: Bool) -> CapturedDocument {
    CapturedDocument(
      createdAt: "2026-07-21T00:00:00Z",
      origin: .browserCapture,
      url: platform == "wechat" ? "https://mp.weixin.qq.com/s/demo" : "https://example.test/item",
      title: "Fixture",
      platform: platform,
      method: "rendered_dom",
      text: text,
      completeness: "full_article",
      capturedAt: "2026-07-21T00:00:00Z",
      sourceLabel: "fixture",
      media: hasMedia ? CaptureMedia(platform: platform, videoURL: "https://media.example.test/video.mp4") : nil
    )
  }

  private func profileSeed(_ id: String, preview: String? = nil) -> ProfileImportCandidateSeed {
    ProfileImportCandidateSeed(
      workID: id,
      authorID: "creator-fixture",
      canonicalURL: "https://www.douyin.com/video/\(id)",
      previewText: preview,
      likes: "0",
      comments: nil,
      collects: "12"
    )
  }

  // MARK: - MCP 重新提交：失败条目不堵死重试

  /// 每天自动化重送同一条链接时，服务曾经对失败条目也返回 already_queued，
  /// 于是那一条永远存不进来。重新提交必须等同「重试」：真的再抓一次。
  @MainActor
  func testMCPResubmissionRequeuesFailedLinkInsteadOfBlockingIt() async throws {
    let fetcher = ManualVMCountingTimeoutFetcher()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: fetcher),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    let link = "https://example.org/mcp-retry-fixture"
    XCTAssertEqual(try model.enqueueMCPLinks([link], downloadsVideo: false).first?["status"], "queued")
    try await waitUntil { model.pendingCaptures.first.map { if case .failed = $0.phase { true } else { false } } == true }
    XCTAssertEqual(model.pendingCaptures.first?.failureCode, "timedOut")
    XCTAssertEqual(fetcher.fetches, 1)

    let again = try model.enqueueMCPLinks([link], downloadsVideo: false)
    XCTAssertEqual(again.first?["status"], "queued", "失败条目重提必须重新排队")
    XCTAssertEqual(again.first?["retried"], "true")
    XCTAssertEqual(model.pendingCaptures.count, 1, "重提不能重复建项")

    // 重排之后 worker 真的又跑了一次（这里仍然失败，所以停在第二次失败）。
    try await waitUntil { fetcher.fetches == 2 && model.pendingCaptures.first.map { if case .failed = $0.phase { true } else { false } } == true }
    XCTAssertEqual(fetcher.fetches, 2)
  }

  /// 抓取队列存活期间持有系统活动声明（阻止 App Nap 把页面加载拖过超时），队列空了释放。
  @MainActor
  func testCaptureQueueHoldsActivityAssertionUntilItDrains() async throws {
    let spy = ManualVMQueueActivitySpy()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: ManualVMClipboard(nil),
      captureQueueActivity: spy.activity
    )
    model.configure(
      history: HistoryApplicationService(repository: ManualVMRepository()),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    _ = try model.enqueueMCPLinks(["https://example.org/activity-fixture"], downloadsVideo: false)
    XCTAssertEqual(spy.begins, 1)
    XCTAssertEqual(spy.ends, 0)

    try await waitUntil { model.pendingCaptures.isEmpty }
    XCTAssertEqual(spy.begins, 1)
    XCTAssertEqual(spy.ends, 1, "队列清空后必须释放，不能一直按住系统不睡")
  }

  @MainActor
  private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }
  // MARK: - 浏览器代抓

  /// 汲作自己读不到时，自动改用浏览器扩展抓一次，并把内容照常入库；
  /// 排队项应完成，而不是停在「请手动用扩展保存」。
  @MainActor
  func testTimedOutFetchFallsBackToBrowserCaptureAndSaves() async throws {
    let repository = ManualVMRepository()
    let sink = ManualVMSink()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFailingFetcher(error: .timedOut)),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { await sink.receive($0) }
    )
    let relay = ManualVMFakeRelay(result: .success(try relayedCapture()))
    model.browserRelay = relay

    _ = try model.enqueueMCPLinks(["https://example.test/slow"], downloadsVideo: false)
    await waitForEmptyQueue(model)

    XCTAssertEqual(relay.requestedURLs, ["https://example.test/slow"])
    XCTAssertTrue(model.pendingCaptures.isEmpty, "代抓成功后排队项应完成，而不是留在失败里：\(model.pendingCaptures.map { "\($0.phase) code=\($0.failureCode ?? "-")" })")
    XCTAssertEqual(repository.acceptedDocuments.count, 1)
    XCTAssertEqual(repository.acceptedDocuments.first?.text, "浏览器里抓回来的正文")
  }

  /// 浏览器代抓返回 V2 信封（带 directFile 媒体描述符）时，队列应把其中的视频地址
  /// 交给下载回调，而不是因为 legacy `document.media == nil` 误报 `no_media_found`。
  @MainActor
  func testRelayedV2CaptureDownloadsDirectFileMediaWhenRequested() async throws {
    let repository = ManualVMRepository()
    let downloaded = SendableBox<[(videoURL: String, pageURL: String)]>([])
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFailingFetcher(error: .loginRequired)),
      clipboard: ManualVMClipboard(nil),
      onMediaCaptured: { media, _, _, pageURL in
        downloaded.mutate { $0.append((media.videoURL, pageURL)) }
      }
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    let v2Object: [String: Any] = [
      "version": 2,
      "requestId": "relay-v2-video",
      "createdAt": "2026-12-16T00:00:00Z",
      "source": [
        "kind": "browser_capture",
        "url": "https://www.xiaohongshu.com/explore/6b1c0ea0000000001100ce56",
        "title": "小红书视频",
        "platform": "xiaohongshu",
      ],
      "capture": [
        "method": "rendered_dom",
        "text": "浏览器里抓回来的视频配文",
        "characterCount": 12,
        "completeness": "full_article",
        "capturedAt": "2026-12-16T00:00:00Z",
      ],
      "evidence": ["sourceLabel": "test", "usedCookie": false],
      "media": [
        "kind": "directFile",
        "pageURL": "https://www.rednote.com/discovery/item/6b1c0ea0000000001100ce56?xsec_token=abc",
        "canonicalURL": "https://www.xiaohongshu.com/explore/6b1c0ea0000000001100ce56",
        "platform": "xiaohongshu",
        "ephemeralPlaybackURL": "https://sns-v14.rednotecdn.com/stream/1080p.mp4?sign=c&t=6a68c2f0",
        "mimeType": "video/mp4",
        "transcriptionCapability": "supported",
        "candidateCount": 1,
        "selectionReason": "singleCandidate",
        "playbackState": "playing",
      ],
    ]
    let v2Envelope = try CaptureWireEnvelope.decode(try JSONSerialization.data(withJSONObject: v2Object))
    guard case let .v2(wire) = v2Envelope else { return XCTFail("expected v2 envelope") }
    let relay = ManualVMFakeRelay(
      result: .success(RelayedCapture(document: CapturedDocument(wire: wire), envelope: v2Envelope))
    )
    model.browserRelay = relay

    let url = "https://www.rednote.com/discovery/item/6b1c0ea0000000001100ce56?xsec_token=abc"
    _ = try model.enqueueMCPLinks([url], downloadsVideo: true)
    await waitForEmptyQueue(model)

    XCTAssertEqual(downloaded.value.count, 1)
    XCTAssertEqual(downloaded.value.first?.videoURL, "https://sns-v14.rednotecdn.com/stream/1080p.mp4?sign=c&t=6a68c2f0")
    XCTAssertEqual(downloaded.value.first?.pageURL, url)
    XCTAssertNotEqual(model.captureDownloadStatuses[url], "no_media_found")
  }

  /// 扩展没连上时，失败原因要指名道姓，且不能再让用户手动操作；
  /// 这类失败和链接无关，下次提交仍应允许重试。
  @MainActor
  func testMissingExtensionFailsWithItsOwnReasonNotManualInstructions() async throws {
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFailingFetcher(error: .emptyContent)),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    model.browserRelay = ManualVMFakeRelay(result: .failure(BrowserCaptureRelayFailure.extensionNotConnected))

    _ = try model.enqueueMCPLinks(["https://example.test/slow"], downloadsVideo: false)
    await waitForEmptyQueue(model)

    let pending = try XCTUnwrap(model.pendingCaptures.first)
    XCTAssertEqual(pending.failureCode, "browser_extension_unreachable")
    XCTAssertFalse(pending.needsNewLink, "扩展没连上是环境问题，下次提交仍应重试")
    guard case let .failed(message) = pending.phase else {
      return XCTFail("应停在失败阶段")
    }
    XCTAssertTrue(message.contains("浏览器扩展没有连上"), message)
    XCTAssertFalse(message.contains("请在浏览器里打开"), message)
  }

  /// 链接本身不合法时不该去开浏览器标签：那不是环境问题，多开一个也无济于事。
  @MainActor
  func testErrorsOutsideRelayPolicyKeepTheirOwnFailure() async throws {
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFailingFetcher(error: .unsafeURL)),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    let relay = ManualVMFakeRelay(result: .success(try relayedCapture()))
    model.browserRelay = relay

    _ = try model.enqueueMCPLinks(["https://example.test/slow"], downloadsVideo: false)
    await waitForEmptyQueue(model)

    XCTAssertTrue(relay.requestedURLs.isEmpty, "链接本身不合法时不该再开浏览器标签")
    XCTAssertEqual(model.pendingCaptures.first?.failureCode, "unsafeURL")
  }

  /// 小红书在浏览器里也打不开时，错误码要回到 shareLinkMissingToken，并允许换链接；
  /// 文案说清「换带访问码的链接」，不能再报「扩展没连上」。
  @MainActor
  func testRelayBlockedPageKeepsTheRealCaptureError() async throws {
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFailingFetcher(error: .shareLinkMissingToken)),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    model.browserRelay = ManualVMFakeRelay(
      result: .failure(BrowserCaptureRelayFailure.blocked(.shareLinkMissingToken, landing: "www.xiaohongshu.com/404"))
    )

    _ = try model.enqueueMCPLinks(
      ["https://www.xiaohongshu.com/explore/6af1824c000000003402b751"], downloadsVideo: false
    )
    await waitForEmptyQueue(model)

    let pending = try XCTUnwrap(model.pendingCaptures.first)
    XCTAssertEqual(pending.failureCode, "shareLinkMissingToken")
    XCTAssertTrue(pending.needsNewLink)
    guard case let .failed(message) = pending.phase else { return XCTFail("应停在失败阶段") }
    XCTAssertTrue(message.contains("访问码"), message)
    XCTAssertFalse(message.contains("扩展没有连上"), message)
  }

  /// 调试开关：pinned 的 host 跳过直读，直接走代抓。
  @MainActor
  func testDebugSwitchForcesRelayForPinnedHosts() async throws {
    let suiteName = "relay-debug-switch-\(UUID().uuidString)"
    let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { suite.removePersistentDomain(forName: suiteName) }
    suite.set(["example.test"], forKey: BrowserCaptureDebugSwitch.defaultsKey)

    let fetcher = ManualVMTrackingFetcher()
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: fetcher),
      clipboard: ManualVMClipboard(nil),
      userDefaults: suite
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )
    let relay = ManualVMFakeRelay(result: .success(try relayedCapture()))
    model.browserRelay = relay

    _ = try model.enqueueMCPLinks(["https://example.test/forced"], downloadsVideo: false)
    await waitForEmptyQueue(model)

    XCTAssertTrue(fetcher.fetchedURLs.isEmpty, "命中调试开关时不应再走 App 直读")
    XCTAssertEqual(relay.requestedURLs, ["https://example.test/forced"])
  }

  /// 开关默认空：没写这个键时行为与以前一致（直读优先）。
  @MainActor
  func testDebugSwitchDefaultsToOff() async throws {
    let suiteName = "relay-debug-default-\(UUID().uuidString)"
    let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { suite.removePersistentDomain(forName: suiteName) }

    XCTAssertFalse(BrowserCaptureDebugSwitch(defaults: suite).forcesRelay("https://example.test/x"))
    let switchOn = BrowserCaptureDebugSwitch(defaults: suite)
    suite.set(["example.test"], forKey: BrowserCaptureDebugSwitch.defaultsKey)
    XCTAssertTrue(switchOn.forcesRelay("https://sub.example.test/x"), "应包含子域")
    XCTAssertFalse(switchOn.forcesRelay("https://notexample.test/x"))
  }

  private func relayedCapture() throws -> RelayedCapture {
    let envelope = try CaptureEnvelopeV1(
      version: 1,
      requestId: "relay-capture",
      createdAt: "2026-11-19T00:00:00Z",
      source: .init(kind: "browser_capture", url: "https://example.test/relayed", title: "浏览器代抓", platform: "generic"),
      capture: .init(method: "rendered_dom", text: "浏览器里抓回来的正文", characterCount: 10, completeness: "full_article", capturedAt: "2026-11-19T00:00:00Z"),
      evidence: .init(sourceLabel: "test", usedCookie: false)
    )
    return RelayedCapture(document: CapturedDocument(wire: envelope), envelope: .v1(envelope))
  }

  @MainActor
  private func waitForEmptyQueue(_ model: ManualLinkViewModel) async {
    for _ in 0..<300 where !model.pendingCaptures.isEmpty {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

}

/// 每次抓取都超时失败；计数用来确认「重新排队」真的又跑了一次。
private final class ManualVMCountingTimeoutFetcher: WebPageFetcher, @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  func fetch(url _: URL) async throws -> WebPageFetchResult {
    lock.withLock { value += 1 }
    throw ManualLinkError.timedOut
  }

  var fetches: Int { lock.withLock { value } }
}

/// 记录抓取队列开始/结束过几次活动声明。
@MainActor
private final class ManualVMQueueActivitySpy {
  private(set) var begins = 0
  private(set) var ends = 0

  var activity: CaptureQueueActivity {
    CaptureQueueActivity(
      begin: { [weak self] in
        self?.begins += 1
        return NSObject()
      },
      end: { [weak self] _ in self?.ends += 1 }
    )
  }
}

/// 从中文正文里复制链接时，末尾常带一个「。」或「，」。
///
/// `URL(string:)` 会把它百分号编码后照单全收——`…/claude-code。` 变成
/// `…/claude-code%E3%80%82`，scheme 和 host 都合法，于是「直接命中」这条路径
/// 把它当成有效链接放过去，抓取时才报「网页暂时无法打开」，而错在多了一个字符。
/// 工作台新建创作时,建的必须是稿件而不是笔记。
///
/// 这条接线只有一行调用,但它决定了三模块的边界成不成立——建成笔记的话,
/// 半成品会立刻混进「我的笔记」,而那正是这次重构要解决的问题。
final class WorkbenchDraftCreationTests: XCTestCase {
  @MainActor
  func testWorkbenchCreatesADraftNotANote() async {
    let repository = ManualVMRepository()
    let model = ManualLinkViewModel(
      captureService: .init(fetcher: ManualVMFetcher()),
      clipboard: ManualVMClipboard(nil)
    )
    model.configure(
      history: HistoryApplicationService(repository: repository),
      storageWriteGate: StorageWriteGate(initialAvailability: .writable),
      nowMilliseconds: { 1 },
      captureSink: { _ in }
    )

    let created = expectation(description: "draft created")
    var taskID: TaskID?
    model.createPieceDraft(title: "某个灵感") { id in
      taskID = id
      created.fulfill()
    } onFailure: { message in
      XCTFail("建稿件失败: \(message)")
      created.fulfill()
    }
    await fulfillment(of: [created], timeout: 5)

    XCTAssertNotNil(taskID)
    // 这个替身只记录收到的文档(不实现 detail),而「收到了什么」正是
    // 这条接线要验证的东西:工作台交给落库通道的必须是一份稿件。
    guard let document = repository.acceptedDocuments.last else {
      return XCTFail("落库通道没有收到任何文档")
    }
    XCTAssertEqual(document.origin, .pieceDraft, "工作台建的必须是稿件,不能是笔记")
    XCTAssertTrue(
      (try? CanonicalURL(document.url))?.isDraft == true,
      "地址必须用稿件的 scheme"
    )
    XCTAssertEqual(document.title, "某个灵感", "标题应带上灵感原句")
  }
}

final class ExplicitWebLinkTrailingPunctuationTests: XCTestCase {
  private func url(_ raw: String) -> String? {
    ExplicitWebLinkInput.singleURL(from: raw)?.absoluteString
  }

  func testStripsTrailingCJKSentencePunctuation() {
    XCTAssertEqual(
      url("https://github.com/anthropics/claude-code。"),
      "https://github.com/anthropics/claude-code"
    )
    XCTAssertEqual(
      url("https://github.com/anthropics/claude-code，"),
      "https://github.com/anthropics/claude-code"
    )
    XCTAssertEqual(url("https://example.com/a？"), "https://example.com/a")
    // 连着几个标点也要剥干净。
    XCTAssertEqual(url("https://example.com/a。。"), "https://example.com/a")
  }

  /// 百分号编码的句号绝不该出现在结果里——那正是这个缺陷的指纹。
  func testResultNeverCarriesEncodedPunctuation() {
    let result = url("https://github.com/anthropics/claude-code。") ?? ""
    XCTAssertFalse(result.contains("%E3%80%82"))
    XCTAssertFalse(result.contains("%EF%BC%8C"))
  }

  /// 干净的链接不能被动到。
  func testCleanURLsAreUnchanged() {
    XCTAssertEqual(
      url("https://github.com/anthropics/claude-code"),
      "https://github.com/anthropics/claude-code"
    )
    // 路径里合法的点号与斜杠不算句尾标点。
    XCTAssertEqual(url("https://example.com/a.b/c/"), "https://example.com/a.b/c/")
  }

  /// 右括号不剥：Wikipedia 这类地址里它是路径的一部分。
  func testDoesNotStripClosingBracketsThatBelongToThePath() {
    XCTAssertEqual(
      url("https://zh.wikipedia.org/wiki/Swift_(编程语言)"),
      "https://zh.wikipedia.org/wiki/Swift_(%E7%BC%96%E7%A8%8B%E8%AF%AD%E8%A8%80)"
    )
  }

  /// 整句话里夹一个链接时仍走 detector，行为不变。
  func testSentenceContainingOneLinkStillResolves() {
    XCTAssertEqual(
      url("看这个 https://example.com/a 很好用"),
      "https://example.com/a"
    )
  }
}

/// 中文紧跟在链接后面且中间没有空格时，NSDataDetector 会把正文一起吃进链接。
///
/// 实测三种粘贴形式只有这一种坏：换行分隔 ✓、空格分隔 ✓、紧贴 ✗。
/// 坏掉时 scheme 与 host 仍然合法，一路放行到抓取才报「网页暂时无法打开」。
final class ExplicitWebLinkCJKAdjacencyTests: XCTestCase {
  private func url(_ raw: String) -> String? {
    ExplicitWebLinkInput.singleURL(from: raw)?.absoluteString
  }

  /// 用户实际粘贴的那段文本。
  func testChineseImmediatelyAfterURLIsNotSwallowed() {
    XCTAssertEqual(
      url("https://github.com/oil-oil/vibe-hub-skill帮我安装这个仓库里的 skills/vibehub Skill。"),
      "https://github.com/oil-oil/vibe-hub-skill"
    )
  }

  /// 有分隔时本来就是对的，不能因为这次改动反而变坏。
  func testSeparatedFormsKeepWorking() {
    let expected = "https://github.com/oil-oil/vibe-hub-skill"
    XCTAssertEqual(url("https://github.com/oil-oil/vibe-hub-skill\n帮我安装这个仓库"), expected)
    XCTAssertEqual(url("https://github.com/oil-oil/vibe-hub-skill 帮我安装这个仓库"), expected)
    XCTAssertEqual(url("看这个 https://github.com/oil-oil/vibe-hub-skill 很好用"), expected)
  }

  /// 百分号编码的中文是地址的一部分，必须原样保留——从浏览器复制中文维基就是这种形式。
  func testPercentEncodedCJKPathIsPreserved() {
    let encoded = "https://zh.wikipedia.org/wiki/%E7%BC%96%E7%A8%8B%E8%AF%AD%E8%A8%80"
    XCTAssertEqual(url(encoded), encoded)
  }

  /// 结果里不该再出现被吞掉的正文。
  func testResultNeverContainsEncodedProse() {
    let result = url("https://github.com/a/b帮我安装这个 仓库") ?? ""
    XCTAssertFalse(result.contains("%E5%B8%AE"), "「帮」被编码进了链接")
    XCTAssertEqual(result, "https://github.com/a/b")
  }

  /// 日文与全角字符走同一条规则。
  func testJapaneseAndFullwidthAlsoTerminateTheURL() {
    XCTAssertEqual(url("https://example.com/aこれはテスト です"), "https://example.com/a")
    XCTAssertEqual(url("https://example.com/a（说明） 见此"), "https://example.com/a")
  }
}

private struct ManualVMFailingFetcher: WebPageFetcher {
  let error: ManualLinkError
  func fetch(url _: URL) async throws -> WebPageFetchResult { throw error }
}

private final class ManualVMFakeRelay: BrowserCaptureRelaying {
  let result: Result<RelayedCapture, Error>
  private(set) var requestedURLs: [String] = []

  init(result: Result<RelayedCapture, Error>) { self.result = result }

  func capture(urlString: String, pendingID _: UUID) async throws -> RelayedCapture {
    requestedURLs.append(urlString)
    return try result.get()
  }
}
