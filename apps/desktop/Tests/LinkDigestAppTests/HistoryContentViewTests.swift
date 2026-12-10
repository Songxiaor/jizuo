import AppKit
import Foundation
import SwiftUI
import XCTest
import LinkDigestCore
@testable import LinkDigestApp

final class HistoryContentViewTests: XCTestCase {
  /// 阅读区外面要有尺寸隔离，并且拦住对齐参考线：否则窗口每帧算最小尺寸时，会把整页正文
  /// 用接近 0 的宽度重排一遍（2026-10-06 实测，带脑图的页面滑动掉帧过半）。
  func testReadingAreaIsIsolatedFromWindowSizing() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(source.contains("ReadingSizeIsolation { scrollBody }"))
    let isolation = try XCTUnwrap(source.range(of: "struct ReadingSizeIsolation: Layout"))
    let body = source[isolation.lowerBound...].prefix(2_500)
    XCTAssertEqual(body.components(separatedBy: "-> CGFloat? { nil }").count - 1, 2, "横竖两种对齐参考线都要拦住")
  }

  /// 转写稿三种视图都不用懒加载列表：阅读区先量整份高度，懒加载的估算高度一直变，
  /// 4 小时分说话人稿点「展开全文」会把主线程卡死（2026-10-06 实测，只能强杀）。
  func testTranscriptViewsDoNotUseLazyStacks() throws {
    let sources = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/LinkDigestApp")
    for file in ["TranscriptTimelineView.swift", "TranscriptManuscriptView.swift"] {
      let source = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
      XCTAssertFalse(source.contains("LazyVStack("), "\(file) 又用回了 LazyVStack")
    }
  }

  /// 菜单「生成总结 / 翻译」和 ⇧⌘S / ⇧⌘E 要作用在眼前这条上：key 不同的动作不能算相等，
  /// 否则 SwiftUI 一直留着第一次注册的闭包（2026-10-06 实测 ⇧⌘E 对着启动时那条中文内容静默退出）。
  func testRunCurrentActionChangesWhenTheDetailChanges() throws {
    XCTAssertEqual(RunCurrentAction(key: "a") {}, RunCurrentAction(key: "a") {})
    XCTAssertNotEqual(RunCurrentAction(key: "a") {}, RunCurrentAction(key: "b") {})
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(source.contains("RunCurrentAction(key: runActionKey) { startRun(.summarize) }"))
    XCTAssertTrue(source.contains("RunCurrentAction(key: runActionKey) { startRun(.translate, ignoreLanguageMatch: true) }"))
  }

  func testFirstCaptureOnboardingKeepsBrowserSupportOptional() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    let completion = section(
      in: source,
      from: "private var firstCaptureIsComplete: Bool",
      to: "private var hasInstalledBrowserSupport: Bool"
    )
    XCTAssertFalse(completion.contains("hasInstalledBrowserSupport"))
    XCTAssertTrue(completion.contains("FirstCaptureGuide.shouldDismiss"))
    XCTAssertTrue(source.contains("title: \"添加第一条链接\""))
    XCTAssertTrue(source.contains("浏览器扩展可稍后安装"))
    XCTAssertFalse(source.contains("actionTitle: \"打开浏览器扩展\""))
  }

  /// 总结落库只刷新打开的详情，列表行的 hasSummary 还是 false。引导要看眼前这条。
  func testFirstCaptureGuideDismissesWhenTheOpenDetailHasASummary() {
    XCTAssertFalse(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: true, listHasSummary: false, openDetailRuns: []
    ))
    XCTAssertFalse(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: true,
      listHasSummary: false,
      openDetailRuns: [(.translate, .completed, hasArtifact: true)]
    ), "只有翻译不算生成过总结")
    XCTAssertFalse(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: true,
      listHasSummary: false,
      openDetailRuns: [(.summarize, .completed, hasArtifact: false)]
    ), "跑完但没落下产物不算")
    XCTAssertFalse(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: false,
      listHasSummary: false,
      openDetailRuns: [(.summarize, .completed, hasArtifact: true)]
    ), "还没配置模型时引导不能消失")
    XCTAssertTrue(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: true,
      listHasSummary: false,
      openDetailRuns: [(.summarize, .completed, hasArtifact: true)]
    ))
    XCTAssertTrue(FirstCaptureGuide.shouldDismiss(
      hasConfiguredAPIKey: true, listHasSummary: true, openDetailRuns: []
    ))
  }

  /// 推文标题就是正文时，译完也不画大标题；普通文章仍画译文标题。
  func testTranslationKeepsTheOriginalHeadingDecision() {
    let tweet = "the bird is freed"
    let tweetName = CapturedContentNaming.name(
      title: tweet,
      body: tweet,
      host: "x.com",
      author: nil,
      published: nil
    )
    XCTAssertEqual(tweetName.origin, .caption)
    XCTAssertEqual(tweetName.text, tweet)
    let translatedTweet = HistoryReadingTitle.detailTitles(
      captured: tweetName.text,
      product: HistoryReadingTitle.productTitle(
        summaryBody: nil,
        translationBody: "# 鸟儿自由了\n\n鸟已经自由了。"
      ),
      sourceBody: tweet
    )
    XCTAssertEqual(translatedTweet.primary, "鸟儿自由了")
    XCTAssertNil(translatedTweet.original)
    for pane in [CaptureHeadingVisibility.Pane.source, .translation] {
      XCTAssertTrue(
        CaptureHeadingVisibility.hidesRepeatedHeading(
          sourceWouldHide: tweetName.origin == .caption,
          hasOriginalSubtitle: translatedTweet.original != nil,
          pane: pane,
          sourceLayerIsCaption: true
        ),
        "\(pane) 不应画出大标题"
      )
    }
    XCTAssertFalse(
      CaptureHeadingVisibility.hidesRepeatedHeading(
        sourceWouldHide: true,
        hasOriginalSubtitle: false,
        pane: .summary,
        sourceLayerIsCaption: true
      ),
      "总结页仍要有标题，否则看不出是哪一条"
    )

    let articleTitle = "How to learn faster"
    let articleBody = "Most people read too much and practice too little."
    let articleName = CapturedContentNaming.name(
      title: articleTitle,
      body: articleBody,
      host: "example.com",
      author: nil,
      published: nil
    )
    XCTAssertEqual(articleName.origin, .sourceTitle)
    let translatedArticle = HistoryReadingTitle.detailTitles(
      captured: articleName.text,
      product: HistoryReadingTitle.productTitle(
        summaryBody: nil,
        translationBody: "# 如何更快学习\n\n多数人读得太多，练得太少。"
      ),
      sourceBody: articleBody
    )
    XCTAssertEqual(translatedArticle.primary, "如何更快学习")
    XCTAssertEqual(translatedArticle.original, articleTitle)
    for pane in [CaptureHeadingVisibility.Pane.source, .translation] {
      XCTAssertFalse(
        CaptureHeadingVisibility.hidesRepeatedHeading(
          sourceWouldHide: false,
          hasOriginalSubtitle: translatedArticle.original != nil,
          pane: pane,
          sourceLayerIsCaption: true
        ),
        "\(pane) 仍应显示译文标题"
      )
    }

    let decision = section(
      in: historyContentViewSource(),
      from: "private var sourceWouldHideRepeatedHeading",
      to: "private var showsCaptionTitleAbove"
    )
    XCTAssertFalse(decision.contains("readingPrimaryTitle"), "藏不藏大标题不能再看译文标题")
    XCTAssertTrue(decision.contains("CaptureHeadingVisibility.hidesRepeatedHeading"))
    XCTAssertTrue(decision.contains("case .translation: pane = .translation"))
  }

  /// 重新翻译开始时正文仍是旧译文；第一次翻译从原文开始，不出现空页。
  func testRetranslationKeepsThePreviousBodyUntilNewTextArrives() {
    let previous = "Swift 是一门高性能的系统编程语言。"
    let source = "Swift is a high-performance system programming language."
    XCTAssertEqual(
      LiveReadingPlaceholder.translation(
        saved: previous,
        source: source,
        incomingArrived: false,
        runIsActive: true,
        runIsCompleted: false
      ),
      .saved(previous)
    )
    XCTAssertFalse(previous.isEmpty)
    XCTAssertEqual(
      LiveReadingPlaceholder.translation(
        saved: "   ",
        source: source,
        incomingArrived: false,
        runIsActive: true,
        runIsCompleted: false
      ),
      .source(source),
      "没有旧译文时先显示原文"
    )
    XCTAssertEqual(
      LiveReadingPlaceholder.translation(
        saved: previous,
        source: source,
        incomingArrived: true,
        runIsActive: true,
        runIsCompleted: false
      ),
      .incoming
    )
    XCTAssertEqual(
      LiveReadingPlaceholder.translation(
        saved: previous,
        source: source,
        incomingArrived: true,
        runIsActive: false,
        runIsCompleted: false
      ),
      .saved(previous),
      "失败或停止后回到旧译文"
    )
    XCTAssertEqual(
      LiveReadingPlaceholder.summary(
        saved: "旧总结",
        incomingArrived: false,
        runIsActive: true,
        runIsCompleted: false
      ),
      .saved("旧总结"),
      "重新总结开始时也不清空旧总结"
    )
    XCTAssertEqual(
      LiveReadingPlaceholder.summary(
        saved: nil,
        incomingArrived: false,
        runIsActive: true,
        runIsCompleted: false
      ),
      .status
    )
  }

  /// 打开一条带转写的记录时，分段和排版记录跟详情一起在后台读，不在主线程上再扫一遍。
  func testOpeningDetailDoesNotLoadTranscriptParagraphsOnTheMainThread() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/LinkDigestApp")
    let model = try String(contentsOf: root.appendingPathComponent("HistoryViewModel.swift"), encoding: .utf8)
    let sideload = section(in: model, from: "struct DetailSideload", to: "nonisolated static func batchSummaryState")
    XCTAssertTrue(sideload.contains("loadTranscriptParagraphs("))
    XCTAssertTrue(sideload.contains("loadReformat(taskID: taskID)"))
    XCTAssertTrue(sideload.contains("transcriptSnapshot(in: VideoTranscriptScope(value))"))
    let receive = section(in: model, from: "private func receiveDetail(", to: "private func backfillRemoteImagesIfNeeded(")
    let detailAssign = try XCTUnwrap(receive.range(of: "detail = value"))
    let preload = try XCTUnwrap(receive.range(of: "preloadedTranscriptParagraphs = sideload.transcriptParagraphs"))
    XCTAssertLessThan(preload.lowerBound, detailAssign.lowerBound, "分段要在换上详情之前就位，界面一来取就不能再读库")
    let view = historyContentViewSource()
    let loader = section(in: view, from: "private func loadTranscriptParagraphs()", to: "private func saveTranscriptionDraft(")
    XCTAssertTrue(loader.contains("transcriptParagraphsForOpenedDetail(snapshotID:"))
    XCTAssertFalse(loader.contains("model.transcriptParagraphs(snapshotID:"))
  }

  /// 重新转写：旧稿留到新稿写出第一段；写完、新稿还没换上库里那份之前不闪回旧稿。
  func testRetranscriptionKeepsTheSavedTranscriptUntilNewTextArrives() {
    let saved = "snapshot-old"
    XCTAssertFalse(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: saved,
        snapshotIDWhenRunBegan: saved,
        liveText: "",
        stateIsActive: true
      ),
      "重新转写刚开始、还没有新字时继续显示旧稿"
    )
    XCTAssertFalse(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: saved,
        snapshotIDWhenRunBegan: saved,
        liveText: "   \n",
        stateIsActive: true
      )
    )
    XCTAssertTrue(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: saved,
        snapshotIDWhenRunBegan: saved,
        liveText: "第一段已经听出来了。",
        stateIsActive: true
      ),
      "新稿写出第一段后才换成实时正文"
    )
    XCTAssertTrue(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: saved,
        snapshotIDWhenRunBegan: saved,
        liveText: "第一段已经听出来了。",
        stateIsActive: false
      ),
      "写完但库里还是开跑前那一份时，不要先闪回旧稿"
    )
    XCTAssertFalse(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: "snapshot-new",
        snapshotIDWhenRunBegan: saved,
        liveText: "第一段已经听出来了。",
        stateIsActive: false
      ),
      "新稿落库后改看库里的稿"
    )
    XCTAssertTrue(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: nil,
        snapshotIDWhenRunBegan: nil,
        liveText: "",
        stateIsActive: true
      ),
      "第一次转写没有旧稿，仍显示实时区"
    )
    XCTAssertTrue(
      LiveTranscriptHold.showsLiveBody(
        savedSnapshotID: nil,
        snapshotIDWhenRunBegan: nil,
        liveText: "听出来了。",
        stateIsActive: false
      ),
      "第一次转写写完、稿还没落库时继续看实时正文"
    )
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let kept = section(in: detail, from: "private var singlePaneTranscriptSnapshot", to: "private var manuscriptSwitchSnapshot")
    XCTAssertTrue(detail.contains("if showsReplacingLiveTranscript {"))
    XCTAssertTrue(kept.contains("!showsReplacingLiveTranscript"))
    XCTAssertFalse(kept.contains("hasLiveTranscription"), "旧稿还在时，页签不能因为转写刚开跑就消失")
  }

  /// 停止后半截新译文不能盖住上一份完成的译文。上一轮只测了「saved 仍是旧译文」，
  /// 没测停止把半截写成最新产物之后读哪一份。
  func testStoppedRetranslationKeepsThePreviousCompleteTranslation() {
    let previous = TranslationReadback.Attempt(
      token: 0,
      body: "欢迎了解 Swift\n\n后面还有好几段。",
      status: .completed,
      completeness: .complete
    )
    let partial = TranslationReadback.Attempt(
      token: 1,
      body: "Swift 编程语言\n\n欢迎了解",
      status: .stopped,
      completeness: .partial
    )
    let stopped = TranslationReadback.choose(newestFirst: [partial, previous])
    XCTAssertEqual(stopped?.body, previous.body)
    XCTAssertEqual(stopped?.token, previous.token)
    XCTAssertEqual(stopped?.notice, "已停止，保留上一次译文")
    XCTAssertEqual(
      TranslationReadback.replacementBase(newestFirst: [partial, previous]),
      previous.body
    )

    let failed = TranslationReadback.Attempt(
      token: 1, body: partial.body, status: .failed, completeness: .partial
    )
    XCTAssertEqual(
      TranslationReadback.choose(newestFirst: [failed, previous])?.notice,
      "这次没有译完，保留上一次译文"
    )

    let firstStop = TranslationReadback.choose(newestFirst: [partial])
    XCTAssertEqual(firstStop?.body, partial.body)
    XCTAssertNil(firstStop?.notice, "没有旧译文时仍显示这次停下的半截")
  }

  /// 展开或收起侧栏分组不安排滚动恢复。点「视图」时整表重建再滚两次，侧栏会来回跳。
  func testSectionToggleDoesNotRestoreSidebarScroll() {
    XCTAssertFalse(SidebarScrollRestore.shouldRestore(.sectionToggle))
    XCTAssertTrue(SidebarScrollRestore.shouldRestore(.sidebarReplacement))
    let source = historyContentViewSource()
    let header = section(
      in: source,
      from: "private func navigationSectionHeader(",
      to: "private var navigationFooter"
    )
    XCTAssertTrue(header.contains("sidebarScrollMemory.holdVisibleOffset()"))
    XCTAssertFalse(header.contains("remember(expanding:"))
    XCTAssertFalse(
      source.contains(".id(navigationSectionsLayoutKey)"),
      "展开分组不能再换掉整张侧栏，否则滚动会被拉回顶部再还原"
    )
  }

  /// 整窗只有一个分栏容器（2026-10-13 侧栏漂移）：卡片墙、博主页只换中间和右边，
  /// 侧栏所在的 NavigationSplitView 不换。以前这两类页面换成 HSplitView，进出一次侧栏拆掉重建，
  /// 两个容器顶部留白不同，整列侧栏上下跳、点按落到相邻一行。
  func testSidebarLivesInOneContainerForEveryPage() {
    let source = historyContentViewSource()
    let creators = appSource("CreatorDirectoryViews.swift")
    XCTAssertFalse(creators.contains("HistoryGallerySplitView"), "第二个分栏容器已删除，不要加回来")
    XCTAssertFalse(source.contains("HistoryGallerySplitView"))
    XCTAssertFalse(source.contains("history-gallery-navigation"), "不能再用 .id 强制重建侧栏")
    let body = section(in: source, from: "private var themedBody: some View {", to: "WindowColumnDividerInstaller(")
    XCTAssertEqual(
      body.components(separatedBy: "NavigationSplitView(columnVisibility:").count - 1, 1,
      "themedBody 里只能有一个 NavigationSplitView；专注阅读（detailOnly）是唯一不带侧栏的分支"
    )
    XCTAssertEqual(body.components(separatedBy: "navigationRail").count - 1, 1, "侧栏只在容器里出现一次")
    XCTAssertTrue(body.contains("usesFullWidthSurface ? 0 : DesignTokens.Layout.listMin"),
                  "卡片墙、博主页时中间列折成 0 宽，而不是换容器")
  }

  /// 同一个 NavigationSplitView 里只换中间和右边：侧栏的 NSView 是同一个对象、位置不变，
  /// 窗口不被压窄。夹具和 themedBody 同一结构（侧栏 | 可折成 0 宽的中间列 | 右边）。
  @MainActor
  func testSidebarViewSurvivesSwitchingBetweenListAndFullWidthSurface() async throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1245, height: 700),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let state = SidebarContainerFixtureState()
    let host = NSHostingView(rootView: SidebarContainerFixture(state: state))
    window.contentView = host
    window.setContentSize(NSSize(width: 1245, height: 700))
    try await Task.sleep(for: .milliseconds(200))
    host.layoutSubtreeIfNeeded()
    let marker = try XCTUnwrap(Self.findMarker(in: host))
    let before = marker.convert(marker.bounds, to: host)
    XCTAssertGreaterThan(before.width, 0)

    for fullWidth in [true, false, true, false] {
      state.fullWidth = fullWidth
      try await Task.sleep(for: .milliseconds(200))
      host.layoutSubtreeIfNeeded()
      let now = try XCTUnwrap(Self.findMarker(in: host))
      XCTAssertTrue(now === marker, "切页面不能换掉侧栏的视图（fullWidth=\(fullWidth)）")
      let frame = now.convert(now.bounds, to: host)
      XCTAssertEqual(frame.minX, before.minX, accuracy: 0.5, "侧栏左缘（fullWidth=\(fullWidth)）")
      XCTAssertEqual(frame.minY, before.minY, accuracy: 0.5, "侧栏顶缘（fullWidth=\(fullWidth)）")
      XCTAssertEqual(frame.width, before.width, accuracy: 0.5, "侧栏宽度（fullWidth=\(fullWidth)）")
      XCTAssertEqual(window.contentView?.bounds.width ?? 0, 1245, accuracy: 0.5, "窗口宽度不被压窄（fullWidth=\(fullWidth)）")
    }
  }

  @MainActor
  private static func findMarker(in root: NSView) -> SidebarIdentityMarkerView? {
    if let marker = root as? SidebarIdentityMarkerView { return marker }
    return root.subviews.lazy.compactMap { findMarker(in: $0) }.first
  }

  /// 博主页用的是同一条侧栏。展开必须换掉分组本身：组内 Group 的 id 会被 List 摊平，
  /// 新建出来、当时是空的那一组，后来插入的行画不出来。
  func testCreatorPageSectionIdentityFollowsExpansion() {
    let source = historyContentViewSource()
    let sidebarColumn = section(
      in: source,
      from: "NavigationSplitView(columnVisibility: $columnVisibility) {",
      to: "} content: {"
    )
    XCTAssertTrue(
      sidebarColumn.contains("navigationRail"),
      "全部博主页必须用同一条侧栏"
    )
    // 2026-10-12（Syc 定）：「视图」拆掉，收着的分组换成「实用工具」；顶部一组跟着「自有 / 外部」的展开换 id。
    let utilities = section(
      in: source,
      from: "navigationSectionHeader(\"实用工具\"",
      to: "@ViewBuilder"
    )
    XCTAssertTrue(
      utilities.contains(".id(\"utilities-\\(navigationUtilitiesExpanded)-"),
      "「实用工具」的 id 要挂在分组上，展开时这一组重新生出来，行才能出现"
    )
    XCTAssertTrue(
      source.contains(".id(\"sources-\\(navigationOwnExpanded)-\\(navigationExternalExpanded)\")"),
      "「自有 / 外部」展开收起时，顶部这一组跟着换 id"
    )
    XCTAssertFalse(source.contains("navigationSectionHeader(\"视图\""))
    XCTAssertFalse(source.contains(".id(navigationSectionsLayoutKey)"))
    XCTAssertFalse(SidebarScrollRestore.shouldRestore(.sectionToggle))
    // 滚离顶部 369pt（最近 7 天 411→42）。来源约 10 行、每行约 32pt，收起只少约 320pt，
    // 下面还有博主和标签。内容仍高于窗口时必须留在 369，不能回到 0。
    // 只有整列已经短于窗口（最大偏移 0）才停在顶部。
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 369, documentHeight: 1_200, viewportHeight: 740),
      369
    )
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 369, documentHeight: 700, viewportHeight: 740),
      0
    )
  }

  /// 工序失败的副标题带原因，悬停用完整说明。转写、校对、脑图同一句式。一行放不下从末尾截。
  func testProcessRowFailureSubtitleCarriesTheReason() {
    let source = historyContentViewSource()
    let panel = section(in: source, from: "private var processStepRows", to: "private var processPanelExtras")
    XCTAssertEqual(panel.components(separatedBy: "ProcessFailureCopy.subtitle").count - 1, 3)
    XCTAssertTrue(panel.contains("unfinished?.detail"), "总结和翻译的悬停要用完整失败说明")
    let row = appSource("ProcessSteps.swift")
    XCTAssertTrue(row.contains(".lineLimit(1)"))
    XCTAssertTrue(row.contains(".truncationMode(.tail)"))
    XCTAssertFalse(row.contains(".truncationMode(.middle)"))
  }

  /// 展开 / 收起侧栏里的分组，程序不替用户滚（2026-10-13 Syc：点「外部」的展开箭头，
  /// 顶上的「汲作」标志立刻被顶出屏幕）。不按锚点行补偿滚动，也不整列往下挪。
  /// 2026-11-04：不再由系统的滚动夹取决定停在哪，偏移原样留住，不够的范围用底部留白补。
  func testSectionToggleNeverScrollsTheSidebarToKeepAnAnchorRow() {
    let memory = appSource("SidebarScrollMemory.swift")
    XCTAssertFalse(memory.contains("SidebarRowAnchor"), "不能再按锚点行补偿滚动")
    XCTAssertFalse(memory.contains("holdAnchoredRow"))
    XCTAssertFalse(memory.contains("offsetToHoldRow"))
    XCTAssertFalse(memory.contains("anchoredRow"))
    let hold = section(in: memory, from: "func holdVisibleOffset()", to: "func remember(expanding:")
    XCTAssertTrue(hold.contains("pinHeldOffset"), "只把点击前的偏移留住")
    XCTAssertTrue(hold.contains("lastOffset"), "基准是点击前的滚动偏移")
    XCTAssertFalse(
      appSource("CreatorDirectoryViews.swift").contains("再低大约 26"),
      "不要再靠一个拍脑袋的固定点数对齐"
    )
    // 钉住的偏移不会超过新的滚动范围：没滚过的侧栏偏移是 0，标志不动；收起后变短就夹到最大偏移。
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 0, documentHeight: 1_400, viewportHeight: 740),
      0
    )
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 300, documentHeight: 1_400, viewportHeight: 740),
      300,
      "用户自己滚到的位置，展开后原样留着"
    )
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 300, documentHeight: 700, viewportHeight: 740),
      0,
      "收起后内容比窗口短，只能回到顶"
    )
  }

  /// 收起「来源」时文档变短，旧的滚动偏移会超出新的滚动范围。以前只能让系统夹回去，
  /// 点中的行就往下跳（来源从 314 跳到 497）。现在由 `SidebarScrollMemory` 自己补一截
  /// 底部留白 `sectionSlack`，让偏移原样留住——点中的行屏幕位置不变，留白在用户上滚
  /// 不再需要时自动收回。这里守住「用留白、不靠夹取」这条实现路径。
  func testCollapsingSourcePadsTheScrollRangeInsteadOfLettingItClamp() {
    let memory = appSource("SidebarScrollMemory.swift")
    XCTAssertTrue(memory.contains("sectionSlack"), "收起分组后靠底部留白撑住滚动范围")
    XCTAssertTrue(memory.contains("shrinkSlackIfSafe"), "留白在不需要时收回")
    let hold = section(in: memory, from: "func holdVisibleOffset()", to: "func remember(expanding:")
    XCTAssertTrue(hold.contains("pinHeldOffset"), "多拍重算留白并把偏移留住")
    // 列表底部留白要真的挂到滚动内容上，否则补了也撑不开滚动范围。
    let source = historyContentViewSource()
    XCTAssertTrue(
      source.contains(".contentMargins(.bottom, 20 + sidebarScrollMemory.sectionSlack, for: .scrollContent)"),
      "把 sectionSlack 加进侧栏列表的底部内容留白"
    )
  }

  /// 复测：来源在屏幕 y=314，收起后跳到 497，差 183pt，就是偏移被写成 0。
  /// 列表换 id 时文档高度会先掉到跟可视区一样高，这时不能夹。排完后仍比窗口高，就留在 183。
  func testCollapsingSourceDoesNotCommitTheTopWhileTheListRelayouts() {
    XCTAssertTrue(
      SidebarScrollRestore.shouldWaitForSectionLayout(
        previousOffset: 183,
        documentHeight: 740,
        viewportHeight: 740,
        previousDocumentHeight: 1_400
      )
    )
    XCTAssertFalse(
      SidebarScrollRestore.shouldWaitForSectionLayout(
        previousOffset: 183,
        documentHeight: 1_100,
        viewportHeight: 740,
        previousDocumentHeight: 1_400
      )
    )
    XCTAssertEqual(
      SidebarScrollRestore.offsetAfterSectionToggle(previous: 183, documentHeight: 1_100, viewportHeight: 740),
      183,
      "内容仍比窗口高时，来源不该从 314 掉回 497"
    )
    XCTAssertFalse(
      SidebarScrollRestore.shouldWaitForSectionLayout(
        previousOffset: 0,
        documentHeight: 700,
        viewportHeight: 740,
        previousDocumentHeight: 1_400
      ),
      "本来就在顶部，不用等"
    )
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("history-navigation-section-\\(title)"))
  }

  /// 「停止」只在这一轮翻译还在跑时出现，不看正文长短。短帖两秒就结束，按钮来不及出现。
  func testStopControlIsTiedToAnActiveRunNotToTextLength() {
    let source = historyContentViewSource()
    let gate = section(in: source, from: "private func isRunning", to: "/// 总结 / 翻译按钮")
    XCTAssertTrue(gate.contains("runState.isActive"))
    XCTAssertFalse(gate.contains("count"), "不能因为正文短就把停止藏掉")
    XCTAssertEqual(
      source.components(separatedBy: "frame(height: ReadingHeaderMetrics.verbRow)").count - 1,
      3,
      "总结/翻译进行中、转写进行中两组和整行表头都锁同一高度，静止时不能更矮"
    )
    XCTAssertEqual(ReadingHeaderMetrics.verbRow, 22)
  }

  /// 重新总结的流式中间态不能把正文换成空白。第一段写完之前留旧总结。
  func testResummaryStreamNeverShowsAnEmptyBody() {
    let saved = "旧总结。\n\n第二段还在。"
    let snapshots = [
      "",
      "Swift 是一",
      "Swift 是一门高性能的语言。",
      "Swift 是一门高性能的语言。\n",
      "Swift 是一门高性能的语言。\n它还在写",
      "Swift 是一门高性能的语言。\n它还在写。\nT",
      "Swift 是一门高性能的语言。\n它还在写。\nTAGS: 语言",
    ]
    var adopted = false
    var longestNew = 0
    for snapshot in snapshots {
      let shown = LiveSummaryBody.display(saved: saved, incoming: snapshot)
      XCTAssertFalse(
        shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        "流式中间态把正文清空了：\(snapshot)"
      )
      if LiveSummaryBody.replacesSaved(incoming: snapshot) {
        adopted = true
        XCTAssertFalse(shown.contains("第二段还在"), "写出第一段后不该退回旧总结")
        XCTAssertGreaterThanOrEqual(shown.count, longestNew, "新总结只能变长，不能中途变短")
        longestNew = shown.count
      } else {
        XCTAssertEqual(shown, saved, "第一段还没写完时必须留着旧总结")
      }
    }
    XCTAssertTrue(adopted)
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("gate: pane == .summary ? .summaryParagraph : .completedLine"))
    XCTAssertTrue(source.contains("LiveSummaryBody.replacesSaved"))
    XCTAssertTrue(
      source.contains("readingPane = finished"),
      "总结完成要留在总结页，不能跳到还没刷新的最新产物"
    )
    XCTAssertTrue(source.contains("!isRunning(.translate)"), "新一轮翻译开始后清掉上一次的停止提示")
  }

  /// 没标签和有一行标签必须同高，否则标签落下时表头下移。
  func testClassificationRowReservesSingleLineHeightWithOrWithoutTags() {
    XCTAssertEqual(ClassificationRowMetrics.singleLine, 20)
    let source = historyContentViewSource()
    let editor = section(in: source, from: "private struct HistoryTagEditor: View", to: "private struct HistoryTagChip")
    XCTAssertEqual(
      editor.components(separatedBy: "minHeight: ClassificationRowMetrics.singleLine").count - 1,
      2,
      "空状态和已有标签都要占住同一行高"
    )
    XCTAssertTrue(editor.contains("height: ClassificationRowMetrics.singleLine"))
  }

  func testCurrentCapturePreviewResolvesPlayableDirectAndHLSWithoutDownload() throws {
    let now = Date(timeIntervalSince1970: 1_784_500_000)
    let direct = mediaDescriptor(kind: .directFile, playbackURL: "https://media.example.test/video.mp4")
    let hls = mediaDescriptor(kind: .hls, playbackURL: "https://media.example.test/master.m3u8")

    XCTAssertEqual(
      CurrentCaptureMediaPreview.resolve(direct, now: now),
      .playable(
        url: try XCTUnwrap(URL(string: "https://media.example.test/video.mp4")),
        kind: .directFile,
        companionAudioURL: nil
      )
    )
    XCTAssertEqual(
      CurrentCaptureMediaPreview.resolve(hls, now: now),
      .playable(
        url: try XCTUnwrap(URL(string: "https://media.example.test/master.m3u8")),
        kind: .hls,
        companionAudioURL: nil
      )
    )
    XCTAssertTrue(CurrentCaptureMediaPreview.isFavoriteEligible(direct))
    XCTAssertTrue(CurrentCaptureMediaPreview.isFavoriteEligible(hls))
    XCTAssertEqual(CurrentCaptureMediaPreview.favoriteMedia(hls)?.isHLS, true)
    let sessionOnly = mediaDescriptor(kind: .browserSessionOnly, playbackURL: nil, failureReason: .blobOrMSE)
    XCTAssertFalse(CurrentCaptureMediaPreview.isFavoriteEligible(sessionOnly))
    XCTAssertEqual(
      CurrentCaptureMediaPreview.favoriteUnavailableMessage(sessionOnly),
      "这个视频只能在原网页里看，不能存到本机。"
    )
  }

  func testCurrentCapturePreviewRejectsExpiredPlaybackURL() {
    let descriptor = mediaDescriptor(
      kind: .directFile,
      playbackURL: "https://media.example.test/expired.mp4",
      expiresAt: "2026-07-20T00:00:00Z"
    )

    XCTAssertEqual(
      CurrentCaptureMediaPreview.resolve(
        descriptor,
        now: Date(timeIntervalSince1970: 1_784_524_801)
      ),
      .expired
    )
  }

  func testCurrentCapturePreviewMapsBrowserAndUnsupportedFailuresToStableChinese() {
    let cases: [(MediaKind, MediaFailureReason, String)] = [
      (.browserSessionOnly, .blobOrMSE, "只能在原网页里看"),
      (.unsupported, .drmOrEncrypted, "版权保护"),
      (.unsupported, .multipleCandidates, "好几个视频"),
      (.unsupported, .videoNotLoaded, "还没加载出来"),
    ]

    for (kind, reason, expectedText) in cases {
      let descriptor = mediaDescriptor(kind: kind, failureReason: reason)
      guard case let .degraded(presentation) = CurrentCaptureMediaPreview.resolve(descriptor) else {
        return XCTFail("Expected degradation for \(kind)/\(reason)")
      }
      XCTAssertTrue(presentation.message.contains(expectedText), "presentation: \(presentation)")
      XCTAssertFalse(presentation.nextAction.isEmpty)
    }
  }

  @MainActor
  func testRemotePlaybackControllerReleasesPlayerOnCaptureSwitch() {
    let controller = RemotePreviewPlayerController()
    controller.prepare(url: URL(fileURLWithPath: "/tmp/linkdigest-local-preview.mp4"))
    XCTAssertTrue(controller.hasPlayer)

    controller.release()
    XCTAssertFalse(controller.hasPlayer)
  }

  func testVideoScrollAxisLockKeepsVerticalGestureThroughHorizontalJitterAndMomentum() {
    var lock = VideoScrollGestureAxisLock()

    XCTAssertEqual(lock.route(deltaX: 1, deltaY: -20, phase: .began, momentumPhase: [] )?.axis, .vertical)
    XCTAssertEqual(lock.route(deltaX: 30, deltaY: -1, phase: .changed, momentumPhase: [])?.axis, .vertical)
    XCTAssertEqual(lock.route(deltaX: 35, deltaY: -1, phase: [], momentumPhase: .began)?.axis, .vertical)
    XCTAssertEqual(lock.route(deltaX: 40, deltaY: -1, phase: [], momentumPhase: .changed)?.axis, .vertical)
  }

  func testVideoScrollAxisLockKeepsHorizontalGestureThroughVerticalJitter() {
    var lock = VideoScrollGestureAxisLock()

    XCTAssertEqual(lock.route(deltaX: 20, deltaY: 1, phase: .began, momentumPhase: [])?.axis, .horizontal)
    XCTAssertEqual(lock.route(deltaX: 1, deltaY: 30, phase: .changed, momentumPhase: [])?.axis, .horizontal)
  }

  func testVideoScrollAxisLockResetsForFreshGestureAfterEndAndMomentum() {
    var lock = VideoScrollGestureAxisLock()

    XCTAssertEqual(lock.route(deltaX: 0, deltaY: 20, phase: .began, momentumPhase: [])?.axis, .vertical)
    XCTAssertEqual(lock.route(deltaX: 0, deltaY: 8, phase: .ended, momentumPhase: [])?.axis, .vertical)
    XCTAssertNil(lock.lockedAxis, "ordinary end must release the active lock before a fresh gesture")
    XCTAssertEqual(lock.route(deltaX: 20, deltaY: 0, phase: .began, momentumPhase: [])?.axis, .horizontal)

    XCTAssertEqual(lock.route(deltaX: 20, deltaY: 0, phase: [], momentumPhase: .began)?.axis, .horizontal)
    XCTAssertEqual(lock.route(deltaX: 1, deltaY: 9, phase: [], momentumPhase: .ended)?.axis, .horizontal)
    XCTAssertNil(lock.lockedAxis)
  }

  func testVideoScrollAxisLockFreshBeganResetsStaleHorizontalLockBeforeClassifyingVertical() {
    var lock = VideoScrollGestureAxisLock()

    XCTAssertEqual(lock.route(deltaX: 20, deltaY: 0, phase: .began, momentumPhase: [])?.axis, .horizontal)
    XCTAssertEqual(lock.route(deltaX: 0, deltaY: 20, phase: .began, momentumPhase: [])?.axis, .vertical)
    XCTAssertEqual(lock.lockedAxis, .vertical)
  }

  func testVideoScrollAxisLockClassifiesPhaseLessWheelsIndependently() {
    var lock = VideoScrollGestureAxisLock()

    XCTAssertEqual(lock.route(deltaX: 0, deltaY: 5, phase: [], momentumPhase: [])?.axis, .vertical)
    XCTAssertNil(lock.lockedAxis)
    XCTAssertEqual(lock.route(deltaX: 5, deltaY: 0, phase: [], momentumPhase: [])?.axis, .horizontal)
    XCTAssertNil(lock.lockedAxis)
    XCTAssertNil(lock.route(deltaX: 4, deltaY: 4, phase: [], momentumPhase: []))
  }

  /// The anchor sits partway down a scrolled page, so its own coordinate space
  /// is offset from the window's. Comparing the window-space cursor against
  /// view-space bounds — as the first implementation did — matched only when the
  /// player happened to be at the window origin, so the interception silently
  /// did nothing for any player the user had scrolled to.
  @MainActor
  func testVideoScrollRoutePlannerHitTestsInEachAnchorsOwnCoordinateSpace() {
    let window = testWindow()
    let anchorOrigin = NSPoint(x: 300, y: 420)
    let base = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 200, height: 150))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(base.id)

    // Cursor inside the player: window (360, 470) is local (60, 50).
    let inside = withLocalPoint(base, windowPoint: NSPoint(x: 360, y: 470), anchorOriginInWindow: anchorOrigin)
    XCTAssertEqual(
      planner.route(.init(
        windowID: ObjectIdentifier(window), point: NSPoint(x: 360, y: 470),
        deltaX: 0, deltaY: 14, phase: .began, momentumPhase: [],
        isForwarding: false, candidates: [inside]
      )),
      .forward(base.id)
    )

    planner.resetGesture()

    // Same window point, but the anchor moved: now local (-240, -370), outside.
    let scrolledAway = withLocalPoint(base, windowPoint: NSPoint(x: 360, y: 470), anchorOriginInWindow: NSPoint(x: 600, y: 840))
    XCTAssertEqual(
      planner.route(.init(
        windowID: ObjectIdentifier(window), point: NSPoint(x: 360, y: 470),
        deltaX: 0, deltaY: 14, phase: .began, momentumPhase: [],
        isForwarding: false, candidates: [scrolledAway]
      )),
      .passThrough
    )
  }

  /// A `.began` carrying zero or equal deltas has no determinable axis, so the
  /// axis lock returns nil and its `resetsTarget` flag never reaches the
  /// planner. Without an independent reset the new gesture inherited the
  /// previous one's anchor and scrolled the wrong player.
  @MainActor
  func testVideoScrollRoutePlannerDropsStaleAnchorOnAmbiguousGestureStart() {
    let window = testWindow()
    let first = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(first.id)

    XCTAssertEqual(
      planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 14, phase: .began, candidates: [first])),
      .forward(first.id)
    )
    XCTAssertEqual(planner.lockedAnchorID, first.id)

    // Ambiguous start: no axis, but the stale target must still be released.
    _ = planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaX: 0, deltaY: 0, phase: .began, candidates: [first]))
    XCTAssertNil(planner.lockedAnchorID, "A new gesture must not inherit the previous anchor")

    // Equal deltas are likewise undeterminable and must not resurrect it.
    _ = planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaX: 7, deltaY: 7, phase: .began, candidates: [first]))
    XCTAssertNil(planner.lockedAnchorID)
  }

  @MainActor
  func testVideoScrollRoutePlannerRoutesEntryAfterVerticalGestureStartedOutsideAnchor() {
    let window = testWindow()
    let anchor = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(anchor.id)

    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 180, y: 40), deltaY: 12, phase: .began, candidates: [anchor])), .passThrough)
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 12, phase: .changed, candidates: [anchor])), .forward(anchor.id))
  }

  @MainActor
  func testVideoScrollRoutePlannerRejectsOtherWindowRangeHiddenAndMissingScrollView() {
    let window = testWindow()
    let otherWindow = testWindow()
    let valid = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(valid.id)

    let outside = testSample(window: window, point: NSPoint(x: 180, y: 40), deltaY: 12, phase: .began, candidates: [valid])
    XCTAssertEqual(planner.route(outside), .passThrough)

    let other = testCandidate(window: otherWindow, bounds: valid.bounds)
    planner.register(other.id)
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 12, phase: .began, candidates: [other])), .passThrough)

    let hidden = testCandidate(window: window, bounds: valid.bounds, isVisible: false)
    planner.register(hidden.id)
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 12, phase: .began, candidates: [hidden])), .passThrough)

    let invisible = testCandidate(window: window, bounds: valid.bounds, visibleRect: .zero)
    planner.register(invisible.id)
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 12, phase: .began, candidates: [invisible])), .passThrough)

    let noScrollView = testCandidate(window: window, bounds: valid.bounds, hasEnclosingScrollView: false)
    planner.register(noScrollView.id)
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 40, y: 40), deltaY: 12, phase: .began, candidates: [noScrollView])), .passThrough)
  }

  @MainActor
  func testVideoScrollRoutePlannerRegistrationIsIdempotentAndRemovingActiveAnchorClearsLock() {
    let window = testWindow()
    let first = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    let second = testCandidate(window: window, bounds: NSRect(x: 120, y: 0, width: 100, height: 100))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(first.id)
    planner.register(first.id)
    planner.register(second.id)
    XCTAssertEqual(planner.registeredAnchorCount, 2)

    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 20, y: 20), deltaY: 12, phase: .began, candidates: [first, second])), .forward(first.id))
    XCTAssertEqual(planner.lockedAnchorID, first.id)
    planner.unregister(second.id)
    XCTAssertEqual(planner.lockedAnchorID, first.id, "removing another anchor must not disturb the active target")
    planner.unregister(first.id)
    XCTAssertNil(planner.lockedAnchorID)
    XCTAssertEqual(planner.registeredAnchorCount, 0)
  }

  @MainActor
  func testVideoScrollRoutePlannerSelectsOnlyOneAnchorAndBypassesWhileForwarding() {
    let window = testWindow()
    let first = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    let second = testCandidate(window: window, bounds: NSRect(x: 0, y: 0, width: 100, height: 100))
    var planner = VideoScrollWheelRoutePlanner()
    planner.register(first.id)
    planner.register(second.id)

    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 20, y: 20), deltaY: 12, phase: .began, candidates: [first, second])), .forward(first.id))
    XCTAssertEqual(planner.route(testSample(window: window, point: NSPoint(x: 20, y: 20), deltaY: 12, phase: .changed, candidates: [first, second], isForwarding: true)), .passThrough)
  }

  func testVideoScrollBrokerUsesOneNonHitTestingAnchorAndGuardsFailedApproaches() {
    let source = historyContentViewSource()
    let component = section(
      in: source,
      from: "enum VideoScrollGestureAxis: Equatable",
      to: "struct HistoryContentView: View"
    )

    XCTAssertEqual(source.components(separatedBy: "VideoScrollWheelAnchor().allowsHitTesting(false)").count - 1, 3)
    XCTAssertTrue(component.contains("NSEvent.addLocalMonitorForEvents(matching: .scrollWheel)"))
    XCTAssertTrue(component.contains("NSEvent.removeMonitor"))
    XCTAssertTrue(component.contains("override func viewDidMoveToWindow()"))
    XCTAssertTrue(component.contains("static func dismantleNSView"))
    XCTAssertTrue(component.contains("VideoScrollWheelBroker.shared.unregister(nsView)"))
    XCTAssertTrue(component.contains("override func hitTest"))
    XCTAssertTrue(component.contains("isForwarding"))
    XCTAssertTrue(component.contains("scrollView.scrollWheel(with: event)"))
    XCTAssertTrue(component.contains("guard gesture.axis == .vertical else { return .passThrough }"))

    // Regression guards for the nine rejected experiments. Keep this scope to
    // the new component: RemotePreviewPlayerController.release() legitimately
    // owns a different player lifecycle elsewhere in this source file.
    for forbidden in [
      "wantsLayer", "AVPlayerView", "override func scrollWheel", "seek(",
      "focusable", "onKeyPress", "makeFirstResponder", "controlsStyle", "player = nil", "NSApp.sendEvent",
    ] {
      XCTAssertFalse(component.contains(forbidden), "new scroll component must not use \(forbidden)")
    }
  }

  func testRootToolbarOwnsManualLinkMenuAndBindsAvailability() {
    let source = historyContentViewSource()
    let root = section(in: source, from: "struct HistoryContentView: View", to: "struct HistoryWindowToolbarThemeModifier")

    XCTAssertTrue(root.contains(".toolbar {"))
    XCTAssertTrue(root.contains("ToolbarItemGroup(placement: .primaryAction)"))
    XCTAssertTrue(root.contains("Button(action: manualLink.open) { Label(\"添加链接（⌘N）\""))
    XCTAssertTrue(root.contains("Button(action: manualLink.readClipboardAndOpen) { Label(\"粘贴链接"))
    XCTAssertTrue(root.contains(".disabled(!manualLink.canOpen)"))
    XCTAssertTrue(root.contains(".accessibilityIdentifier(\"manual-link-add-toolbar\")"))
  }

  func testClipboardSuggestionBannerUsesHistoryAccessibilityIdentifiers() {
    let source = historyContentViewSource()
    let sidebar = section(in: source, from: "private var sidebar: some View", to: "private var navigationRail: some View")
    XCTAssertTrue(sidebar.contains("ClipboardSuggestionBanner"))
    XCTAssertTrue(source.contains("history-clipboard-suggestion"))
    XCTAssertTrue(source.contains("history-clipboard-capture"))
    XCTAssertTrue(source.contains("history-clipboard-ignore"))
  }

  func testDetailToolbarDoesNotDuplicateManualLinkMenu() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")

    XCTAssertFalse(detail.contains("manualLink"))
    XCTAssertFalse(detail.contains("manual-link-add-toolbar"))
    XCTAssertTrue(detail.contains(".accessibilityIdentifier(\"export-history\")"))
    XCTAssertTrue(detail.contains(".accessibilityIdentifier(\"delete-history\")"))
  }

  func testDetailMoreMenuOffersAccessibleSourceRecaptureThroughExistingFlow() {
    let source = historyContentViewSource()
    let root = section(in: source, from: "struct HistoryContentView: View", to: "struct HistoryWindowToolbarThemeModifier")
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")

    XCTAssertTrue(root.contains("openRecapture: { manualLink.openForRecapture($0) }"))
    XCTAssertTrue(detail.contains("Button { openRecapture(sourceURL) } label: { Label(\"刷新原文…\""))
    XCTAssertTrue(detail.contains(".accessibilityIdentifier(\"history-recapture-source\")"))
    XCTAssertTrue(detail.contains("guard !isOwnWriting"))
  }

  func testRunActionsWaitForStartupPreferencesBeforeGenerating() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    // 禁用与理由必须同源：不能再各写一套 `canStartRun` / `arePreferencesReady`。
    XCTAssertTrue(detail.contains(".disabled(summarizeUnavailableReason != nil)"))
    XCTAssertTrue(detail.contains(".disabled(!translateIsClickable)"))
    XCTAssertTrue(detail.contains(".disabled(mindMapUnavailableReason != nil)"))
    XCTAssertTrue(detail.contains("history-run-blocked-reason"))
    XCTAssertTrue(detail.contains("regenerate-blocked-reason"))
    XCTAssertTrue(detail.contains("preferencesReady: providerSettings.arePreferencesReady"))
    XCTAssertTrue(detail.contains("actionPill"))
    XCTAssertTrue(detail.contains("summarize-history-detail") || detail.contains("summarize-current-capture"))
    XCTAssertFalse(
      detail.contains(".disabled(!canRunHistory || !providerSettings.arePreferencesReady)"),
      "重新生成不能再另写一套门禁，必须复用 summarizeUnavailableReason"
    )
    XCTAssertTrue(detail.contains("已排队，等当前这条做完"))
    XCTAssertTrue(detail.contains("isManualGenerationQueued(taskID: detail.task.id, kind: .summarize)"))
    XCTAssertTrue(detail.contains("canEnqueueManualGeneration(for: detail.task.id)"))
  }

  func testThreeColumnNavigationKeepsSearchInTheContentList() {
    let source = historyContentViewSource()
    let sidebar = section(in: source, from: "private var sidebar: some View", to: "@ViewBuilder private var detail")

    XCTAssertTrue(source.contains("NavigationSplitView(columnVisibility: $columnVisibility)"))
    XCTAssertTrue(source.contains("content: {"))
    // 左栏可拖，两种容器从同一个记下的宽度起步，切换分类不改变左栏宽度。
    XCTAssertTrue(source.contains("min: DesignTokens.Layout.sidebarMin"))
    XCTAssertTrue(source.contains("ideal: threeColumnWidths.sidebar"))
    XCTAssertTrue(source.contains("max: DesignTokens.Layout.sidebarMax"))
    XCTAssertFalse(source.contains("HistoryGallerySplitView"), "卡片墙、博主页不再有自己的分栏容器")
    // 卡片墙、博主页占满右边：中间列折成 0 宽；其余页面照常用记下的列表宽度。
    XCTAssertTrue(source.contains("min: usesFullWidthSurface ? 0 : DesignTokens.Layout.listMin"))
    XCTAssertTrue(source.contains("ideal: usesFullWidthSurface ? 0 : threeColumnWidths.list"))
    XCTAssertTrue(source.contains("max: usesFullWidthSurface ? 0 : DesignTokens.Layout.listMax"))
    XCTAssertTrue(source.contains("互动数据是保存时的数字"))
    XCTAssertTrue(source.contains(".modifier(HistoryWindowToolbarThemeModifier(theme: theme))"))
    // 工具栏背景必须逐列挂载：根部那一份对 macOS 分栏窗口不生效，表现是
    // 详情列滚动时标题从工具栏图标底下原样穿过。详情列用正文色当挡板。
    XCTAssertTrue(source.contains(".toolbarBackground(background ?? theme.canvas, for: .windowToolbar)"))
    XCTAssertTrue(source.contains(".toolbarBackground(.visible, for: .windowToolbar)"))
    XCTAssertTrue(source.contains("HistoryWindowToolbarThemeModifier(theme: theme, background: theme.card)"))
    // Column dividers are drawn by a window-level AppKit overlay so the 1pt
    // line pierces the toolbar and reaches the window top; the in-content
    // SwiftUI hairline approach must not return (it cannot reach the toolbar).
    XCTAssertTrue(source.contains("WindowColumnDividerInstaller("))
    XCTAssertTrue(source.contains("lineColor: (columnVisibility == .detailOnly || theme.isNative || inlineImageLightbox.url != nil || videoCinema.isPresented) ? nil : NSColor(theme.hairline)"))
    XCTAssertFalse(source.contains("themedColumnDivider"))
    XCTAssertTrue(source.contains("private var navigationRail: some View"))
    XCTAssertTrue(source.contains("history-navigation-all"))
    XCTAssertTrue(source.contains("history-navigation-recent"))
    let utilities = appSource("OwnershipSourceNavigation.swift")
    XCTAssertTrue(utilities.contains("history-navigation-unsummarized"))
    XCTAssertTrue(utilities.contains("title: \"未总结\""), "侧栏文案应是未总结")
    // 2026-10-12（Syc 定）：顶部一组 全部 → 最近 7 天 → 收藏 → 自有（来源）→ 外部（来源），
    // 下面 合集 → 标签 → 实用工具。「博主」是顶部组里「外部」下面的一行（2026-10-13 Syc 定），
    // 不再是带标题的分组。「视图」「形式」「来源」三组撤掉。
    let order = [
      "accessibilityIdentifier(\"history-navigation-all\")",
      "accessibilityIdentifier(\"history-navigation-recent\")",
      "accessibilityIdentifier(\"history-navigation-favorite\")",
      "identifier: \"history-navigation-own\"",
      "ownershipSourceRows(.own",
      "identifier: \"history-navigation-external\"",
      "ownershipSourceRows(.external",
      "accessibilityIdentifier(\"history-navigation-creators-all\")",
      "      collectionsNavigationSection",
      "navigationSectionHeader(\"标签\", expanded",
      "      utilitiesNavigationSection",
    ].compactMap { source.range(of: $0)?.lowerBound }
    XCTAssertEqual(order.count, 11)
    XCTAssertEqual(order, order.sorted(), "侧栏顺序应为 全部 → 最近 7 天 → 收藏 → 自有 → 外部 → 博主 → 合集 → 标签 → 实用工具")
    XCTAssertFalse(source.contains("navigationSectionHeader(\"博主\""), "「博主」分组标题和折叠开关已撤掉")
    XCTAssertFalse(source.contains("navigationCreatorsExpanded"), "博主不再有折叠状态")
    XCTAssertFalse(source.contains("creators-expanded"))
    for removed in ["navigationSectionHeader(\"视图\"", "navigationSectionHeader(\"形式\"", "navigationSectionHeader(\"来源\""] {
      XCTAssertFalse(source.contains(removed), "\(removed) 应已撤掉")
    }
    // 「今天」在「添加」菜单里，不在侧栏。
    XCTAssertTrue(source.contains("history-navigation-today-note"))
    XCTAssertTrue(source.contains("history-navigation-creators-all"))
    XCTAssertTrue(source.contains("history-navigation-creator-add"))
    // 第一组不带标题：它是打开 App 的默认落点，下面第一行就是「全部」，
    // 标题不提供任何新信息，反而把「笔记」「来源平台」衬成了非内容。
    XCTAssertFalse(
      source.contains("navigationSectionHeader(\"内容\")"),
      "默认那一组不该再顶一个不表意、也点不动的「内容」标题"
    )
    XCTAssertFalse(source.contains("Label(\"添加博主\", systemImage: \"plus\")"), "加号应在博主标题右侧，不在展开内容里")
    XCTAssertTrue(source.contains("!model.isCreatorDirectoryActive"), "全部博主目录打开时，全部不得同时选中")
    XCTAssertTrue(source.contains("history-creator-select-"))
    XCTAssertTrue(source.contains("focusCreatorInDirectory"))
    XCTAssertTrue(source.contains("history-creator-directory-title"))
    XCTAssertTrue(source.contains("history-creator-directory-works"))
    XCTAssertTrue(source.contains("LazyVGrid("))
    XCTAssertTrue(source.contains("GridItem(.flexible(minimum: 0)"))
    XCTAssertTrue(source.contains("creatorWorksGridColumns(for: creator, availableWidth: geometry.size.width)"))
    XCTAssertTrue(source.contains("CreatorSavedWorkCard("))
    XCTAssertTrue(source.contains(".buttonStyle(.plain)"))
    XCTAssertTrue(source.contains("accessibilityElement(children: .contain)"))
    XCTAssertFalse(source.contains(".onTapGesture { model.selectedTaskID"))
    XCTAssertTrue(source.contains("localCoverURL(for:"))
    XCTAssertFalse(source.contains("firstLocalCoverURL"))
    XCTAssertTrue(source.contains("history-creator-refresh-"))
    XCTAssertTrue(source.contains("directoryDisplayName"))
    XCTAssertTrue(source.contains("person.crop.circle.badge.questionmark"))
    XCTAssertTrue(source.contains("failed = true"))
    XCTAssertTrue(source.contains("history-creator-directory-works-empty"))
    XCTAssertTrue(source.contains("history-creator-directory-back"))
    XCTAssertTrue(source.contains("history-creator-directory-filtered-empty"))
    XCTAssertTrue(source.contains("history-creator-directory-failed"))
    XCTAssertTrue(source.contains("Button(\"挑选作品\")"))
    let creatorDirectory = section(in: source, from: "private var creatorDirectory: some View", to: "private func creatorDirectoryRow")
    XCTAssertTrue(creatorDirectory.contains("LazyVGrid("), "全部博主应先以卡片网格展示")
    XCTAssertTrue(creatorDirectory.contains("GridItem(.adaptive(minimum: CreatorDirectoryChrome.xCardMinimumWidth)"), "博主目录按可用宽度自适应列数，不固定两列")
    XCTAssertTrue(creatorDirectory.contains("CreatorDirectoryPlatformGroup.groups(from: model.creatorDirectoryRows)"))
    XCTAssertTrue(creatorDirectory.contains("CreatorDirectoryPlatformSection("))
    XCTAssertTrue(creatorDirectory.contains("VStack(alignment: .leading, spacing: DesignTokens.Space.xl)"))
    XCTAssertTrue(creatorDirectory.contains("collapsedCreatorPlatforms.removeAll()"), "搜索时展开平台，避免隐藏匹配结果")
    XCTAssertTrue(creatorDirectory.contains(".id(model.creatorDirectoryRows.last?.id)"))
    XCTAssertTrue(creatorDirectory.contains("model.loadNextCreatorPageIfNeeded(after: last)"), "折叠后仍可继续分页")
    XCTAssertTrue(creatorDirectory.contains("ScrollViewReader"))
    XCTAssertTrue(creatorDirectory.contains(".id(creator.id)"))
    XCTAssertFalse(creatorDirectory.contains("List {"), "博主目录不应退回普通列表行")
    XCTAssertTrue(source.contains("CreatorDirectoryCard("))
    XCTAssertTrue(source.contains("creatorDirectorySurface"))
    XCTAssertTrue(source.contains("history-creator-directory-back-to-catalog"))
    XCTAssertTrue(source.contains("creatorWorkScrollTarget"))
    XCTAssertTrue(source.contains(".id(row.taskID)"))
    XCTAssertFalse(source.contains("NavigationSplitView {"), "每个分栏容器都必须绑定共享的可见性状态")
    XCTAssertTrue(source.contains("showsPlatformGallerySurface || model.isCreatorDirectoryActive"))
    XCTAssertFalse(source.contains("history-gallery-navigation"), "不能再用 .id 强制重建侧栏")
    // 专注阅读（整窗只剩详情）时系统自带的侧栏按钮没了，自己补一个回完整三栏的。
    XCTAssertTrue(source.contains("history-sidebar-toggle"))
    // 2026-10-13：系统自带的收起按钮在博主页、卡片墙会从窗口左上掉到侧栏右缘。
    // 原因是窗口工具栏里为这两类页面加的弹性空白，去掉后所有页面同一位置。
    XCTAssertFalse(
      source.contains("if showsPlatformGallerySurface || model.isCreatorDirectoryActive {\n        if #available(macOS 26.0, *) {\n          ToolbarSpacer(.flexible)"),
      "卡片墙、博主页不要再在窗口工具栏加弹性空白：它会把收起侧栏按钮推到侧栏右缘"
    )
    // 菜单命令挂在整个窗口内容最外层；中间那层 `typeErased()` 只为断开超长的视图类型（启动提速）。
    XCTAssertTrue(source.contains("return withMenuCommands(themedBody.typeErased())\n      .typeErased()\n      .frame(maxWidth: .infinity, maxHeight: .infinity)"))
    XCTAssertTrue(source.contains(".id(\"creator-pagination-\\(last.taskID.rawValue)\")"))
    XCTAssertTrue(source.contains("model.loadNextPageIfNeeded(after: last)"), "分页不能依赖被展开批次替换的末条卡片")
    XCTAssertTrue(source.contains("model.toggleGallerySelection(row.taskID)"))
    XCTAssertTrue(source.contains("canonicalHost(for: creator.identity.platform) == \"mp.weixin.qq.com\""))
    XCTAssertTrue(source.contains("PlatformHistoryGalleryPresentation.showsGallery"))
    XCTAssertTrue(source.contains("PlatformHistoryGallery("))
    XCTAssertTrue(source.contains("isReadingPlatformGalleryItem"))
    XCTAssertTrue(source.contains("platformGalleryScrollTarget"))
    XCTAssertTrue(source.contains("x-post-gallery-back"))
    XCTAssertTrue(source.contains("wechat-gallery-back"))
    XCTAssertTrue(source.contains("historyContextMenu(for: row)"), "新画廊必须保留历史条目的右键操作")
    XCTAssertFalse(
      appSource("HistoryContentView.swift").contains("square.and.arrow.down"),
      "目录行主操作应是「挑选作品」文案，不是下载图标"
    )
    XCTAssertTrue(source.contains("manualLink.creatorAssociationRevision"))
    XCTAssertTrue(source.contains(".sheet(item: $douyinProfileImportRequest)"))
    XCTAssertTrue(source.contains("DouyinProfileImportRequest"))
    XCTAssertFalse(source.contains("isDouyinProfileImportPresented"))
    XCTAssertFalse(source.contains("shouldAutoSummarizeForReading"))
    XCTAssertTrue(source.contains("HistoryMultiSelectionPanel("))
    XCTAssertTrue(source.contains("batch-summarize-history"))
    XCTAssertTrue(source.contains("batch-translate-history"))
    XCTAssertFalse(source.contains("batch-summarize-unsummarized"))
    XCTAssertFalse(source.contains("requestBatchSummaryForUnsummarized"))
    XCTAssertTrue(source.contains("history-unsummarized-empty"))
    XCTAssertTrue(source.contains("history-navigation-tags-all"))
    // 2026-09-23：侧栏次要分组默认收起，展开状态跨启动记住。
    XCTAssertTrue(source.contains("@AppStorage(\"history.navigation.tags-expanded\") private var navigationTagsExpanded = false"))
    // 2026-10-12 走查 #6：标签「显示全部」改成弹层，侧栏永远只摆前 6 个，不再撑开侧栏。
    XCTAssertTrue(source.contains("Array(sidebarTagCloud.prefix(6))"))
    XCTAssertTrue(source.contains("history-navigation-tags-popover"))
    // 2026-10-12 走查 #5：清除入口只在列表筛选片上。钉住标识和调用，
    // 不钉注释里的字——改注释不能算改了行为（2026-10-13 审查）。
    XCTAssertFalse(source.contains("history-navigation-tags-clear"))
    let tagsSection = section(in: source, from: "if navigationTagsExpanded {", to: "utilitiesNavigationSection")
    XCTAssertFalse(tagsSection.contains("clearTagSelection"), "侧栏标签段不应再调用 clearTagSelection")
    let platforms = appSource("PlatformGridView.swift")
    XCTAssertTrue(platforms.contains("Text(name)"), "Platform names must remain visible without hover")
    XCTAssertTrue(platforms.contains("PlatformNavigationRow"))
    XCTAssertTrue(platforms.contains("ForEach(orderedItems)"))
    XCTAssertFalse(platforms.contains("scaleEffect(0.78)"))
    XCTAssertFalse(platforms.contains("GridItem(.flexible(), spacing: 4), GridItem(.flexible()"))
    XCTAssertTrue(platforms.contains(".frame(width: 16, height: 16)"))
    XCTAssertTrue(platforms.contains("alignment: .trailing"))
    XCTAssertFalse(platforms.contains("padding(.horizontal, -6)"))
    XCTAssertTrue(platforms.contains("reduceMotion ? nil : DesignTokens.Motion.instant"), "选中条在减弱动态效果时不得弹跳")
    XCTAssertTrue(source.contains("ScrollViewReader { proxy in"))
    XCTAssertTrue(source.contains(".frame(minHeight: 0, maxHeight: .infinity)"))
    XCTAssertTrue(source.contains("navigationPlatformScrollTarget"))
    XCTAssertTrue(source.contains("contentMargins(.bottom, 20 + sidebarScrollMemory.sectionSlack, for: .scrollContent)"))
    XCTAssertTrue(source.contains("history-navigation-tags-header"))
    let historyVM = appSource("HistoryViewModel.swift")
    // 封面查库已挪到仓储 worker：网格每张卡上屏都走这里，不能在主线程同步读。
    XCTAssertTrue(historyVM.contains("await worker.mediaAsset(history, taskID: taskID)"))
    XCTAssertTrue(historyVM.contains("asset.fileBookmark == nil"))
    // 普通点击=叠加（AND 缩小范围），⌘点击=只看此标签；Syc 2026-07-23 拍板翻转。
    XCTAssertTrue(source.contains("model.toggleTag(item.tag, additive: !NSEvent.modifierFlags.contains(.command))"))
    XCTAssertTrue(sidebar.contains(".frame(maxWidth: .infinity)"))
    XCTAssertFalse(sidebar.contains("history-tag-filters"), "The old horizontal tag rail must not coexist with navigation")
  }

  /// 2026-10-13 走查 #29–#31：只调位置和分组，动作一个没少。
  func testUtilityGroupMoreMenuAndProcessPanelGrouping() {
    let source = historyContentViewSource()

    // #29：回收站和「待…」三行之间留间隔（前面没有待办行时不留）。
    let utilities = section(in: source, from: "private var utilitiesNavigationSection: some View", to: "private var collectionsNavigationSection")
    XCTAssertTrue(utilities.contains("row.scope == .trash && rows.first?.scope != .trash"))

    // #30：「…」菜单里「标签 → 合集 → 归属」排在最前，和列表右键同序；阅读设置挪到导出之后。
    let more = section(in: source, from: "private var moreActionsMenu: some View", to: "private func requestTagEditor()")
    let tag = more.range(of: "history-more-edit-tags")
    let collection = more.range(of: "CollectionMenuItems(model: model, taskIDs: [detail.task.id])")
    let ownership = more.range(of: "OwnershipToggleButton(")
    let export = more.range(of: "Section(\"导出\")")
    let reading = more.range(of: "history-reading-settings-menu")
    let delete = more.range(of: "delete-history")
    XCTAssertNotNil(tag); XCTAssertNotNil(collection); XCTAssertNotNil(ownership)
    XCTAssertNotNil(export); XCTAssertNotNil(reading); XCTAssertNotNil(delete)
    if let tag, let collection, let ownership, let export, let reading, let delete {
      XCTAssertTrue(tag.lowerBound < collection.lowerBound)
      XCTAssertTrue(collection.lowerBound < ownership.lowerBound)
      XCTAssertTrue(ownership.lowerBound < export.lowerBound)
      XCTAssertTrue(export.lowerBound < reading.lowerBound)
      XCTAssertTrue(reading.lowerBound < delete.lowerBound)
    }
    XCTAssertTrue(source.contains("private func requestTagEditor()"))

    // #31：处理面板分三层——工序 / 再产出内容的动作 / 模型与记录；每个动作仍在。
    let extras = section(in: source, from: "@ViewBuilder private var processPanelExtras: some View", to: "private func processExtraButton(")
    XCTAssertTrue(extras.contains("let hasContentExtras"))
    XCTAssertTrue(extras.contains("if hasContentExtras {"))
    for identifier in [
      "history-more-online-transcribe", "history-diarize-local", "history-diarize-online",
      "history-reformat-button", "regenerate-history", "history-open-model-settings", "history-run-panel-toggle",
    ] {
      XCTAssertTrue(extras.contains(identifier), "处理面板里的「\(identifier)」不能丢")
    }
  }

  func testNavigationTagsAndDetailEditorBindToViewModelWithoutRemoteImages() {
    let source = historyContentViewSource()
    let sidebar = section(in: source, from: "private var sidebar: some View", to: "@ViewBuilder private var detail")
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")

    // 钉「侧栏有一个绑到 searchText 的搜索框」，不钉占位文字怎么写——
    // 原来钉的是完整字面量，于是调整占位文字就假失败。
    //
    // 但要求两个片段落在同一行：拆成两个 contains 的话，一个无关的 TextField
    // 加上另一处对 searchText 的引用就能凑合通过，等于什么都没钉住。
    // 搜索框换成自持草稿的 DebouncedSearchField：每个按键只重排它自己，
    // 提交值仍绑到 searchText；两个片段同一行的要求不变。
    XCTAssertTrue(
      sidebar.split(separator: "\n").contains {
        $0.contains("DebouncedSearchField(") && $0.contains("committed: model.searchText")
      }
    )
    XCTAssertTrue(sidebar.contains("history-filter-empty"))
    // 2026-10-09：素材类型并进标签入口，在弹窗最上面一排，不再单独一个下拉。
    // 2026-10-13 走查 #30：「…」菜单里多了一条「标签与素材类型…」，靠 openRequest 唤起这个入口。
    XCTAssertTrue(detail.contains("HistoryTagEditor("))
    XCTAssertTrue(detail.contains("tags: detail.tags, model: model, showsMaterialTypes: true, composerInPopover: true,"))
    XCTAssertTrue(detail.contains("openRequest: tagEditorRequest"))
    // Chips-first: composer is collapsed behind a toggle; no always-on heavy form.
    XCTAssertTrue(source.contains("history-tag-add-toggle"))
    XCTAssertTrue(source.contains("history-tag-add"))
    XCTAssertTrue(source.contains("history-tag-suggestions"))
    XCTAssertTrue(source.contains("isComposerExpanded"))
    XCTAssertTrue(source.contains("history-tag-empty-hint"))
    XCTAssertFalse(source.contains("AsyncImage"), "Tags must not add a new remote rendering path")
  }

  func testReadingModeKeepsActionToolbarUnderTitleBeforeReadingSurface() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")

    XCTAssertTrue(detail.contains("history-action-toolbar"))
    XCTAssertTrue(detail.contains("actionToolbar"))
    XCTAssertTrue(detail.contains("readingSurface"))
    XCTAssertTrue(detail.contains("actionPill"))
    XCTAssertFalse(
      detail.contains("summaryArtifact != nil && translationArtifact == nil"),
      "翻译醒目不能再暗示必须先总结"
    )
    let actions = section(in: detail, from: "private var actionToolbar", to: "private var captureAndRunControlsExtras")
    XCTAssertTrue(actions.contains(".buttonStyle(.borderless)"), "生成动作不应再用填充主按钮和标题抢权重")
    XCTAssertFalse(actions.contains(".buttonStyle(.borderedProminent)"))
    // Run/capture metadata sits under the title, not after the reading body.
    XCTAssertTrue(detail.contains("history-run-metadata") || detail.contains("if let run = newestRun"))
    XCTAssertTrue(detail.contains("history-capture-metadata"))
    if let meta = detail.range(of: "metadata"), let reading = detail.range(of: "readingSurface") {
      XCTAssertLessThan(meta.lowerBound, reading.lowerBound, "metadata must appear above the reading surface")
    } else {
      XCTFail("metadata/readingSurface order anchors missing")
    }
    // Result and source stay reachable after summarize/translate.
    XCTAssertTrue(detail.contains("history-reading-pane-picker"))
    XCTAssertTrue(detail.contains("history-reading-result"))
    XCTAssertTrue(detail.contains("history-reading-source"))
    // Completion feedback + no dead "格式" placeholder in the toolbar.
    XCTAssertTrue(detail.contains("history-run-completion-banner"))
    XCTAssertFalse(detail.contains("disabledAction(\"格式\""))
    // Plain text lives in the share menu, not as an inline checkbox over body.
    XCTAssertTrue(detail.contains("Label(\"纯文本\", systemImage: \"text.alignleft\")"))
    XCTAssertTrue(detail.contains("showsInlinePlainTextToggle: false"))
    XCTAssertTrue(detail.contains("onFollowWikiLink:"), "阅读区双链必须接到 followWikiLink，不能只在编辑器里可点")
    // 转写 / 笔记默认排版，单击进编辑；空笔记仍一打开就写。
    XCTAssertTrue(detail.contains("onRequestEdit:"))
    XCTAssertTrue(detail.contains("beginSourceEditing"))
    XCTAssertTrue(detail.contains("finishSourceEditing"))
    XCTAssertTrue(detail.contains("if body.isEmpty"))
    XCTAssertFalse(
      detail.contains("\"编辑转写\""),
      "进入编辑不应再依赖右上角「编辑转写」按钮"
    )
    XCTAssertTrue(
      detail.contains("suppressSourceEditFinishUntil"),
      "打开编辑器的那次点击不能立刻被当成失焦退出"
    )
    XCTAssertTrue(source.contains("SourceEditClickOutsideMonitor"))
    XCTAssertTrue(detail.contains("sourceEditClickOutside.start()"))
  }

  func testDetailUsesCenteredReadingColumnAndShowsStandaloneEngagementStats() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(
      detail.contains("maxWidth: readingContentMaxWidth"),
      "内容列上限应随字号联动，而不是钉死的 680pt"
    )
    XCTAssertTrue(detail.contains("let scaled = DesignTokens.Layout.readingAbsoluteMaxWidth(bodySize: readingFont.bodySize)"))
    XCTAssertTrue(detail.contains("isFocusReading ? min(Self.focusReadingMaxWidth, scaled) : scaled"))
    XCTAssertTrue(detail.contains(".frame(maxWidth: .infinity, alignment: .center)"))
    XCTAssertTrue(detail.contains(".padding(.horizontal, DesignTokens.Layout.readingHorizontalInset)"))
    XCTAssertFalse(detail.contains(".padding(.leading, 48)"))
    // Show engagement only when frontmatter actually carries stats; missing stays "—"/未获取.
    // Do not force an empty WeChat strip that implies every old article now has live counts.
    XCTAssertTrue(detail.contains("if sourceFrontmatter.hasEngagementStats"))
    XCTAssertFalse(detail.contains("!isWeChatCapture && sourceFrontmatter.hasEngagementStats"))
    XCTAssertFalse(detail.contains("hasEngagementStats || isWeChatCapture"))
    XCTAssertTrue(detail.contains("history-engagement-stats"))
    XCTAssertFalse(detail.contains("history-engagement-snapshot-note"), "「采集时快照」只放悬停说明，不再占一个标签位")
    XCTAssertTrue(detail.contains("互动数据是保存时的数字"))
    XCTAssertTrue(detail.contains("sourceByline"), "作者、日期、站点应收成一行，不再各占一列表单")
  }

  /// 标题区去重（2026-10-09 Syc 走查）：别处已经写着的不再写；来源按钮进顶栏成一组。
  func testTitleAreaDropsRepeatedFactsAndGroupsSourceActionsInToolbar() {
    let source = historyContentViewSource()
    let byline = section(in: source, from: "private var sourceBylineText", to: "private var hasCollapsedRunMetadata")
    XCTAssertFalse(byline.contains("HistorySourceLinkPresentation.host"), "站点看列表行的平台图标")
    XCTAssertFalse(byline.contains("\"存于 \""), "存入日期看列表分组和行尾")
    XCTAssertFalse(byline.contains("bylineText(for: detail.media)"), "时长看播放条，体积进访达按钮的悬停")
    XCTAssertTrue(byline.contains("\" 发布\""), "外部内容的日期写「发布」")
    XCTAssertTrue(byline.contains("\" 存入\""), "自己导入或另外存入的日期写「存入」")
    XCTAssertTrue(byline.contains("\" 创建\""), "笔记的日期写「创建」")

    let header = section(in: source, from: "private var sourceByline: some View {", to: "private enum VideoFetchNoticeKind")
    XCTAssertTrue(header.contains(".help(sourceDateHelp)"), "完整的发布 / 保存时间放悬停")
    let bylineView = section(in: header, from: "private var sourceByline: some View {", to: "private var sourceDateHelp")
    XCTAssertFalse(bylineView.contains("Button"), "按钮不再挂在来源行末尾")
    let group = section(in: header, from: "@ViewBuilder private var detailActionsCapsule", to: "private var sourceActionsSeparator")
    XCTAssertTrue(group.contains(".background(Capsule("), "按钮要有同一块底片")
    // 2026-10-13（Syc 定）：收藏和「更多」也在右上角这个胶囊里，收藏在最左、更多在最右。
    XCTAssertTrue(group.contains("reading-toggle-favorite"))
    XCTAssertTrue(group.contains("model.canToggleFavorite"), "收藏的显示条件不变")
    XCTAssertTrue(group.contains("moreActionsMenu"))
    let favoritePosition = group.range(of: "reading-toggle-favorite")?.lowerBound
    let morePosition = group.range(of: "      moreActionsMenu")?.lowerBound
    let openPosition = group.range(of: "history-source-url-open")?.lowerBound
    XCTAssertTrue(favoritePosition != nil && openPosition != nil && morePosition != nil
      && favoritePosition! < openPosition! && openPosition! < morePosition!, "顺序：收藏 → 来源按钮 → 更多")
    XCTAssertTrue(group.contains("history-source-url-open"))
    XCTAssertTrue(group.contains("history-source-url-copy"))
    XCTAssertTrue(group.contains("activateFileViewerSelecting"))
    XCTAssertTrue(group.contains("history-reveal-media-file"))
    for item in ["打开原页面", "复制原文链接", "在访达中显示文件"] {
      XCTAssertTrue(group.contains(item), "每个按钮都要有悬停名称：\(item)")
    }

    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let toolbar = section(in: detail, from: ".toolbar {\n      // 收藏、来源按钮、更多都在右上角同一个胶囊里", to: ".accessibilityIdentifier(\"history-detail\")")
    XCTAssertTrue(toolbar.contains("detailActionsCapsule"))
    XCTAssertFalse(toolbar.contains("ControlGroup"), "左上角不再单独放收藏和更多")
    let more = section(in: detail, from: "private var moreActionsMenu: some View", to: "private var sourceActionsSeparator")
    XCTAssertTrue(more.contains("OwnershipToggleButton("), "改为自有 / 外部挪进「更多」")
    XCTAssertTrue(more.contains("export-history"), "菜单内容和标识不变")

    let bar = section(in: source, from: "private var classificationBar: some View", to: "/// 页尾的笔记")
    XCTAssertFalse(bar.contains("Ownership"), "归属不再常驻标题下")
    XCTAssertFalse(source.contains("private var materialTypeMenu"), "素材类型不再单独一个下拉")

    let engagement = section(in: source, from: "private func engagementCompactChips", to: "/// 互动数据的一行式文本")
    XCTAssertTrue(engagement.contains("weight: .semibold, monospacedDigit: true"), "数字要比名称醒目")
    XCTAssertTrue(engagement.contains(".foregroundStyle(theme.primaryText)"))
    XCTAssertFalse(engagement.contains("systemImage"), "不加图标")
    XCTAssertTrue(engagement.contains("TagPillFlowLayout("), "窄窗口里互动数要折行，不能压出正文栏")

    let editor = section(in: source, from: "private struct HistoryTagEditor: View", to: "private struct HistoryTagChip")
    let canOpen = section(in: editor, from: "private var canOpenComposer: Bool", to: "private var hasChipTags")
    XCTAssertTrue(canOpen.contains("composerInPopover && showsMaterialTypes"), "标签贴满了也要能点开弹窗取消素材类型")
  }

  /// 右键「标签」子菜单和详情页「标签与素材类型」同一结构；菜单名 2–4 字（2026-10-09 Syc 定）。
  func testContextMenuMergesTagsAndMaterialTypesWithShortNames() {
    let source = historyContentViewSource()
    let tags = section(in: source, from: "@ViewBuilder private func tagContextMenu", to: "/// 「改为自有 / 改为外部」")
    XCTAssertTrue(tags.contains("Section(\"素材类型\")"))
    XCTAssertTrue(tags.contains("Section(\"标签\")"))
    XCTAssertTrue(tags.contains("Label(\"标签\", systemImage: \"tag\")"))
    XCTAssertTrue(tags.contains("!materialNames.contains"), "素材类型不在常用标签里重复")
    XCTAssertFalse(source.contains("private func materialContextMenu"), "不再单独一个「素材类型」子菜单")
    let menu = section(in: source, from: "@ViewBuilder private func regularHistoryContextMenu", to: "/// 对单条内容跑总结")
    XCTAssertTrue(menu.contains("tagContextMenu(for: row)"))
    XCTAssertFalse(menu.contains("Label(\"添加标签\""))
    for old in ["在浏览器中打开\"", "重新生成总结", "总结选中的", "翻译选中的"] {
      XCTAssertFalse(menu.contains(old), "右键菜单旧文案：\(old)")
    }
    let commands = appSource("LinkDigestApp.swift")
    for name in ["粘贴链接", "今日笔记", "随手记", "导入文件…", "搜索内容", "放大字号", "缩小字号", "实际大小", "Button(\"使用说明\")"] {
      XCTAssertTrue(commands.contains(name), "菜单栏应有：\(name)")
    }
  }

  /// 只有一层文字时，页签叫「文案」还是「正文」按帖子结构判断（2026-10-13 第三批）。
  func testSingleSourceTabIsNamedByPostStructure() {
    let source = historyContentViewSource()
    let title = section(in: source, from: "private func readingTabTitle", to: "private func selectReadingTab")
    XCTAssertTrue(title.contains("singleSourceIsCaption"))
    XCTAssertTrue(title.contains("SourceLayer.caption.tabTitle"))
    XCTAssertTrue(title.contains("\"正文\""))
    let rule = section(in: source, from: "private var singleSourceIsCaption", to: "private var hasPresentableCaption")
    XCTAssertTrue(rule.contains("SourceTabNaming.isCaption("))
    XCTAssertFalse(rule.contains("hadMediaDescriptor"))
    XCTAssertFalse(rule.contains("bodyText"), "字数 / 正文长短不再参与判断")
  }

  func testWeChatPropertiesShowSourceFieldsWithoutInventingEngagementStats() {
    let source = historyContentViewSource()
    let byline = section(in: source, from: "private var sourceBylineText", to: "private var hasCollapsedRunMetadata")
    XCTAssertTrue(byline.contains("sourceFrontmatter.accountName"), "公众号名应出现在 byline，不再单独占一行")
    // The cover thumbnail was removed on purpose: a WeChat cover is usually a
    // repeat of the first body image or a promotional card, and showing it above
    // the text displaced the article's real opening. The body carries its own
    // images in the author's order, which is the only ordering worth trusting.
    XCTAssertFalse(source.contains("history-wechat-cover-image"))
    XCTAssertTrue(source.contains("if sourceFrontmatter.hasEngagementStats"))
    XCTAssertFalse(source.contains("hasEngagementStats || isWeChatCapture"))
    XCTAssertTrue(source.contains("CreatorWorkMetricLayout.visibleSlots(forHost: host)"))
    XCTAssertFalse(source.contains("read_num"))
    XCTAssertFalse(source.contains("like_num"))
    XCTAssertTrue(source.contains("appendsUnusedLocalImages: !readingFormat.keepsImagePositions"))
    XCTAssertTrue(source.contains("groupsConsecutiveImages: !readingFormat.keepsImagePositions"))
  }

  func testWeChatArticleBodyPrecedesTheGeneralMediaSection() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(detail.contains("presentsArticleBeforeMedia"))
    XCTAssertTrue(detail.contains("hasInlineArticleVideos"))
    XCTAssertTrue(detail.contains("isLongFormArticleCapture"))
    XCTAssertTrue(detail.contains("RemoteMarkdownImageStagingPolicy.isSubstantiveWeChatArticle"))
    XCTAssertTrue(detail.contains("if presentsArticleBeforeMedia"))
    XCTAssertTrue(detail.contains("if !presentsArticleBeforeMedia"))
    guard let articleBranch = detail.range(of: "if presentsArticleBeforeMedia"),
          let articleReading = detail.range(of: "readingSurface", range: articleBranch.upperBound..<detail.endIndex),
          let media = detail.range(of: "if let localMediaFileURL", range: articleReading.upperBound..<detail.endIndex),
          let videoFirstBranch = detail.range(of: "if !presentsArticleBeforeMedia", range: media.upperBound..<detail.endIndex),
          let videoFirstReading = detail.range(of: "readingSurface", range: videoFirstBranch.upperBound..<detail.endIndex),
          let mindMap = detail.range(of: "MindMapSectionView", range: videoFirstReading.upperBound..<detail.endIndex)
    else { return XCTFail("WeChat/article and video-first ordering anchors are unavailable") }
    XCTAssertLessThan(articleReading.lowerBound, media.lowerBound)
    XCTAssertLessThan(media.lowerBound, videoFirstReading.lowerBound)
    XCTAssertLessThan(videoFirstReading.lowerBound, mindMap.lowerBound, "Derived mind map must not displace reading content")
  }

  func testWeChatNeverRendersEmbeddedVideoOrVideoMetadata() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(detail.contains("latestSnapshot?.platform == \"wechat\""))
    XCTAssertTrue(detail.contains("hasInlineArticleVideos"))
    XCTAssertTrue(detail.contains("if !suppressesEmbeddedMedia"))
    XCTAssertTrue(detail.contains("guard !suppressesEmbeddedMedia else { return nil }"))
  }

  func testDouyinRepeatedSourceBodyIsHiddenUnlessItAddsNewInformation() {
    let title = "@杨一面对面 · 5天前 2人共创创业第24集：商业问道已是最新集"
    let repeated = "---\nauthor: \"杨一面对面\"\n---\n\n# \(title)\n\n\(title)"
    XCTAssertTrue(CapturedSourceBodyPresentation.isRedundantDouyinBody(
      platform: "douyin",
      title: title,
      markdown: repeated
    ))
    XCTAssertFalse(CapturedSourceBodyPresentation.isRedundantDouyinBody(
      platform: "douyin",
      title: title,
      markdown: "\(repeated)\n\n这是标题之外的新信息。"
    ))
    XCTAssertFalse(CapturedSourceBodyPresentation.isRedundantDouyinBody(
      platform: "wechat",
      title: title,
      markdown: repeated
    ))

    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct TitleHeightPreferenceKey")
    // The redundancy check survives, but its only job now is picking the default
    // pane. It must not remove the source pane from reach: a Douyin capture whose
    // body echoes the title still carries author / published / engagement
    // frontmatter that exists nowhere else in the UI.
    XCTAssertTrue(detail.contains("hasPresentableSourceBody"))
    XCTAssertTrue(detail.contains("defaultReadingPane"))
    XCTAssertTrue(detail.contains("showsLiveRunInReadingPane || hasResultBody || hasSourceBody"))
    XCTAssertTrue(detail.contains("if !presentsArticleBeforeMedia, showsReadingSurface"))
  }

  func testEchoedOpeningTitleIsStrippedFromTheReadingCard() {
    let title = "The deepseek of DeepSeek Harness: Overengineering or built for self-evolution?"
    let body = """
    # \(title)

    2026-08-20 36 min

    对 DeepSeek Harness 的一次 deepseek。
    """
    let stripped = CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: body)
    XCTAssertFalse(stripped.contains(title), "阅读卡不应再印一遍已经在页眉的标题")
    XCTAssertFalse(stripped.contains("36 min"), "紧跟标题的日期/时长行也是重复信息")
    XCTAssertTrue(stripped.contains("对 DeepSeek Harness 的一次 deepseek。"))
    XCTAssertEqual(
      CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: "目录\n\n第一节"),
      "目录\n\n第一节",
      "对不上标题的开头不能剥"
    )
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("strippingEchoedOpening(title: title, from: cleaned, style: style)"))
    XCTAssertTrue(source.contains("guard !isOwnWriting else { return cleaned }"))
  }

  func testFilteredEmptyDoesNotLookLikeAnEmptyLibrary() {
    let source = historyContentViewSource()
    let sidebar = section(in: source, from: "private var sidebar: some View", to: "@ViewBuilder private var detail")
    let emptyDetail = section(in: source, from: "private var emptyDetail: some View", to: "private func createNote()")
    XCTAssertTrue(sidebar.contains("history-filter-empty"))
    XCTAssertTrue(sidebar.contains("history-empty"))
    XCTAssertTrue(sidebar.contains("history-notes-empty"))
    XCTAssertTrue(sidebar.contains("history-unsummarized-empty"))
    XCTAssertTrue(source.contains("history-creator-directory-empty"))
    XCTAssertTrue(source.contains("history-creator-directory-filtered-empty"))
    XCTAssertTrue(source.contains("history-creator-zero-works"))
    XCTAssertTrue(source.contains("history-creator-directory-works-empty"))
    XCTAssertTrue(source.contains("尚未保存作品"))
    XCTAssertTrue(emptyDetail.contains("showsCreatorZeroWorks"))
    guard
      let zeroWorks = emptyDetail.range(of: "showsCreatorZeroWorks"),
      let filterFirst = emptyDetail.range(of: "hasActiveFilter")
    else {
      return XCTFail("零作品必须在通用筛选空状态之前判断")
    }
    XCTAssertLessThan(zeroWorks.lowerBound, filterFirst.lowerBound)
    XCTAssertTrue(source.contains("notes-empty-detail"))
    XCTAssertTrue(source.contains("还没有保存页面"))
    XCTAssertTrue(emptyDetail.contains("hasActiveFilter"))
    XCTAssertTrue(emptyDetail.contains("history-filter-empty-detail"))
    XCTAssertTrue(emptyDetail.contains("emptyNotesDetail"))
    XCTAssertTrue(emptyDetail.contains("emptyCaptureDetail"))
    XCTAssertTrue(source.contains("没有符合条件的内容"))
    XCTAssertTrue(source.contains("调整搜索词或清除筛选后再试"))
    XCTAssertFalse(source.contains("该分类下暂无内容"))
    XCTAssertFalse(source.contains("没有搜索结果"))
    guard
      let filter = emptyDetail.range(of: "hasActiveFilter"),
      let notes = emptyDetail.range(of: "emptyNotesDetail"),
      let capture = emptyDetail.range(of: "emptyCaptureDetail")
    else {
      return XCTFail("详情空状态必须先判断筛选，再区分笔记和抓取欢迎页")
    }
    XCTAssertLessThan(filter.lowerBound, notes.lowerBound)
    XCTAssertLessThan(notes.lowerBound, capture.lowerBound)
  }

  func testEchoedOpeningKeepsTheOnlyLineWhenItEqualsTheTitle() {
    let title = "A short X post about one idea"
    XCTAssertEqual(
      CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: title),
      title
    )
    XCTAssertEqual(
      CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: "# \(title)"),
      "# \(title)"
    )
  }

  func testEchoedOpeningKeepsTitleAndInfoLineWhenThereIsNoBody() {
    let title = "The deepseek of DeepSeek Harness: Overengineering or built for self-evolution?"
    let markdown = """
    # \(title)

    2026-08-20 36 min
    """
    XCTAssertEqual(
      CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: markdown),
      markdown
    )
  }

  func testEchoedOpeningStillStripsTitleWhenAParagraphRemains() {
    let title = "The deepseek of DeepSeek Harness: Overengineering or built for self-evolution?"
    let markdown = """
    # \(title)

    2026-08-20 36 min

    对 DeepSeek Harness 的一次 deepseek。
    """
    let stripped = CapturedSourceBodyPresentation.strippingEchoedOpening(title: title, from: markdown)
    XCTAssertFalse(stripped.contains(title))
    XCTAssertFalse(stripped.contains("36 min"))
    XCTAssertEqual(stripped, "对 DeepSeek Harness 的一次 deepseek。")
  }

  func testEchoedBylineDoesNotDropAnOrdinaryFirstParagraph() {
    let title = "储蓄"
    let dashRange = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "# 储蓄\n\n从20-30岁开始存钱，比盯着指数更重要。"
    )
    XCTAssertTrue(dashRange.contains("从20-30岁开始存钱，比盯着指数更重要。"), "含 20 和 - 的正常首段不能当日期行")
    XCTAssertFalse(dashRange.contains("# 储蓄"))

    let yearSentence = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "# 储蓄\n\n2020年我开始做独立开发。"
    )
    XCTAssertEqual(yearSentence, "2020年我开始做独立开发。")

    let englishDated = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: "A start",
      from: "# A start\n\nOn 2026-09-01 I started writing"
    )
    XCTAssertEqual(englishDated, "On 2026-09-01 I started writing")
  }

  func testDouyinCaptionKeepsMatchingBodyAndHashtags() {
    let title = "Astra的搭配blender实现平面图建模 又是一大步"
    let style = CapturedSourceBodyPresentation.EchoedOpeningStyle.stripSyntheticTitleHeadingOnly
    let firstPlusTags = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "\(title)\n\n#blender #平面图",
      style: style
    )
    XCTAssertTrue(firstPlusTags.contains(title), "真实配文首段即使与标题相同也要留下")
    XCTAssertTrue(firstPlusTags.contains("#blender"))
    XCTAssertTrue(firstPlusTags.contains("#平面图"))

    XCTAssertEqual(
      CapturedSourceBodyPresentation.strippingEchoedOpening(
        title: title,
        from: title,
        style: style
      ),
      title
    )

    let withHeading = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "# \(title)\n\n\(title)\n\n#blender #平面图",
      style: style
    )
    XCTAssertFalse(withHeading.hasPrefix("# \(title)"))
    XCTAssertTrue(withHeading.contains(title))
    XCTAssertTrue(withHeading.contains("#blender"))

    let headingOnly = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "# \(title)",
      style: style
    )
    XCTAssertFalse(headingOnly.contains("# \(title)"))

    let unchanged = CapturedSourceBodyPresentation.strippingEchoedOpening(
      title: title,
      from: "\(title)\n\n#blender",
      style: .stripMatchingOpening
    )
    XCTAssertFalse(unchanged.contains(title), "非抖音仍剥与标题相同的首段")
    XCTAssertTrue(unchanged.contains("#blender"))

    let source = historyContentViewSource()
    let caption = section(
      in: source,
      from: "private var hasPresentableCaption: Bool",
      to: "private var availableSourceLayers"
    )
    XCTAssertFalse(caption.contains("isRedundantDouyinBody"), "抖音配文层不能因与标题相同而隐藏")
    XCTAssertTrue(source.contains("stripSyntheticTitleHeadingOnly"))
    XCTAssertTrue(source.contains("hasPresentableCaption"))
    let panes = section(
      in: source,
      from: "private var availableReadingPanes",
      to: "private var showsReadingPanePicker"
    )
    XCTAssertTrue(panes.contains("hasPresentableCaption"), "无转写的抖音视频也要有原文面板")
    let layered = section(
      in: source,
      from: "private var showsLayeredSource: Bool",
      to: "private var isDouyinCapture"
    )
    XCTAssertTrue(layered.contains("isDouyinCapture && hasPresentableCaption"))
  }

  func testHistoryTagEmptyStateIsMinimalWithoutLongHint() {
    let source = historyContentViewSource()
    XCTAssertFalse(source.contains("标签将在总结后自动生成"))
    XCTAssertTrue(source.contains("history-tag-empty-hint"))
  }

  func testGitHubReadmeImagesAreLoadedOnlyFromHistoryLocalCache() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(detail.contains("localImageURLs"))
    XCTAssertTrue(detail.contains("localImageURLs: localImageURLs"))
    XCTAssertTrue(detail.contains("showsInlinePlainTextToggle: false"))
    XCTAssertTrue(source.contains("LocalMarkdownImageLayout") || source.contains("localImageURLs: localImageURLs"))
    XCTAssertFalse(detail.contains("AsyncImage"), "History must not load README images from the network at render time")
    // 旧的 localImageGallery 已删除：它在 body 里同步全分辨率解码（NSImage(contentsOf:)），
    // 本地图片统一走 InlineArticleImageView 的后台下采样路径。
    XCTAssertFalse(detail.contains("NSImage(contentsOf:"), "Detail must not decode full-resolution images synchronously in body")
  }

  func testDetailHostsLocalAVKitVideoCardForLoopVMedia() {
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("HistoryVideoPlayerCard"))
    XCTAssertTrue(source.contains("localMediaFileURL"))
    XCTAssertTrue(source.contains("import AVKit"))
    XCTAssertTrue(source.contains("history-video-player-card"))
    XCTAssertFalse(source.contains("AVPlayer(url: URL(string:"), "Must not stream remote signed URLs from History")
  }

  func testCurrentCapturePreviewCardHasLifecycleAndAccessibilityGates() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let preview = section(in: source, from: "struct CurrentCaptureMediaPreviewCard: View", to: "/// Top-of-detail video card")

    XCTAssertTrue(detail.contains("showsCurrentCapture"))
    XCTAssertTrue(detail.contains("let captureDescriptor = capture.mediaDescriptor"))
    XCTAssertTrue(detail.contains("localMediaFileURL == nil"))
    XCTAssertTrue(detail.contains("CurrentCaptureMediaPreviewCard"))
    XCTAssertTrue(detail.contains("HistorySessionMediaUnavailableCard"))
    XCTAssertTrue(detail.contains("HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable"))
    XCTAssertTrue(preview.contains(".onChange(of: descriptor)"))
    XCTAssertTrue(preview.contains(".onDisappear"))
    // 共享 controller：卡片不 release，由列表预热宿主在离开可播上下文时 release。
    XCTAssertTrue(preview.contains("cancelGeometryAndStatusMonitors()"))
    XCTAssertTrue(source.contains("synchronizeRemotePreviewPreheat"))
    XCTAssertTrue(source.contains("remotePreviewPlayback.release()"))
    XCTAssertTrue(preview.contains("VideoPlayer(player: playback.player)"))
    XCTAssertTrue(preview.contains("history-video-preview-card"))
    XCTAssertTrue(preview.contains("history-video-remote-player"))
    XCTAssertTrue(preview.contains("history-video-preview-degradation"))
    XCTAssertTrue(preview.contains("history-video-preview-favorite"))
    XCTAssertTrue(preview.contains("history-video-preview-favorite-status"))
    XCTAssertTrue(preview.contains("history-video-preview-expired"))
    XCTAssertTrue(preview.contains("正在连接视频流"))
    XCTAssertTrue(preview.contains("history-video-preview-preparing"))
    XCTAssertTrue(preview.contains("history-video-preview-network-unavailable"))
    XCTAssertTrue(preview.contains("history-video-preview-retry"))
  }

  func testCurrentAndRestoredBilibiliPreviewCardsExposeQualitySelection() {
    let source = historyContentViewSource()
    let detail = section(
      in: source,
      from: "private struct HistoryDetailView: View",
      to: "private struct DataDestinationDisclosureView"
    )
    let currentCapture = section(
      in: detail,
      from: "let captureDescriptor = capture.mediaDescriptor",
      to: "} else if let youTubeVideoID"
    )
    let restoredCapture = section(
      in: detail,
      from: "let sessionDescriptor = sessionMediaPlayback.cachedDescriptor",
      to: "} else if HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable"
    )

    for branch in [currentCapture, restoredCapture] {
      XCTAssertTrue(branch.contains("onSelectQuality: { quality in"))
      XCTAssertTrue(branch.contains("qualityOverride: quality"))
      XCTAssertTrue(branch.contains("selectedQuality: sessionMediaPlayback.chosenQuality"))
      XCTAssertTrue(branch.contains(".id(sessionMediaPlayback.generation)"))
      let select = section(
        in: branch,
        from: "onSelectQuality: { quality in",
        to: "selectedQuality:"
      )
      XCTAssertTrue(select.contains("requestRefresh("))
      XCTAssertFalse(
        select.contains("remotePreviewPlayback.release()"),
        "换档不能先拆掉正在播的画面"
      )
      XCTAssertFalse(
        select.contains("invalidateAndRefresh("),
        "换档不能先清掉还能播的旧地址"
      )
      // 诊断仍挂在带清晰度菜单的分支上，但出货默认不渲染。
      XCTAssertTrue(
        branch.contains("streamSelectionDiagnostic"),
        "带清晰度菜单的分支必须同时挂上选流诊断"
      )
    }
    XCTAssertTrue(
      detail.contains("showsStreamSelectionDiagnostic"),
      "选流诊断必须有出货开关，不能把 Cookie / API 档位直接铺在播放器下"
    )
    XCTAssertTrue(detail.contains("LINKDIGEST_PRINT_CHANGES"))
    XCTAssertTrue(
      currentCapture.contains(
        "sessionMediaPlayback.cachedDescriptor(for: capture.taskID)"
      ),
      "当前抓取手选清晰度后必须改用刚刷新的会话地址"
    )
  }

  func testVideoMetadataUsesRefreshedSessionDescriptorBeforeUnavailableFallback() {
    let source = historyContentViewSource()
    let metadata = section(
      in: source,
      from: "private var videoMetadataValue: String?",
      to: "private func formatMediaDuration"
    )

    XCTAssertTrue(
      metadata.contains("sessionMediaPlayback.cachedDescriptor(for: detail.task.id)")
    )
    XCTAssertTrue(metadata.contains("case .playable = CurrentCaptureMediaPreview.resolve(descriptor)"))
    XCTAssertLessThan(
      metadata.range(of: "sessionMediaPlayback.cachedDescriptor(for: detail.task.id)")!.lowerBound,
      metadata.range(of: "return \"已保存 · 这里不能播\"")!.lowerBound
    )
  }

  func testSessionOnlyUnavailablePresentationIsDesignNotError() {
    // 抓取事实优先：V2 MediaDescriptor（任意平台，含 x / github / generic）。
    for platform in ["bilibili", "xiaohongshu", "douyin", "x", "github", "generic"] {
      XCTAssertTrue(
        HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
          hadMediaDescriptor: true,
          hasLocalMediaFile: false,
          hasLocalMediaRow: false,
          hasLocalMediaResolutionFailure: false,
          isCurrentCaptureWithDescriptor: false,
          isYouTube: false,
          legacyPlatformHint: platform
        ),
        "V2 media fact must show session card for \(platform)"
      )
    }

    // 纯文字 X（V1，无 MediaDescriptor）不得冒充视频。
    XCTAssertFalse(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: false,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false,
        legacyPlatformHint: "x"
      )
    )
    // wechat 扩展侧丢弃 media，不会有 V2 事实；平台名本身也不应触发。
    XCTAssertFalse(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: false,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false,
        legacyPlatformHint: "wechat"
      )
    )

    // 当前抓取仍有 descriptor：走播放卡。
    XCTAssertFalse(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: true,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: true,
        isYouTube: false
      )
    )
    // 本机已保存：走本地播放卡。
    XCTAssertFalse(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: true,
        hasLocalMediaFile: true,
        hasLocalMediaRow: true,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false
      )
    )
    // 抖音图文帖即使误带事实也不当视频速览。
    XCTAssertFalse(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: true,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false,
        isDouyinImagePost: true,
        legacyPlatformHint: "douyin"
      )
    )
    // 极老 V1 抖音视频：无 V2 合同行时仍用平台兜底。
    XCTAssertTrue(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: false,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false,
        legacyPlatformHint: "douyin"
      )
    )
    // 极老 V1 B 站视频：合同是 v1、库里没有 media_assets，重启后会话缓存清空
    // 时仍应出现「重新获取播放」，不能整块消失只剩转写稿。
    XCTAssertTrue(
      HistorySessionMediaPresentation.shouldShowSessionOnlyUnavailable(
        hadMediaDescriptor: false,
        hasLocalMediaFile: false,
        hasLocalMediaRow: false,
        hasLocalMediaResolutionFailure: false,
        isCurrentCaptureWithDescriptor: false,
        isYouTube: false,
        legacyPlatformHint: "bilibili"
      )
    )

    XCTAssertEqual(HistorySessionMediaPresentation.title, "播放地址过期了")
    XCTAssertTrue(HistorySessionMediaPresentation.explanation.contains("只在保存当时有效"))
    XCTAssertFalse(HistorySessionMediaPresentation.explanation.contains("加载失败"))
    XCTAssertFalse(HistorySessionMediaPresentation.explanation.contains("地址已失效"))
    XCTAssertEqual(HistorySessionMediaPresentation.openSourceActionTitle, "打开原页面")
    XCTAssertEqual(HistorySessionMediaPresentation.refreshActionTitle, "重新获取播放")
  }

  func testDesktopExecutableExplicitlyLinksAVKitFramework() {
    let package = desktopPackageSource()
    let appTarget = section(
      in: package,
      from: ".executableTarget(\n    name: \"LinkDigestApp\"",
      to: ".executableTarget(name: \"LinkDigestNativeHost\""
    )

    XCTAssertTrue(appTarget.contains(".linkedFramework(\"AVKit\")"))
  }

  func testVideoSaveUsesNativePanelAndLocalOnlyCopyPath() {
    let source = historyContentViewSource()
    let video = section(in: source, from: "struct HistoryVideoPlayerCard: View", to: "/// UI state changes")

    XCTAssertTrue(video.contains("NSSavePanel()"))
    XCTAssertTrue(video.contains("Button(\"另存一份\""))
    XCTAssertTrue(video.contains("history-video-save-local"))
    XCTAssertTrue(video.contains("LocalMediaExport.isSupportedLocalFile"))
    XCTAssertTrue(video.contains("fileManager.copyItem(at: source, to: temporaryURL)"))
    XCTAssertTrue(video.contains("fileManager.replaceItemAt(destination, withItemAt: temporaryURL)"))
    XCTAssertFalse(video.contains("URLSession"))
    XCTAssertFalse(video.contains("downloadTask"))
    XCTAssertFalse(video.contains("dataTask"))
  }

  func testVideoMetadataAndAllActionsPrecedeAspectCorrectPlayer() {
    // 播放卡片已拆到 HistoryMediaPlayback.swift；整份读，不再切片。
    let video = appSource("HistoryMediaPlayback.swift")

    // 2026-10-04 详情页精简：时长、体积并进标题下面的来源行（`bylineText`），视频卡不再单独占一行；
    // 「另存一份」「放大」挂在视频右上角、悬停才出现，所以在播放器之后定义、叠在播放器上。
    let byline = video.range(of: "static func bylineText(for media: MediaAsset?) -> String?")
    let player = video.range(of: "playerSurface")
    let save = video.range(of: "Button(\"另存一份\"")
    XCTAssertNotNil(byline); XCTAssertNotNil(player); XCTAssertNotNil(save)
    XCTAssertTrue(video.contains(".overlay(alignment: .topTrailing) { videoCornerActions }"))
    XCTAssertTrue(appSource("HistoryContentView.swift").contains("HistoryVideoPlayerCard.bylineText(for: detail.media)"))
    // 转写不再长在视频卡上。它和总结、翻译是同一类动作（把内容交给模型换一份
    // 新文本），三个并排在正文表头；视频卡只管播放和文件。
    XCTAssertFalse(video.contains("transcriptionControl"))
    XCTAssertFalse(video.contains("改进转写"))
    XCTAssertFalse(video.contains("history-video-transcription-improve"))
    XCTAssertTrue(video.contains("media.byteSize > 0"))
    // 作者不再出现在播放卡片的事实行：详情属性区已有「作者」一栏。
    XCTAssertFalse(video.contains("media?.author"))
    XCTAssertTrue(video.contains("media.durationSeconds"))
    XCTAssertTrue(video.contains(".aspectRatio(VideoDisplayGeometry.aspectRatio"))
    XCTAssertTrue(video.contains("naturalSize"))
    XCTAssertTrue(video.contains("preferredTransform"))
    XCTAssertFalse(video.contains(".frame(minHeight: 220, maxHeight: 360)"))
    XCTAssertTrue(video.contains("history-video-geometry-placeholder"))
  }

  func testSourceLayersAreTopLevelReadingTabs() {
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("history-translation-layer-picker"))
    XCTAssertTrue(source.contains("showsTranslationLayerPicker"))
    XCTAssertTrue(source.contains("showsSourceLayerPicker"))
    XCTAssertTrue(source.contains("activeTranslationBody"))
    // 默认对准转写：有转写层时不要先停在配文。
    XCTAssertTrue(source.contains("if available.contains(.transcript) { return .transcript }"))

    // 「配文」「转写」不再是原文下面的二级。看它们和看总结、翻译是同一个动作
    // （换一份读），所以它们是表头上平级的页签，顺序：原文各层 → 总结 → 翻译。
    let tabs = section(
      in: source,
      from: "private var readingTabs: [ReadingTab]",
      to: "private var activeReadingTab"
    )
    XCTAssertTrue(tabs.contains(".map { ReadingTab.source($0) }"), "多层时每层一个页签")
    XCTAssertTrue(tabs.contains("tabs.append(.source(.comments))"), "评论页签排在总结、译文之后")
    XCTAssertTrue(tabs.contains("tabs.append(.source(nil))"), "单层时仍叫「原文」")
    XCTAssertLessThan(
      tabs.range(of: "availableSourceLayers")!.lowerBound,
      tabs.range(of: "contains(.summary)")!.lowerBound,
      "原文各层排在总结、翻译前面"
    )
    XCTAssertFalse(source.contains("private var sourceLayerPicker"), "原文页里不再有第二套层切换")
    XCTAssertFalse(source.contains("history-source-layer-picker"))

    // 页签用文字加下划线，不用分段控件——和右边框起来的动作按钮一眼分得开。
    let strip = section(
      in: source,
      from: "private func readingTabStrip(pinned: Bool) -> some View",
      to: "private var singlePaneTranscriptSnapshot"
    )
    XCTAssertFalse(strip.contains(".pickerStyle(.segmented)"))
    XCTAssertTrue(strip.contains("ForEach(readingTabs)"))
    // 字心和字距也要能点到，页签在辅助功能树里的名字就是屏上那几个字。
    // 切到下一个属性为止：后面的朱批开关仍是 plain，不能算进页签。
    let tabsOnly = section(
      in: source,
      from: "private func readingTabStrip(pinned: Bool) -> some View",
      to: "private var singlePaneTranscriptSnapshot"
    )
    XCTAssertTrue(tabsOnly.contains(".buttonStyle(ReadingTabHitStyle())"))
    XCTAssertFalse(tabsOnly.contains(".buttonStyle(.plain)"), "plain 只按笔画命中")
    XCTAssertEqual(tabsOnly.components(separatedBy: "Button {").count - 1, 1, "每个页签共用同一个按钮，不能给「翻译」单独做一套")
    XCTAssertTrue(tabsOnly.contains(".accessibilityLabel(count.map"))
    XCTAssertTrue(tabsOnly.contains(".accessibilityElement(children: .contain)"))
    XCTAssertTrue(tabsOnly.contains(".backgroundPreferenceValue(ReadingTabBoundsKey.self)"), "下划线要画在页签后面")
    XCTAssertFalse(tabsOnly.contains(".overlayPreferenceValue(ReadingTabBoundsKey.self)"), "盖在上面的下划线会吃掉「翻译」的点击")
    XCTAssertTrue(tabsOnly.contains(".allowsHitTesting(false)"), "下划线那层不能挡住页签")
    let hitStyle = section(in: source, from: "struct ReadingTabHitStyle: PrimitiveButtonStyle", to: "enum LiveSummaryBody")
    XCTAssertTrue(hitStyle.contains("configuration.label"))
    XCTAssertTrue(hitStyle.contains(".contentShape(.interaction, Rectangle())"))
    XCTAssertTrue(hitStyle.contains("configuration.trigger()"))
    // 正文、译文、总结、文案、引用、转写稿都进上面这一个按钮，名字从同一处取。
    let titles = section(in: source, from: "private func readingTabTitle(", to: "private func selectReadingTab")
    XCTAssertTrue(titles.contains("\"正文\""))
    XCTAssertTrue(titles.contains("\"译文\""))
    XCTAssertFalse(titles.contains("\"原文\""))
    XCTAssertFalse(titles.contains("\"翻译\""))
    XCTAssertTrue(titles.contains("\"总结\""))
    XCTAssertTrue(titles.contains("tabTitle"))
    let layers = section(in: source, from: "var tabTitle: String", to: "init?(heading: String)")
    XCTAssertTrue(layers.contains("\"文案\""))
    XCTAssertTrue(layers.contains("\"引用\""))
    XCTAssertFalse(layers.contains("\"配文\""), "页签上不再出现「配文」")
    XCTAssertTrue(layers.contains("\"转写稿\""), "转写层页签叫「转写稿」（2026-10-13 Syc 定）")

    // 译文内部仍按层切换（翻译是整份文档一次翻完的），控件保持轻量。
    let layerPicker = section(
      in: source,
      from: "private func layerPicker(",
      to: "private var readingPanePicker"
    )
    XCTAssertFalse(layerPicker.contains(".pickerStyle(.segmented)"))
    XCTAssertTrue(layerPicker.contains("ForEach(layers)"))
  }

  /// 方向键改选中时，列表会重算每一行。右键菜单不能挂在这一层，
  /// 否则每一行都复制整页并当场建菜单（2026-10-11 夜检）。
  func testArrowSelectionDoesNotRebuildEveryRowMenu() {
    let source = historyContentViewSource()
    let list = section(
      in: source,
      from: "ForEach(section.entries, id: \\.row.taskID)",
      to: "if !model.visibleRelatedRows.isEmpty"
    )
    XCTAssertTrue(list.contains("HistorySelectionRow("))
    XCTAssertTrue(list.contains(".equatable()"))
    XCTAssertFalse(list.contains(".contextMenu"), "菜单不要挂在每次按键都会执行的列表层")
    let row = section(in: source, from: "private struct HistorySelectionRow", to: "struct DeferredMenuContent")
    XCTAssertTrue(row.contains(".contextMenu"))
    XCTAssertTrue(row.contains("static func =="))
    XCTAssertFalse(row.contains("historyContextMenu"), "行本身不要调用整页的菜单方法")
  }

  /// 正文表头：动词归动词、名词归名词。
  ///
  /// 「总结」「翻译」「转写」是动词——点了要跑模型、产出新东西；「配文」「转写」
  /// 「总结」「翻译」页签是名词——点了只是换一份看。以前两者混在同一排、用同一种
  /// 样子，转写还单独躲在视频旁边，怎么摆都别扭。
  func testReadingHeaderSeparatesTabsFromVerbs() {
    let source = historyContentViewSource()
    let header = section(
      in: source,
      from: "@ViewBuilder private func readingHeaderRow(pinned: Bool)",
      to: "private var pinnedReadingHeader"
    )
    XCTAssertTrue(header.contains("readingTabStrip"))
    XCTAssertTrue(header.contains("readingVerbs"))
    XCTAssertLessThan(
      header.range(of: "readingTabStrip")!.lowerBound,
      header.range(of: "readingVerbs")!.lowerBound,
      "左边看，右边做"
    )
    // 转写和总结、翻译并排：同一类动作，同一个地方，同一种样子。
    let verbs = section(in: source, from: "private func readingVerbs(pinned: Bool) -> some View", to: "private func startRun")
    for name in ["transcribeVerb", "runVerb(.summarize)", "runVerb(.translate)", "processButton(pinned: pinned)"] {
      XCTAssertTrue(verbs.contains(name), "missing \(name)")
    }
    // 动作按钮只列还没做的：产物一出现，按钮让位给页签——这就是状态。
    let verb = section(
      in: source,
      from: "@ViewBuilder private func runVerb(_ kind: RunKind)",
      to: "/// 这条记录能不能转写"
    )
    // 2026-10-01：表头只露「下一步」那一个主按钮（没转写 → 转写；没总结 → 生成总结），
    // 翻译只在「处理」里；「处理」里不再重复主按钮那一项。
    XCTAssertTrue(verb.contains("} else if !artifactExists, kind == .summarize, primaryReadingVerb == .summarize {"),
                  "表头只露生成总结这一个主按钮，翻译不再并排")
    let primary = section(in: source, from: "private var primaryReadingVerb: PrimaryReadingVerb?", to: "private func startRun")
    XCTAssertTrue(primary.contains("if transcribeAction != nil, !hasCompletedTranscript { return .transcribe }"))
    XCTAssertTrue(primary.contains("if summaryArtifact == nil, showsRunControls { return .summarize }"))
    XCTAssertTrue(verb.contains(".buttonStyle(.bordered)"), "动作是框起来的按钮，和文字页签区分开")
    // 重做和次要动作收在「处理」面板里，不和主按钮抢位置（2026-09-28 起是带工序印的自绘面板）。
    let more = section(
      in: source,
      from: "private var processStepRows: [ProcessStepRowModel]",
      to: "private func processExtraButton("
    )
    for item in ["重新\\(step.title)", "重新转写（本机）", "校对转写稿", "生成脑图", "存评论…", "换个模型重跑…", "生成记录"] {
      XCTAssertTrue(more.contains(item), "missing \(item)")
    }
    // 2026-10-04：面板列全部工序（顺序同设置里的工序总览），表头的主按钮只是捷径。
    XCTAssertTrue(more.contains("if let action = transcribeAction {"), "转写永远在面板里")
    XCTAssertFalse(more.contains("primary == .summarize { continue }"), "总结永远在面板里")
    // 2026-10-14：翻译这一行一直显示，「看起来已经是输出语言」只改小字；点了照样翻译（含失败后重试）。
    XCTAssertFalse(more.contains("translationNotNeeded, translationArtifact == nil"), "翻译这一行不能再被藏掉")
    XCTAssertTrue(more.contains("ignoreLanguageMatch: kind == .translate"), "点翻译时语言判断只是提示，不能挡住")
    XCTAssertTrue(more.contains("startRun(kind, ignoreLanguageMatch:"), "工序行重试要走带忽略语言匹配的入口")
    XCTAssertTrue(more.contains("if let unfinished { return .failed(unfinished.message) }"), "已有译文时再次失败仍要画成失败")
    XCTAssertFalse(more.contains("if !done, let unfinished"), "不能因为旧译文还在就把失败画成完成")
    XCTAssertTrue(more.contains("ProcessFailureCopy.subtitle(step: ProcessStep.record.title"), "转写失败原因要写在副标题")
    XCTAssertTrue(more.contains("subtitle: failedLine\n          ?? transcriptTidyBlockedReason"), "校对失败原因要写在副标题，压过模型名")
    XCTAssertTrue(more.contains("subtitle: failedLine\n          ?? mindMapUnavailableReason"), "脑图失败原因要写在副标题，压过模型名")
    XCTAssertTrue(more.contains("let done = (kind == .translate ? translationArtifact : summaryArtifact) != nil"), "失败只改这一行的状态，旧译文产物还在")
    // 表头在视频之后、正文之前（顶部留给信息），滚过去以后吸在正文区顶端。
    let surface = section(in: source, from: "private var readingSurface: some View", to: "private var showsReadingSurface")
    XCTAssertTrue(surface.contains("readingHeaderRow(pinned: false)"))
    XCTAssertTrue(source.contains("private var pinnedReadingHeader: some View"))
    XCTAssertTrue(source.contains(".coordinateSpace(name: HistoryDetailView.readingScrollSpace)"))
    XCTAssertFalse(source.contains("private var readingToolsRow"), "旧的顶部工具行已经没有了")
    XCTAssertFalse(source.contains("history-ai-processing-menu\")\n    .popover"), "")
  }

  func testRemotePreviewTranscriptionIsExplicitDirectOnlyAndExposesRecoveryIdentifiers() {
    let preview = appSource("HistoryMediaPlayback.swift")
    // 远程视频卡只保留转写**状态**（流式预览、计时、清理失败）；转写动作在正文表头。
    for identifier in [
      "remote-transcribe-state",
      "remote-transcribe-cleanup-failure", "remote-transcribe-cleanup-retry",
    ] {
      XCTAssertTrue(preview.contains(identifier), "missing \(identifier)")
    }
    XCTAssertFalse(preview.contains("model.requestRemoteTranscription"), "转写动作不再长在视频卡上")
    XCTAssertFalse(preview.contains("TranscriptionTempStore"))
    XCTAssertFalse(preview.contains("fetchResource"))
    XCTAssertFalse(preview.contains("VideoMediaDownloader"))
    XCTAssertFalse(preview.contains("remote-transcribe-partial"), "streaming body belongs in the source pane")

    // 表头上的转写按钮：本地视频和当前远程视频走各自的接口，HLS 明确说不支持。
    let content = appSource("HistoryContentView.swift")
    let action = section(
      in: content,
      from: "private var transcribeAction: TranscribeAction?",
      to: "private var showsRemoteCaptureCard"
    )
    XCTAssertTrue(action.contains("model.requestTranscription()"))
    XCTAssertTrue(action.contains("model.requestRemoteTranscription(descriptor, taskID: taskID)"))
    XCTAssertTrue(action.contains("guard descriptor.kind == .directFile else { return nil }"))
    for identifier in [
      "history-video-transcription-start", "history-video-transcription-retry",
      "history-video-transcription-cancel", "history-video-transcription-hls",
    ] {
      XCTAssertTrue(content.contains(identifier), "missing \(identifier)")
    }
  }

  func testDetailPropertiesMetadataAndPrimaryActionsPrecedeVideoCard() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let byline = detail.range(of: "sourceByline")
    let actions = detail.range(of: "actionToolbar\n")
    let video = detail.range(of: "HistoryVideoPlayerCard(")
    XCTAssertNotNil(byline); XCTAssertNotNil(actions); XCTAssertNotNil(video)
    XCTAssertLessThan(byline!.lowerBound, video!.lowerBound)
    XCTAssertLessThan(actions!.lowerBound, video!.lowerBound)
  }

  func testVideoDisplayGeometryAppliesRotationAndFitsWithoutCropping() {
    let landscape = VideoDisplayGeometry.displaySize(
      naturalSize: CGSize(width: 2_880, height: 2_160),
      preferredTransform: .identity
    )
    XCTAssertEqual(landscape.width, 2_880)
    XCTAssertEqual(landscape.height, 2_160)
    XCTAssertEqual(VideoDisplayGeometry.aspectRatio(displaySize: landscape), 4.0 / 3.0, accuracy: 0.0001)

    let portrait = VideoDisplayGeometry.displaySize(
      naturalSize: CGSize(width: 1_920, height: 1_080),
      preferredTransform: CGAffineTransform(rotationAngle: .pi / 2)
    )
    XCTAssertEqual(portrait.width, 1_080, accuracy: 0.001)
    XCTAssertEqual(portrait.height, 1_920, accuracy: 0.001)
    let fitted = VideoDisplayGeometry.fittedSize(displaySize: portrait, maxWidth: 680, maxHeight: 520)
    XCTAssertLessThanOrEqual(fitted.width, 680)
    XCTAssertEqual(fitted.height, 520, accuracy: 0.001)
    XCTAssertEqual(fitted.width / fitted.height, portrait.width / portrait.height, accuracy: 0.0001)
  }

  func testAudioOnlyMediaResolvesToAPlayableSurfaceInsteadOfWaitingForVideoSize() {
    // B 站的 DASH 把画面与声音拆成两条流，抓取拿到的是声音那条：没有视频轨，
    // 读不出画面尺寸。旧实现在这种情况下直接 return，界面永远停在"正在读取
    // 视频尺寸…"。三种输入都必须落到确定状态。
    XCTAssertEqual(
      VideoDisplayGeometry.surfaceGeometry(videoTrack: nil, hasAudioTrack: true),
      .audioOnly
    )
    XCTAssertEqual(
      VideoDisplayGeometry.surfaceGeometry(videoTrack: nil, hasAudioTrack: false),
      .unavailable
    )
    XCTAssertEqual(
      VideoDisplayGeometry.surfaceGeometry(
        videoTrack: (CGSize(width: 1_920, height: 1_080), .identity),
        hasAudioTrack: true
      ),
      .video(CGSize(width: 1_920, height: 1_080))
    )
    // 尺寸为零的视频轨不是可显示的画面，按有没有声音退化。
    XCTAssertEqual(
      VideoDisplayGeometry.surfaceGeometry(videoTrack: (.zero, .identity), hasAudioTrack: true),
      .audioOnly
    )

    // 只有 `.loading` 才画转圈；其余状态都要给出可播放的音频条。
    let source = historyContentViewSource()
    let surface = section(
      in: source,
      from: "@ViewBuilder private var playerSurface: some View",
      to: "private func loadVideoGeometry"
    )
    XCTAssertTrue(surface.contains("else if surfaceGeometry == .loading"))
    XCTAssertTrue(surface.contains("history-audio-only-player"))
  }

  func testVideoPostsPlayBeforeTranscriptAndWeChatArticlesStayTextFirst() {
    let source = historyContentViewSource()
    let rule = section(
      in: source,
      from: "private var presentsArticleBeforeMedia: Bool",
      to: "private var suppressesEmbeddedMedia"
    )
    // 短视频作品播放器在上；长文（含文中视频标记、微信）正文在前。
    XCTAssertFalse(rule.contains("latestSnapshot.platform == \"x\""))
    XCTAssertTrue(rule.contains("isSubstantiveWeChatArticle"))
    XCTAssertTrue(rule.contains("isLongFormArticleCapture"))
    XCTAssertTrue(rule.contains("isVideoNativeWork"))
  }

  func testSpaceKeyFallbackDoesNotSurrenderToTheSelectedList() {
    let source = historyContentViewSource()
    // NSTableView 是 NSControl 子类，macOS 上 SwiftUI 的 List 底层正是它。
    // 笼统放行 NSControl 会让「抓取完成后列表被选中」这一最常见的状态把空格
    // 让给滚动视图翻页——表现就是闪屏且不播放。
    XCTAssertFalse(source.contains("case is NSControl: return event"))
    XCTAssertTrue(source.contains("case is NSButton, is NSTextField, is NSComboBox,"))
    // 输入中的文本仍旧自己消费空格，否则打字会变成播放/暂停；但空着的搜索框
    // 只是叼着 initialFirstResponder，不该把空格吃掉。
    XCTAssertTrue(source.contains("if text.string.isEmpty { break }"))
    XCTAssertTrue(source.contains("case let text as NSText where text.isEditable:"))

    // 更根上的一道：开窗时就把空搜索框的焦点交还，别让它叼着光标。
    XCTAssertTrue(source.contains("struct ReleaseInitialSearchFocus"))
    XCTAssertTrue(source.contains("ReleaseInitialSearchFocus().allowsHitTesting(false)"))
    let release = section(
      in: source,
      from: "struct ReleaseInitialSearchFocus",
      to: "private struct PlayerSpaceKeyToggle"
    )
    // 只在搜索框确实空着时才交还，不能打断已经输入的搜索词。
    XCTAssertTrue(release.contains("editor.string.isEmpty"))
  }

  func testQualitySwitchRebuildsPlayerViewSoHighResDoesNotStayBlurry() {
    let playback = appSource("HistoryMediaPlayback.swift")
    XCTAssertTrue(playback.contains("struct VideoPlayerDisplayRefresh"))
    XCTAssertTrue(playback.contains("preferredMaximumResolution = .zero"))
    XCTAssertTrue(playback.contains("contentsScale"))
    XCTAssertTrue(playback.contains("drawableSize"))
    XCTAssertTrue(playback.contains("nudgeBounds"))
    XCTAssertTrue(playback.contains("resumeIfNeeded"))
    XCTAssertTrue(playback.contains("不要 `.id(player)`"))
    let surface = section(
      in: playback,
      from: "func linkDigestVideoSurface(player: AVPlayer?)",
      to: "盖在 AVKit 片尾 overlay 上面"
    )
    XCTAssertFalse(
      surface.contains(".id(player.map"),
      "换播放器时拆 AVPlayerView 会把已经播到的进度暂停"
    )
    let preview = section(
      in: playback,
      from: "case .ready, .idle, .preparing:",
      to: "accessibilityIdentifier(\"history-video-remote-player\")"
    )
    XCTAssertTrue(preview.contains("linkDigestVideoSurface(player: playback.player)"))
  }

  func testNativeVideoPlayersEnterCinemaOnDoubleClick() {
    let playback = appSource("HistoryMediaPlayback.swift")
    let cinema = appSource("YouTubeEmbedPlayer.swift")
    XCTAssertTrue(cinema.contains("struct VideoCinemaDoubleClickCatcher"))
    XCTAssertTrue(cinema.contains("event.clickCount == 2"))
    XCTAssertTrue(cinema.contains(".videoCinemaDoubleClick(role: .cinema) { cinema.dismiss() }"))
    let doubleClickCount = playback.components(separatedBy: "videoCinemaDoubleClick").count - 1
    XCTAssertEqual(doubleClickCount, 3, "预览、本机、流媒体三张卡都要能双击放大")
  }

  func testCinemaButtonAlignsToTheVideoEdgeNotTheReadingColumnEdge() {
    // 播放卡片已拆到 HistoryMediaPlayback.swift。
    let source = appSource("HistoryMediaPlayback.swift")
    // 竖屏视频收窄后，按整行右对齐会把「放大」甩到离视频很远的地方。2026-10-04 起按钮叠在
    // 视频自己的框上（右上角、悬停出现）：挂在 VideoPlayer 那条修饰链里、在整行 frame 之前。
    let player = source.range(of: "VideoPlayer(player: player)")
    let overlay = source.range(of: ".overlay(alignment: .topTrailing) { videoCornerActions }")
    let rowFrame = source.range(of: ".accessibilityIdentifier(\"history-video-player\")")
    XCTAssertNotNil(source.range(of: "history-video-cinema"))
    XCTAssertNotNil(player); XCTAssertNotNil(overlay); XCTAssertNotNil(rowFrame)
    if let player, let overlay, let rowFrame {
      XCTAssertLessThan(player.lowerBound, overlay.lowerBound)
      XCTAssertLessThan(overlay.lowerBound, rowFrame.lowerBound)
    }
  }

  func testInlinePlayerWidthFollowsAspectRatioSoPortraitVideoDropsItsBlackBars() {
    // 竖屏 9:16：宽度必须收到视频自身宽度，否则黑底铺满整行就是两条死黑边。
    let portrait = CGSize(width: 1_080, height: 1_920)
    let portraitWidth = VideoDisplayGeometry.inlineMaximumWidth(displaySize: portrait)
    XCTAssertEqual(portraitWidth, VideoDisplayGeometry.inlineMaximumHeight * (1_080.0 / 1_920.0), accuracy: 0.001)
    XCTAssertLessThan(portraitWidth, 400)

    // 横屏算出的宽度远大于阅读区，仍旧先撞阅读区宽度，表现与改动前一致。
    let landscape = CGSize(width: 1_920, height: 1_080)
    XCTAssertGreaterThan(VideoDisplayGeometry.inlineMaximumWidth(displaySize: landscape), 680)

    // 尺寸未知时退回 16:9，不能塌成 0 宽。
    XCTAssertEqual(
      VideoDisplayGeometry.inlineMaximumWidth(displaySize: nil),
      VideoDisplayGeometry.inlineMaximumHeight * (16.0 / 9.0),
      accuracy: 0.001
    )
  }

  func testInlineMediaFramesBoundWidthByRatioInsteadOfFillingTheRow() {
    let source = historyContentViewSource()
    // 弹性 `maxWidth: .infinity` 会把整行占满，比例只作用在内部——这正是
    // 竖屏黑边与竖图右侧空白的成因，播放器 frame 不能再用它。
    XCTAssertFalse(source.contains(".frame(maxWidth: .infinity, maxHeight: 520, alignment: .center)"))
    XCTAssertTrue(source.contains("VideoDisplayGeometry.inlineMaximumWidth(displaySize: videoDisplaySize)"))

    let image = try? String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/ArticleImageViewing.swift"),
      encoding: .utf8
    )
    let imageSource = try! XCTUnwrap(image)
    XCTAssertTrue(imageSource.contains(".aspectRatio(ratio, contentMode: .fit)"))
    XCTAssertFalse(imageSource.contains(".frame(maxHeight: 420, alignment: .leading)"))
  }

  func testTranscriptionConfirmationStatesNoAudioUploadAndUsesSecondExplicitAction() {
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("需要下载 Apple 离线听写模型"))
    XCTAssertTrue(source.contains("Button(\"下载并转写\")"))
    XCTAssertTrue(source.contains("model.confirmModelDownloadAndTranscribe()"))
    // 2026-09-24：文案移到 view model，写明是哪种语言；「不上传」的承诺必须还在。
    XCTAssertTrue(source.contains("Text(model.transcriptionModelDownloadMessage)"))
    let viewModel = (try? String(contentsOf: URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/LinkDigestApp/HistoryViewModel.swift"), encoding: .utf8)) ?? ""
    XCTAssertTrue(viewModel.contains("音频只在这台 Mac 上处理，不会上传"))
    XCTAssertTrue(source.contains("只读模式不能保存转写结果"))
  }

  func testVideoSaveFeedbackDelayBelongsToLatestSaveAndCancelsOnDisappear() {
    let source = historyContentViewSource()
    let video = section(in: source, from: "struct HistoryVideoPlayerCard: View", to: "/// UI state changes")

    XCTAssertTrue(video.contains("@State private var saveFeedbackTask: Task<Void, Never>?"))
    XCTAssertTrue(video.contains("saveFeedbackTask?.cancel()"))
    XCTAssertTrue(video.contains("saveFeedbackTask = Task { @MainActor in"))
    XCTAssertTrue(video.contains("guard !Task.isCancelled else { return }"))
    XCTAssertTrue(video.contains(".onDisappear"))
    XCTAssertTrue(video.contains("saveFeedbackTask = nil"))
  }

  func testLocalMediaExportCopiesMP4AndAtomicallyReplacesExistingDestination() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("HistoryContentViewTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = root.appendingPathComponent("cached.mp4")
    let destination = root.appendingPathComponent("saved.mp4")
    let sourceBytes = Data("local-video".utf8)
    try sourceBytes.write(to: source)
    try Data("older-copy".utf8).write(to: destination)

    XCTAssertTrue(LocalMediaExport.isSupportedLocalFile(source))
    try LocalMediaExport.copyLocalFile(from: source, to: destination)

    XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
    XCTAssertEqual(try Data(contentsOf: destination), sourceBytes)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
      .filter { $0.hasPrefix(".linkdigest-export-") }
    XCTAssertTrue(leftovers.isEmpty)
  }

  func testLocalMediaExportRejectsRemoteAndUnsupportedSources() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("HistoryContentViewTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let unsupported = root.appendingPathComponent("cached.webm")
    try Data("video".utf8).write(to: unsupported)
    let quickTime = root.appendingPathComponent("cached.mov")
    try Data("video".utf8).write(to: quickTime)

    XCTAssertFalse(LocalMediaExport.isSupportedLocalFile(URL(string: "https://example.invalid/video.mp4")!))
    XCTAssertFalse(LocalMediaExport.isSupportedLocalFile(unsupported))
    XCTAssertTrue(LocalMediaExport.isSupportedLocalFile(quickTime))
    XCTAssertThrowsError(
      try LocalMediaExport.copyLocalFile(
        from: quickTime,
        to: root.appendingPathComponent("renamed.mp4")
      )
    )
  }

  func testDetailAndSidebarUseDocumentTitleDisplayNotURLFallback() {
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("CapturedDocumentTitle.display"))
    XCTAssertFalse(source.contains("CapturedDocumentTitle.fallback(for: row.canonicalURL)"))
    XCTAssertFalse(source.contains("CapturedDocumentTitle.fallback(for: sourceURL)"))
  }

  func testHistorySourceLinkPresentationUsesHumanReadablePlatformLabels() {
    XCTAssertEqual(
      HistorySourceLinkPresentation.text("https://x.com/zjp1997720/status/2080660613530038730"),
      "x.com · @zjp1997720 的帖子"
    )
    XCTAssertEqual(
      HistorySourceLinkPresentation.text("https://www.bilibili.com/video/BV1xx411c7mD?spm_id_from=333"),
      "bilibili.com · 视频 BV1xx411c7mD"
    )
  }

  func testHistorySourceLinkPresentationKeepsACompactGenericPathAndSafeFallback() {
    XCTAssertEqual(
      HistorySourceLinkPresentation.text("https://www.example.com/articles/readable-title?utm_source=test"),
      "example.com · /articles/readable-title"
    )
    XCTAssertEqual(
      HistorySourceLinkPresentation.text("https://example.com/this/is/a/very/long/path/that/needs/truncation"),
      "example.com · /this/is/a/very/long/path/that/ne…"
    )
    XCTAssertEqual(HistorySourceLinkPresentation.text("not a url"), "not a url")
    XCTAssertEqual(HistorySourceLinkPresentation.host("https://www.zhenjia.dev/posts/x"), "zhenjia.dev")
    XCTAssertNil(HistorySourceLinkPresentation.host("not a url"))
  }

  func testDetailBindsLatestRunMetadataAndTokenBreakdownWithoutCostEstimate() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let header = section(in: source, from: "private var sourceByline: some View {", to: "private var hasCollapsedRunMetadata")
    let extras = section(in: source, from: "private var collapsedRunMetadata: some View {", to: "private func metadataRow")
    XCTAssertTrue(header.contains("sourceBylineText"), "标题下应是一行 byline，不再单独占「创建时间」表单行")
    XCTAssertFalse(header.contains("title: \"创建时间\""), "创建时间已并入 byline")
    XCTAssertFalse(header.contains("title: \"操作\""), "操作不应再占标题下那一行")
    XCTAssertFalse(header.contains("title: \"Token\""), "Token 总账应进运行详情")
    XCTAssertFalse(header.contains("title: \"视频\""), "视频描述应进运行详情")
    XCTAssertTrue(extras.contains("if let run = newestRun"))
    XCTAssertTrue(extras.contains("historyAction(run.run.kind)"))
    XCTAssertTrue(extras.contains("run.run.model?.trimmedNonEmpty"))
    XCTAssertTrue(extras.contains("historyStatus(run.run.status)"))
    // Token 行改为全文总账（Run + 整理/脑图台账），分项用量在各功能状态行显示。
    XCTAssertTrue(extras.contains("model.taskTokenGrandTotals"))
    XCTAssertTrue(detail.contains("hasCollapsedRunMetadata"))
    XCTAssertFalse(detail.contains("title: \"费用\""), "BYOK prices are not reliable enough to display an estimate")
  }

  func testDetailExposesModelJumpAndTruncationLabel() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(detail.contains("openSettings: () -> Void"))
    XCTAssertTrue(detail.contains("settingsModelButton(providerSettings.activeSummaryModelName)"))
    XCTAssertTrue(detail.contains("usesSeparateTranslationModel"))
    XCTAssertFalse(detail.contains("ReadingProgressBadge"), "阅读百分比长期卡在 0%，已撤掉标签")
    XCTAssertFalse(detail.contains("history-reading-progress"))
    XCTAssertTrue(detail.contains("history-open-model-settings") || detail.contains("openSettings()"))
    XCTAssertTrue(detail.contains("capture-truncated-notice"))
    XCTAssertTrue(detail.contains(".disabled(!translateIsClickable)"))
  }

  func testListIconsUseBuiltInPlatformMapThenLocalFaviconFallbackWithoutRemoteLoading() {
    let source = historyContentViewSource()
    let row = section(in: source, from: "struct HistoryRowView: View", to: "private struct HistoryDetailView: View")
    // 行不再整体观察 ViewModel：favicon 地址由父层算好传值进来。
    XCTAssertTrue(row.contains("let faviconURL: URL?"))
    XCTAssertTrue(source.contains("faviconURL: model.faviconImageURL(for: row)"))
    // 内存缓存命中直接画；未命中先占位、后台读盘。body 里不许同步磁盘 I/O。
    XCTAssertTrue(row.contains("HistoryFaviconImageMemoryCache.cachedImage"))
    XCTAssertTrue(row.contains("HistoryFaviconImageMemoryCache.decodeImage"))
    XCTAssertFalse(row.contains("NSImage(contentsOf:"), "行渲染路径不允许同步读盘解码图标")
    XCTAssertTrue(row.contains("PlatformIconCatalog.image(for: row.host)"))
    XCTAssertTrue(row.contains("PlatformIconCatalog.fallbackInitial(for: row.host)"))
    XCTAssertFalse(
      row.contains("Image(systemName: \"doc.text\")"),
      "Sources without an icon get a deterministic initial mark, not an anonymous document glyph"
    )
    XCTAssertFalse(row.contains("AsyncImage"), "List rendering must not load a remote favicon")
  }

  func testPlatformIconCatalogResolvesDouyinAndOtherPreviouslyUnmappedHosts() {
    // These hosts used to fall through to the network favicon path, which never
    // resolved for Douyin — the row stayed iconless forever.
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "www.douyin.com"), "douyin")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "douyin.com"), "douyin")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "v.douyin.com"), "douyin")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "www.iesdouyin.com"), "douyin")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "www.xiaohongshu.com"), "xiaohongshu")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "m.weibo.cn"), "weibo")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "juejin.cn"), "juejin")
    // Existing mappings keep working through the shared normalizer.
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "zhuanlan.zhihu.com"), "zhihu")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "mp.weixin.qq.com"), "wechat")
    XCTAssertEqual(PlatformIconCatalog.assetName(for: "WWW.X.COM"), "x.com")
    XCTAssertNil(PlatformIconCatalog.assetName(for: "news.ycombinator.com"))
    XCTAssertNil(PlatformIconCatalog.assetName(for: "example.test"))
  }

  func testPlatformNavigationCanUseLocalFaviconBeforeInitialFallback() {
    let source = historyContentViewSource()
    let grid = appSource("PlatformGridView.swift")
    let icon = section(in: source, from: "struct PlatformNavigationIcon: View", to: "private struct HistoryDetailView")
    XCTAssertTrue(grid.contains("faviconURL: item.faviconURL"))
    XCTAssertTrue(grid.contains(".accessibilityHidden(true)"))
    XCTAssertTrue(icon.contains("HistoryFaviconDiskImage"))
    XCTAssertTrue(icon.contains("fallbackBadge"))
    // 2026-09-23：「其他」不再用托盘（托盘是收件箱的图标）。
    XCTAssertTrue(icon.contains("Image(systemName: \"ellipsis.circle\")"))
    XCTAssertTrue(icon.contains(".resizable()"), "杂项图标必须按 16 框缩放，不能被 List 字号撑到 18 后裁切")
    XCTAssertFalse(icon.contains("DesignTokens.IconSize.control"))
  }

  func testMonochromePlatformMarksFollowTheCurrentThemeTextColor() {
    XCTAssertTrue(PlatformIconCatalog.usesTemplateRendering(forAssetName: "x.com"))
    XCTAssertTrue(PlatformIconCatalog.usesTemplateRendering(forAssetName: "github"))
    XCTAssertFalse(PlatformIconCatalog.usesTemplateRendering(forAssetName: "wechat"))
    XCTAssertFalse(PlatformIconCatalog.usesTemplateRendering(forAssetName: "youtube"))
    // 侧栏（2026-09-23 改线框）：细线条 logo 取外形，其余自动描轮廓；深底白标型保留内部标志。
    XCTAssertTrue(PlatformIconCatalog.usesGlyphSilhouette(forAssetName: "bilibili"))
    XCTAssertFalse(PlatformIconCatalog.usesGlyphSilhouette(forAssetName: "wechat"))
    XCTAssertFalse(PlatformIconCatalog.usesGlyphSilhouette(forAssetName: "youtube"))
    XCTAssertTrue(PlatformIconCatalog.keepsInnerMarkInOutline(forAssetName: "youtube"))
    XCTAssertFalse(PlatformIconCatalog.keepsInnerMarkInOutline(forAssetName: "github"))
    let source = historyContentViewSource()
    let icon = section(in: source, from: "struct PlatformNavigationIcon: View", to: "private struct HistoryDetailView")
    XCTAssertTrue(icon.contains("} else if monochrome {"), "侧栏单色模式不能再拿站点 favicon 当平台图标，否则 Substack 一会儿头像一会儿字母")
    XCTAssertTrue(icon.contains("sidebarOutlineImage(forAssetName:"))
    XCTAssertFalse(icon.contains("MonochromeKnockoutIcon"), "侧栏不能再出现实心镂空色块")
  }

  func testUnmappedHostStillGetsAStableNonEmptyMark() {
    XCTAssertEqual(PlatformIconCatalog.fallbackInitial(for: "example.test"), "E")
    XCTAssertEqual(PlatformIconCatalog.fallbackInitial(for: "www.example.test"), "E")
    XCTAssertEqual(PlatformIconCatalog.fallbackInitial(for: "-.-"), "#")
    XCTAssertEqual(
      PlatformIconCatalog.fallbackColor(for: "example.test"),
      PlatformIconCatalog.fallbackColor(for: "www.example.test"),
      "The same source must keep the same colour across launches and spellings"
    )
  }

  /// The bundled asset set, the catalog table and the frozen packaging tuple are
  /// one contract: a mapping without a file ships an iconless row, and a file
  /// outside the tuple makes release verification reject the candidate.
  func testBundledIconAssetsMatchCatalogTableAndPackagingContract() throws {
    let assets = repositoryRoot()
      .appendingPathComponent("apps/desktop/Assets/PlatformIcons", isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(atPath: assets.path)
      .filter { $0.hasSuffix(".svg") }
    let names = Set(files.map { String($0.dropLast(4)) })

    for host in [
      "douyin.com", "xiaohongshu.com", "weibo.com", "toutiao.com", "douban.com",
      "juejin.cn", "x.com", "zhihu.com", "bilibili.com", "github.com",
      "youtube.com", "reddit.com", "medium.com", "mp.weixin.qq.com",
    ] {
      let asset = try XCTUnwrap(PlatformIconCatalog.assetName(for: host), "\(host) has no mapping")
      XCTAssertTrue(names.contains(asset), "\(host) maps to missing asset \(asset).svg")
    }

    let releaseUnit = try String(
      contentsOf: repositoryRoot().appendingPathComponent("scripts/native-host/release_unit.py"),
      encoding: .utf8
    )
    for file in files.sorted() {
      XCTAssertTrue(
        releaseUnit.contains("\"\(file)\""),
        "\(file) is not in PLATFORM_ICON_FILES; release verification would reject the candidate"
      )
    }
  }

  /// What actually matters about a bundled icon: it is sized for the list cell,
  /// it draws something, and it can never reach the network. Whether the mark is
  /// a traced path or the platform's own bitmap embedded as a data URI is an
  /// acquisition detail — pinning `<path>` would have blocked using the real
  /// official artwork, which is the whole point of shipping these locally.
  func testBundledPlatformIconsAreSelfContainedSixteenPointAssets() throws {
    let icons = ["douyin", "xiaohongshu", "weibo", "toutiao", "douban", "juejin"]
    let directory = repositoryRoot().appendingPathComponent("apps/desktop/Assets/PlatformIcons", isDirectory: true)
    for icon in icons {
      let url = directory.appendingPathComponent("\(icon).svg")
      let source = try String(contentsOf: url, encoding: .utf8)
      XCTAssertTrue(source.contains("viewBox=\"0 0 16 16\""), "\(icon) must be a 16×16 asset")
      XCTAssertTrue(
        source.contains("<path") || source.contains("<image"),
        "\(icon) must actually draw something"
      )
      XCTAssertNil(
        source.range(of: #"(href|src)\s*=\s*"\s*(https?:)?//"#, options: .regularExpression),
        "\(icon) must not reference a remote resource — rendering happens offline"
      )
      let byteCount = try Data(contentsOf: url).count
      XCTAssertLessThanOrEqual(byteCount, 32 * 1024, "\(icon) exceeds the 32 KB asset budget")
    }
  }

  private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  func testSummaryAndTranslationOccupySeparateReadingPanes() {
    // 曾经只有 result/source 两格，result 显示哪个由「最近产出文本的运行」决定：
    // 先翻译再总结，译文就被挤掉，库里有内容却没有入口能点回去。
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct TitleHeightPreferenceKey")

    XCTAssertFalse(
      detail.contains("case result"),
      "总结与翻译不能再共用一个结果格，否则后跑的会挤掉先跑的"
    )
    XCTAssertTrue(detail.contains("case summary"))
    XCTAssertTrue(detail.contains("case translation"))

    // 两个格子各自按「自己那类产物存不存在」决定出现与否，而不是共享一个判据。
    // 钉判据本身、不钉那一行怎么写：两格改成常驻后判据被提成了变量，行为没变
    // （谁有产物谁就一定在），写死整行只会假失败。
    XCTAssertTrue(detail.contains("summaryArtifact != nil || liveRunReadingPane == .summary"))
    XCTAssertTrue(detail.contains("translationArtifact != nil || liveRunReadingPane == .translation"))

    // 页签只列已经有的：没跑过翻译就没有「翻译」页签。生成入口是表头右边的动词
    // 按钮；名词和动词分开之后，页签不必再为空态留位置。
    XCTAssertFalse(detail.contains("keepsResultPanes"))

    // 取产物必须按运行类型取，只取全局最新就等于回到老毛病。
    // 翻译还要跳过「停止后留下的半截」，否则半截会盖住上一份完成的译文。
    XCTAssertTrue(detail.contains("artifact(ofKind: .summarize)"))
    XCTAssertTrue(detail.contains("run.run.kind == .translate"))
    XCTAssertTrue(detail.contains("TranslationReadback.choose"))

    // 选中的格子不可用时要退回默认；这个兜底原来只对抖音生效。
    XCTAssertTrue(
      detail.contains("if !availableReadingPanes.contains(readingPane) { return defaultReadingPane }"),
      "切到只总结过的条目时，选中的翻译格会消失，必须退回默认而不是停在空白面板"
    )
  }

  func testReadingPanePickerStaysVisibleWhenOneSideIsEmpty() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct TitleHeightPreferenceKey")
    // 钉条件本身，不钉整行写法：这一行后来加了笔记分支从单行变成多行，
    // 行为没变，而写死整行的断言会因此假失败。
    XCTAssertTrue(
      detail.contains("hasResultBody || hasSourceBody || hasLiveTranscription"),
      "The picker must not disappear just because there is no summary yet"
    )
    // 自己写的东西是例外：只有一份正文时，不该出现只有一个选项的分段控件。
    //
    // 钉的是「按真实可用面板数决定」这个行为,不是判据叫什么名字——
    // 三模块切开后这个判据从 isUserNote 扩成了 isOwnWriting(笔记/稿件/作品
    // 都算),行为完全没变,而钉住变量名的断言会因此假失败。
    XCTAssertTrue(
      detail.contains("return availableReadingPanes.count > 1"),
      "自己写的东西应按真实可用面板数决定，而不是跟着抓取记录的规则走"
    )
    XCTAssertFalse(
      detail.contains("hasResultBody && hasPresentableSourceBody"),
      "isRedundantDouyinBody must no longer be able to hide the picker"
    )
    // 断言「空面板会自我解释」这个不变量，而不是某个具体的实参写法——
    // 结果面板拆成总结/翻译后实参从 .result 变成了 effectiveReadingPane，
    // 行为没变，写死字面量只会假失败。
    XCTAssertTrue(detail.contains("missingPaneNotice(for:"))
    XCTAssertTrue(detail.contains("missingPaneNotice(for: .source)"))
    XCTAssertTrue(detail.contains("latestTranscriptionSnapshot"))
    XCTAssertTrue(detail.contains("availableReadingPanes"))
    XCTAssertTrue(detail.contains("ForEach(availableReadingPanes)"))
    XCTAssertTrue(detail.contains("尚未转写"))
    XCTAssertTrue(detail.contains("点上方的「转写」开始"))
    XCTAssertTrue(detail.contains("history-reading-result-empty"))
    XCTAssertTrue(detail.contains("尚未生成总结"))
    XCTAssertTrue(detail.contains("尚未生成翻译"))
    // 空面板指向表头右边的动词按钮；页签本身只列已经有的东西。
    XCTAssertTrue(detail.contains("点表头右边的「翻译」生成"))
    XCTAssertTrue(detail.contains("这条没存到正文"))
    XCTAssertTrue(detail.contains("readingPane = finished"), "跑完停在这一轮的页签，不用还没刷新的最新产物")
    XCTAssertTrue(
      detail.contains("of: detail.task.id, initial: true"),
      "The first rendered item must also land on a non-empty pane"
    )
  }

  func testLiveModelRunReadsInTheSummaryOrTranslationPane() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct TitleHeightPreferenceKey")

    XCTAssertFalse(detail.contains("生成预览"), "生成中的字不该再单独挂一块预览卡")
    XCTAssertFalse(detail.contains("streamingResultCard"))
    XCTAssertTrue(detail.contains("liveRunReadingBody"))
    // 面板保活：content 不再用 switch 销毁重建，各面板按传入的 pane 参数
    // 渲染并折叠（见 mountedReadingPane）。
    XCTAssertTrue(detail.contains("liveRunReadingPane == pane"))
    XCTAssertTrue(detail.contains("mountedReadingPane(.translation)"))
    XCTAssertTrue(detail.contains("visitedReadingPanes"))
    XCTAssertTrue(detail.contains("engageReadingPane(.summary, started: started)"))
    XCTAssertTrue(detail.contains("engageReadingPane(.translation, started: started)"))
    // 流式正文挪进了文件尾部的 LiveRunReadingBody 叶子视图（观察
    // LiveRunTextModel，拍点只重绘那一块）；标识符与接线改为钉全文。
    XCTAssertTrue(source.contains("model-run-output"))
    XCTAssertTrue(detail.contains("live: appModel.liveRunText"))
  }

  /// 边翻边看的「译文对应」：只列译文里已经出现过的层。
  ///
  /// 原来把原文的层先全列出来，译文标题行落地后、第一个层标题落地前的那段空窗里
  /// 这一行还是单胶囊；层标题一落地又多出一颗，把下方正文整体顶下一格，下一层进来
  /// 再顶一次——每进一层阅读区就跳一下（2026-10-09 Syc 截图里评论区上方反复闪的
  /// 「纸片」正是这一行在挤动）。
  func testLiveTranslationLayerPickerOnlyListsLayersSeenInTranslation() {
    let source = historyContentViewSource()
    XCTAssertTrue(
      source.contains("只列译文里已经出现过的层"),
      "进行中的层切换只列译文里已经出现过的层，避免切换行随每个层标题跳进跳出")
    XCTAssertTrue(
      source.contains("liveTranslationLayers(in: completed)"),
      "层列表要以当前已写完的译文为准，不能拿原文的层先全列出来")
    XCTAssertFalse(
      source.contains("译文里还没出现的层也列着"),
      "把原文层先全列出来的旧写法又回来了")
  }

  /// 行宽只能有一个控制点。
  ///
  /// 原来阅读区卡在 590pt，而它所在的内容列有 680pt 且左对齐——右边固定空出
  /// 58pt，正文实际只有 558pt。那不是留白设计，是两层上限打架的残留，看着像
  /// 卡片右边缺了一块。这类问题不报错，只是常年少了 16% 的可读宽度。
  func testReadingWidthHasASingleConstraint() {
    let source = historyContentViewSource()
    XCTAssertFalse(
      source.contains(".frame(maxWidth: 590, alignment: .leading)"),
      "阅读区的第二层宽度上限回来了，正文又会缩窄并在右侧留下空白")
    XCTAssertFalse(
      source.contains(".frame(maxWidth: 680, alignment: .leading)"),
      "钉死的 680pt 上限应已被字号联动的可读上限取代")
    XCTAssertTrue(
      source.contains("maxWidth: readingContentMaxWidth"),
      "行宽仍要有上限，只是应当唯一——没有上限会让宽屏下的行长到不可读")
  }

  func testLiveTranscriptionRendersOnlyInSourcePaneWithSharedBodyTypography() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    let localVideo = section(in: source, from: "struct HistoryVideoPlayerCard: View", to: "/// UI state changes")
    let remoteVideo = section(in: source, from: "struct CurrentCaptureMediaPreviewCard: View", to: "/// Top-of-detail video card")

    // 转写流式正文挪进了文件尾部的 LiveTranscriptionReadingBody 叶子视图
    // （观察 LiveRunTextModel）；标识符改为钉全文，接线与排版仍钉详情区。
    XCTAssertTrue(source.contains("history-reading-source-live-transcription"))
    XCTAssertTrue(detail.contains("LiveTranscriptionReadingBody("))
    XCTAssertTrue(detail.contains("live: model.liveTranscriptionText"))
    // 正文排版已改为跟随用户偏好；实时转写必须读同一个来源，不能写死回 16.5。
    // readingFont.body() 连字体族一起带上，而不是只借字号（那会丢掉宋体等家族设置）。
    XCTAssertTrue(detail.contains("readingFont.body()"))
    XCTAssertTrue(detail.contains("MarkdownPresentation.bodyLineSpacing"))
    XCTAssertFalse(localVideo.contains("history-video-transcription-text"))
    XCTAssertFalse(remoteVideo.contains("remote-transcribe-partial"))
  }

  func testHistoryListUsesNativeMultiSelectionAndShowsActionPanel() {
    let source = historyContentViewSource()
    XCTAssertTrue(source.contains("List(selection: $model.selectedTaskIDs)"))
    XCTAssertTrue(source.contains("HistoryMultiSelectionPanel("))
    XCTAssertTrue(source.contains("history-multi-selection-panel"))
    XCTAssertTrue(source.contains("Text(\"已选择 \\(model.selectedTaskCount) 项\")"))
    XCTAssertTrue(source.contains("batch-summarize-history"))
    XCTAssertTrue(source.contains("batch-translate-history"))
    XCTAssertTrue(source.contains("delete-selected-history"))
    XCTAssertTrue(source.contains("clear-history-selection"))
    XCTAssertFalse(source.contains("history-multi-selection-placeholder"))
    XCTAssertFalse(source.contains("可从工具栏、右键菜单或 Delete 键批量删除"))
  }

  func testAppBootstrapUsesOneShotLatchBeforeConfiguringHistory() {
    let source = linkDigestAppSource()
    let task = section(in: source, from: ".task {", to: ".defaultSize")
    XCTAssertTrue(source.contains("@State private var didBootstrap = false"))
    XCTAssertTrue(task.contains("guard !didBootstrap else { return }"))
    XCTAssertTrue(task.contains("didBootstrap = true"))
    XCTAssertLessThan(
      try! XCTUnwrap(task.range(of: "didBootstrap = true")).lowerBound,
      try! XCTUnwrap(task.range(of: "historyModel.configure(")).lowerBound
    )
  }

  func testCapturedVideoAutoSaveIsOptInAndReusesExistingIngestPath() {
    let source = linkDigestAppSource()
    let captureSink = section(in: source, from: "captureSink: { value in", to: "self.configurationService")
    XCTAssertTrue(captureSink.contains("mediaStoragePreference.autoSaveCapturedVideo"))
    XCTAssertTrue(captureSink.contains("CurrentCaptureMediaPreview.favoriteMedia(descriptor)"))
    XCTAssertTrue(captureSink.contains("historyModel.autoSaveCapturedMedia("))
    XCTAssertTrue(captureSink.contains("historyModel.ingestCapturedMedia("), "Legacy media keeps its accepted path")
    XCTAssertTrue(captureSink.contains("value.shouldAutomaticallyPersistLegacyMedia"))
  }

  func testLongTitleCanExpandAndResetsWhenSwitchingRecords() {
    let source = historyContentViewSource()
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct TitleHeightPreferenceKey")
    let title = section(in: detail, from: "@ViewBuilder private var titleView", to: "private func engageReadingPane")
    XCTAssertTrue(title.contains(".lineLimit(isTitleExpanded ? nil : 3)"))
    XCTAssertTrue(title.contains("收起标题"))
    XCTAssertTrue(title.contains("展开标题"))
    XCTAssertTrue(title.contains("history-detail-title-expand"))
    XCTAssertFalse(title.contains("ScrollView(.vertical)"))
    let reset = section(in: detail, from: ".onChange(of: detail.task.id", to: "transcriptionDraft =")
    XCTAssertTrue(reset.contains("isTitleExpanded = false"))
    XCTAssertTrue(title.contains(".onSubmit { commitNoteTitle() }"))
  }

  /// 这一版不提供工作台，就是谁都看不到——包括当初自己打开过开关的人。
  ///
  /// 0.2.0 时的语义是「只对新用户关」，于是开发机上工作台一直在，
  /// 连带每天的选题定时也照跑。0.2.1 收紧成版本闸门与用户开关同时成立。
  func testWorkbenchStaysHiddenForUsersWhoEnabledItWhenTheVersionDoesNotOfferIt() {
    XCTAssertFalse(
      ExperimentalFeatures.isWorkbenchVisible(userEnabled: false),
      "没打开过的人任何时候都不该看到")
    XCTAssertEqual(
      ExperimentalFeatures.isWorkbenchVisible(userEnabled: true),
      ExperimentalFeatures.isOfferedToUsers,
      "打开过的人能不能看到，完全由这一版提不提供决定")

    // 四处入口（中间列、侧边栏、详情列、右键「加入工作台」）必须都走这道闸门。
    // 漏掉一处的表现是「侧边栏没有工作台，右键却还能往里加素材」。
    let source = historyContentViewSource()
    let rawFlagUses = source.components(separatedBy: "isWorkbenchUserEnabled").count - 1
    XCTAssertEqual(
      rawFlagUses, 2,
      "原始开关只该出现两次：@AppStorage 声明 + isWorkbenchVisible 里那一次；多出来的是绕过闸门的判断")
    XCTAssertTrue(source.contains("ExperimentalFeatures.isWorkbenchVisible"))
    XCTAssertTrue(source.contains("if isWorkbenchVisible, !unfinished.isEmpty"))
  }

  /// 主题有令牌不等于行里用了它：状态点必须真的分两条路，
  /// 否则高对比主题下仍旧是那两个彩色圆点。
  func testRowStatusIndicatorBranchesOnThemeShapeEncoding() {
    let source = historyContentViewSource()
    let row = section(in: source, from: "struct HistoryRowView: View", to: "private struct HistoryDetailView: View")
    XCTAssertTrue(row.contains("theme.encodesStatusByShape"))
    XCTAssertTrue(row.contains("strokeBorder"), "空心圆是高对比主题下「未总结」的唯一标记")
    XCTAssertTrue(row.contains("theme.success"), "普通主题的已总结状态应使用主题成功色")
    XCTAssertTrue(row.contains("theme.warning"), "普通主题的未总结状态应使用主题警示色")
    XCTAssertFalse(row.contains("Color.green"))
    XCTAssertFalse(row.contains("Color.orange"))
    // 形状和颜色都要求用户看得见；读屏和悬停还得有话可说。
    // 状态走 accessibilityValue 而不是塞进 label：塞进 label 时 VoiceOver 只念
    // 「已总结」，听不出这是一个状态指示器；分开之后念的是「总结状态，已总结」。
    XCTAssertTrue(row.contains("accessibilityValue(isSummarized"))
  }

  func testHistoryRowExposesOneConciseVoiceOverElement() {
    let source = historyContentViewSource()
    let row = section(in: source, from: "struct HistoryRowView: View", to: "private struct HistoryDetailView: View")
    XCTAssertTrue(row.contains(".accessibilityElement(children: .ignore)"))
    XCTAssertTrue(row.contains(".accessibilityLabel(rowAccessibilityLabel)"))
    XCTAssertTrue(row.contains(".accessibilityValue(rowAccessibilityValue)"))
    XCTAssertTrue(row.contains("HistoryPlatformDisplay.name(forHost: row.host)"))
    let value = section(in: row, from: "private var rowAccessibilityValue", to: "var body: some View")
    XCTAssertFalse(value.contains("artifactPreview"), "读屏 value 不应复用可能很长的正文预览")
  }

  func testSidebarUsesProductTitleFromSummaryPreviewWhenPresent() {
    let source = historyContentViewSource()
    let row = section(in: source, from: "struct HistoryRowView: View", to: "private struct HistoryDetailView: View")
    // 图24 式排版：摘要优先，回退作者；发布时间仍来自来源元数据。
    // 列表主标题/副行走 HistoryReadingTitle（可把产物一级标题抬成主标题）。
    XCTAssertTrue(row.contains("HistoryReadingTitle.listPreview("))
    XCTAssertTrue(row.contains("rowPreviewLine"))
    // 一排时间，不是两排：发布时间优先（判断素材新不新鲜看的是它），抓不到
    // 才回落到入库时间。回落时必须带「存于」字样，否则会被读成原文的发布日期。
    XCTAssertTrue(row.contains("HistoryPublishedTimestampFormatter.text(published)"))
    XCTAssertTrue(row.contains("存于 \\(HistoryRelativeTime.text("))
    XCTAssertFalse(row.contains("更新 \\(historyUpdatedDate"), "行里显示发布或入库时间，不显示 updated")
    XCTAssertFalse(row.contains("Text(row.canonicalURL)"))
    XCTAssertFalse(row.contains("latestRunAtMilliseconds ?? row.updatedAtMilliseconds"))
    let detail = section(in: source, from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertTrue(detail.contains("latestSourceSnapshot"))
    // frontmatter 必须取自「抓取来源」，不能取任何派生层。
    //
    // 判据统一在 `LayeredSourceDocument.captionSnapshot`，这里只检查视图确实
    // 走了它、且没有自己另写一份。原来这条断言写死的是
    // `sourceKind != ...localTranscription.rawValue`——那把判据的**写法**钉死了：
    // 派生层后来多出画面字幕一种，判据必须改，而改对了反倒让断言失败。
    XCTAssertTrue(detail.contains("LayeredSourceDocument.captionSnapshot(in: detail.snapshots)"))
    XCTAssertFalse(
      detail.contains("sourceKind != CapturedDocument.Origin.localTranscription.rawValue"),
      "判据不该在视图里重写一份——漏掉新的派生层会静默丢掉 frontmatter"
    )
  }

  func testEffectiveTranscriptionBodyDoesNotReuseSourceFrontmatterBody() throws {
    let source = "---\nauthor: \"来源作者\"\n---\n\n来源正文"
    let transcription = "---\nauthor: \"不应作为属性\"\n---\n\n转写后的正文"
    XCTAssertEqual(MarkdownNoteFrontmatter.parse(source).author, "来源作者")
    XCTAssertEqual(MarkdownNoteFrontmatter.parse(transcription).body.trimmingCharacters(in: .whitespacesAndNewlines), "转写后的正文")
    XCTAssertNotEqual(MarkdownNoteFrontmatter.parse(transcription).body, MarkdownNoteFrontmatter.parse(source).body)

    let layered = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestCore/LayeredSourceDocument.swift"),
      encoding: .utf8
    )
    // 2026-10-16 起按原文备忘（见 `TextDerivationMemo`），解析的仍是这一层自己的正文。
    XCTAssertTrue(layered.contains("bodyMemo.value(for: snapshot.bodyText)"))
    XCTAssertTrue(layered.contains("MarkdownNoteFrontmatter.parse(bodyText).body"))
    let detail = section(in: historyContentViewSource(), from: "private struct HistoryDetailView: View", to: "private struct DataDestinationDisclosureView")
    XCTAssertFalse(detail.contains("source: sourceFrontmatter.body"))
  }

  func testSourcePaneKeepsCaptionAndTranscriptAsSeparateLayers() {
    let detail = section(
      in: historyContentViewSource(),
      from: "private struct HistoryDetailView: View",
      to: "private struct DataDestinationDisclosureView"
    )
    XCTAssertTrue(detail.contains("showsLayeredSource"))
    XCTAssertTrue(detail.contains("hasPresentableCaption"))
    XCTAssertTrue(detail.contains("LayeredSourceDocument.captionHeading"))
    XCTAssertTrue(detail.contains("LayeredSourceDocument.transcriptHeading"))
    XCTAssertTrue(detail.contains("展开全文"))
    XCTAssertTrue(detail.contains("collapsibleSourceSection"))
    XCTAssertFalse(detail.contains("history-reading-retranscribe"))
    XCTAssertTrue(detail.contains("appModel.translate("))
    XCTAssertTrue(detail.contains("historyDetail: detail"))
    XCTAssertTrue(detail.contains("ignoreLanguageMatch: true"))
    XCTAssertFalse(detail.contains("appModel.translate(preferences:"))
  }

  func testHistoryTimestampUsesTimeOnlyTodayAndLocalizedDateTimeEarlier() {
    var calendar = Calendar(identifier: .gregorian)
    let zone = TimeZone(secondsFromGMT: 0)!
    calendar.timeZone = zone
    let locale = Locale(identifier: "en_US")
    let now = Date(timeIntervalSince1970: 1_784_957_400) // 2026-07-18 10:30 UTC
    let today = HistoryTimestampFormatter.text(1_784_957_400_000, now: now, calendar: calendar, locale: locale, timeZone: zone)
    let earlier = HistoryTimestampFormatter.text(1_784_871_000_000, now: now, calendar: calendar, locale: locale, timeZone: zone)
    XCTAssertFalse(today.contains("Jul"))
    XCTAssertTrue(earlier.contains("Jul") || earlier.contains("2026"))
    XCTAssertEqual(HistoryTimestampFormatter.text(nil, now: now, calendar: calendar, locale: locale, timeZone: zone), "—")
  }

  func testEngagementCountsUseUnitsWithoutTruncatingUnknownFormats() {
    XCTAssertEqual(HistoryEngagementCount.compact("338636"), "33.9万")
    XCTAssertEqual(HistoryEngagementCount.compact("225,766,140"), "2.3亿")
    XCTAssertEqual(HistoryEngagementCount.compact("10000"), "1万")
    XCTAssertEqual(HistoryEngagementCount.compact("9080"), "9080")
    XCTAssertEqual(HistoryEngagementCount.compact("1.2M"), "1.2M")
    XCTAssertEqual(HistoryEngagementCount.compact("1.1万"), "1.1万")
  }

  func testCompactListDatesPreserveYearAndUnparsedSourceDates() {
    let calendar = Calendar.autoupdatingCurrent
    let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
    let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
    let earlier = calendar.date(from: DateComponents(year: 2026, month: 8, day: 20, hour: 12))!
    let previousYear = calendar.date(from: DateComponents(year: 2025, month: 8, day: 20, hour: 12))!
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactDate(now, now: now), "今天")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactDate(yesterday, now: now), "昨天")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactDate(earlier, now: now), "8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactDate(previousYear, now: now), "2025年8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("5天前", now: now), "5天前")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2026-08-20 15:21", now: now), "8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2026-08-20", now: now), "8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2026年8月20日 17:54", now: now), "8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2026年9月5日", now: now), "昨天")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2025-08-20 15:21:07", now: now), "2025年8月20日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.compactText("2026-08-20T12:00:00Z", now: now),
                   HistoryPublishedTimestampFormatter.compactText("2026-08-20T12:00:00.000Z", now: now))
    XCTAssertEqual(HistoryPublishedTimestampFormatter.calendarDayLabel("2026-09-04", now: now), "9月4日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.calendarDayLabel("2016-04-07", now: now), "2016年4月7日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.calendarDayLabel("2026-01-07 21:53・北京", now: now), "1月7日")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.location(in: "2026-01-07 21:53・北京"), "北京")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.stableDayLabel("2026-03-15"), "2026年3月15日")
  }

  func testPublishedTimestampFormatterParsesStandardAndFractionalISOWithoutImportFallback() {
    var calendar = Calendar(identifier: .gregorian)
    let zone = TimeZone(secondsFromGMT: 0)!
    calendar.timeZone = zone
    let locale = Locale(identifier: "en_US")
    let standard = HistoryPublishedTimestampFormatter.text("2026-07-20T00:00:00Z", calendar: calendar, locale: locale, timeZone: zone)
    let fractional = HistoryPublishedTimestampFormatter.text("2026-07-20T00:00:00.000Z", calendar: calendar, locale: locale, timeZone: zone)
    XCTAssertTrue(standard.contains("Jul") || standard.contains("2026"))
    XCTAssertEqual(fractional, standard)
    XCTAssertEqual(HistoryPublishedTimestampFormatter.text("5天前", calendar: calendar, locale: locale, timeZone: zone), "5天前")
    XCTAssertEqual(HistoryPublishedTimestampFormatter.text(nil, calendar: calendar, locale: locale, timeZone: zone), "发布时间未获取")
  }


  /// 2026-10-01 主窗口设计走查（13–20、25、26）的源码约束。
  func testMainWindowDesignAuditFixes() {
    let source = historyContentViewSource()
    // 13：空库只留三步卡；中栏一句话；三步卡在时不再有「直接添加公开链接」那块。
    XCTAssertFalse(source.contains("Text(\"直接添加公开链接\")") || source.contains("\"直接添加公开链接\" :"))
    XCTAssertFalse(source.contains("粘贴一条公开链接，或用浏览器扩展保存当前页面后"))
    let emptyDetail = section(in: source, from: "private var emptyCaptureDetail: some View", to: "private var emptyCaptureFallback")
    XCTAssertTrue(emptyDetail.contains("if !isCaptureOnboardingDismissed {"))
    XCTAssertFalse(emptyDetail.contains("manual-link-clipboard"))
    // 14：第 ③ 步按钮名不随状态变成另一句话，前置没完成就灰掉并说明。
    XCTAssertFalse(source.contains("\"先添加链接\""))
    XCTAssertTrue(source.contains("isEnabled: firstSummaryPrerequisitesMet"))
    XCTAssertTrue(source.contains("disabledHelp: \"先完成前两步：添加链接、配置模型\""))
    // 17：示例只读，不写资料库。
    XCTAssertTrue(source.contains("first-capture-sample"))
    let sample = section(in: source, from: "struct SampleReadingPreviewSheet: View", to: "\n}\n")
    XCTAssertFalse(sample.contains("ingest"), "示例不能写进资料库")
    XCTAssertFalse(sample.contains("manualLink"), "示例不能走添加链接")
    // 16：合集空态一句话、允许换行。
    XCTAssertTrue(source.contains("Text(\"点 ＋ 把一组内容按顺序放一起\")"))
    // 18：标签默认收起、「实用工具」默认收起，「自有 / 外部」默认展开，展开状态记在 AppStorage。
    // 「形式」不在侧栏了（2026-10-12（Syc 定）），挪到列头「显示」菜单。
    XCTAssertTrue(source.contains("@AppStorage(\"history.navigation.utilities-expanded\") private var navigationUtilitiesExpanded = false"))
    XCTAssertTrue(source.contains("@AppStorage(\"history.navigation.own-expanded\") private var navigationOwnExpanded = true"))
    XCTAssertTrue(source.contains("@AppStorage(\"history.navigation.external-expanded\") private var navigationExternalExpanded = true"))
    XCTAssertFalse(source.contains("history.navigation.forms-expanded"))
    XCTAssertTrue(source.contains("ListFormFilterMenu(model: model, theme: theme)"))
    // 19：本地文件按归属分到两边，都叫「文件」，再没有混着自有和外部的「本地文件」（2026-10-12（Syc 定））。
    let sources = appSource("OwnershipSourceNavigation.swift")
    XCTAssertTrue(sources.contains("case LocalImportSource.files.rawValue: \"文件\""))
    XCTAssertFalse(source.contains("条外部文件"))
    XCTAssertFalse(source.contains("title: \"自有文件\""))
    // 20：待转写、待校对、未总结、回收站拍平在「实用工具」里，按这个顺序；自动总结开着时「未总结」不占位。
    guard
      let untranscribed = sources.range(of: "history-navigation-untranscribed\""),
      let untidied = sources.range(of: "history-navigation-untidied\""),
      let unsummarized = sources.range(of: "history-navigation-unsummarized\""),
      let trash = sources.range(of: "history-navigation-trash\"")
    else { return XCTFail("实用工具结构变了") }
    XCTAssertLessThan(untranscribed.lowerBound, untidied.lowerBound)
    XCTAssertLessThan(untidied.lowerBound, unsummarized.lowerBound)
    XCTAssertLessThan(unsummarized.lowerBound, trash.lowerBound)
    XCTAssertFalse(source.contains("stepStatusDisclosureRow"), "工序状态的折叠不再套在别的折叠里")
    XCTAssertTrue(sources.contains("if !autoSummarizesNewCaptures || selectedScope == .unsummarized {"))
    XCTAssertTrue(sources.contains("title: \"未总结\""))
    XCTAssertFalse(source.contains("\"待总结\""))
    XCTAssertFalse(sources.contains("\"待总结\""))
    // 25：「+」里不再有两个同步；菜单栏「文件」里有。
    let addMenu = section(in: source, from: "private var addMenu: some View", to: ".accessibilityIdentifier(\"manual-link-add-toolbar\")")
    XCTAssertFalse(addMenu.contains("syncVoiceMemos"))
    XCTAssertFalse(addMenu.contains("syncAppleNotes"))
    let app = appSource("LinkDigestApp.swift")
    XCTAssertTrue(app.contains("Button(\"从语音备忘录同步\") { localImport.syncVoiceMemos() }"))
    XCTAssertTrue(app.contains("Button(\"从备忘录同步\") { localImport.syncAppleNotes() }"))
    // 26：悬停动作叠在行尾日期那一格上，不再浮在整行右侧盖标题。
    let row = appSource("UIReadingHistoryRow.swift")
    XCTAssertTrue(row.contains(".opacity(showsHoverActions ? 0 : 1)\n            .overlay(alignment: .trailing) { hoverActions }"))
    XCTAssertFalse(row.contains(".help(rowHelp(text))\n    .overlay(alignment: .trailing) { hoverActions }"))
    // 15：添加链接弹窗不再写技术词，也不再有扩展名两侧的空格。
    // 2026-10-02：两条抓取路用同一套提取，弹窗说清这一点，区别收进「和浏览器扩展有什么不同？」。
    let chrome = appSource("HistoryWindowChrome.swift")
    XCTAssertFalse(chrome.contains("Text(\"只读取你主动提交的公开 HTML"))
    XCTAssertTrue(chrome.contains("和浏览器扩展用同一套规则提取正文、图片和字幕。"))
    XCTAssertTrue(chrome.contains("Text(\"和浏览器扩展有什么不同？\")"))
  }

  func testPendingCaptureFailureReasonCanWrapInANarrowSidebar() {
    let chrome = appSource("HistoryWindowChrome.swift")
    let row = section(in: chrome, from: "struct PendingCaptureRow: View", to: "struct ReadOnlyHistoryCallout")
    XCTAssertTrue(row.contains(".lineLimit(nil)"), "失败原因不能继承成一行省略")
    XCTAssertTrue(row.contains(".frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)"))
    XCTAssertTrue(row.contains(".fixedSize(horizontal: false, vertical: true)"))
    XCTAssertFalse(row.contains("lineLimit(1)\n            .truncationMode(.tail)"))
  }

  private func appSource(_ fileName: String) -> String {
    let sourceURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/LinkDigestApp/\(fileName)")
    guard let text = try? String(contentsOf: sourceURL, encoding: .utf8) else {
      XCTFail("读不到 \(fileName)")
      return ""
    }
    return text
  }

  /// 历史界面的源码。
  ///
  /// 拆分后返回主文件 + 拆出去的那两个的拼接：这些断言关心的是「实现里有没有
  /// 这段」，不是「它住在哪个文件」。按单文件读会让每次拆分都连带改一批测试，
  /// 而那种改动纯属噪音——真正该守住的行为一点没变。
  /// 阅读区必须把三层都渲染出来。
  ///
  /// Core 的 `LayeredSourceDocument` 决定的是**喂给模型**的正文，阅读区另有
  /// 一套渲染。画面字幕刚上线时只改了前者：字幕落库 40582 字，界面上却一个字
  /// 都看不到，看上去和「没保存」完全一样。
  ///
  /// 两处的层次和顺序必须一致，否则读到的和送去总结/翻译的不是同一份东西。
  func testReadingPaneRendersAllThreeSourceLayersInOrder() {
    let source = historyContentViewSource()
    let pane = section(in: source, from: "private var sourcePaneBody: some View", to: "private func collapsibleSourceSection")
    for heading in ["subtitleHeading", "transcriptHeading"] {
      XCTAssertTrue(
        pane.contains("LayeredSourceDocument.\(heading)"),
        "阅读区漏渲染 \(heading) 这一层——数据会静默不可见"
      )
    }
    // 配文层现在叫「文案」，还拆出「引用」：两页都必须有渲染分支。
    XCTAssertTrue(pane.contains("case .caption:"), "阅读区漏渲染文案这一层——数据会静默不可见")
    XCTAssertTrue(pane.contains("case .quote:"), "阅读区漏渲染引用这一层——数据会静默不可见")
    // 这里**不**比较三个 heading 的先后：`sourcePaneBody` 有多个分支，实时转写
    // 那支里也出现 transcriptHeading，而 `range(of:)` 只找第一次出现，跨分支比
    // 位置得不出任何结论。层次顺序由 `LayeredSourceDocumentTests` 直接对
    // `orderedLayers` 断言，那里才是顺序的真相源。
    //
    // 字幕层要和其它层一样可折叠，否则一份四万字的字幕稿会把整页撑开。
    XCTAssertTrue(
      pane.contains("heading: LayeredSourceDocument.subtitleHeading"),
      "画面字幕应当和其它层一样走 collapsibleSourceSection"
    )

    // 只有字幕、没有听写的记录也必须走分层渲染，否则那一层会被整个藏起来。
    let gate = section(in: source, from: "private var showsLayeredSource: Bool", to: "private var isDouyinCapture")
    XCTAssertTrue(gate.contains("latestSubtitleSnapshot"), "分层判据必须把画面字幕算进去")
  }

  /// 没有配文的记录，字幕层也必须显示。
  ///
  /// 抖音视频帖的 caption 多半只是重复标题，`hasPresentableCaption` 是 false。
  /// 旧判据把配文当成分层的前提，于是「字幕 + 听写都有、但没配文」的记录退回
  /// 单层渲染，只画听写稿——实测一条已读出正确字幕的抖音记录，界面上只看得到
  /// 听错的听写稿，字幕层在库里却一个字都不显示。
  ///
  /// 这里断言的是**不变量**而非写法：判据里必须存在一条不依赖配文的通路，且
  /// 分层分支不能再拿配文的存在与否当分支条件。
  func testSubtitleLayerSurvivesMissingCaption() {
    let source = historyContentViewSource()
    let gate = section(in: source, from: "private var showsLayeredSource: Bool", to: "private var isDouyinCapture")

    // 去掉注释再判断，否则注释里出现的标识符会让断言假绿。
    let gateCode = gate
      .split(separator: "\n")
      .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
      .joined(separator: "\n")

    let bypass = gateCode
      .split(separator: "\n")
      .filter { $0.contains("return true") }
      .joined(separator: "\n")
    XCTAssertFalse(
      bypass.isEmpty,
      "分层判据缺少「不看配文」的通路：没配文的记录会把字幕层整个藏掉"
    )
    XCTAssertTrue(
      bypass.contains("latestSubtitleSnapshot"),
      "那条通路必须由画面字幕触发，否则守不住这个回归"
    )
    XCTAssertFalse(
      bypass.contains("hasPresentableCaption"),
      "这条通路一旦再挂上配文条件，等于回到旧行为"
    )

    // 分层分支自己也不能把配文写进分支条件——那样配文一缺，另外两层全都画不出来。
    let pane = section(in: source, from: "private var sourcePaneBody: some View", to: "private func collapsibleSourceSection")
    XCTAssertFalse(
      pane.contains("showsLayeredSource, let caption"),
      "配文必须是分层分支里可选的一层，不能充当整支的进入条件"
    )
  }

  /// 画面字幕和视频转写不能同时铺在页面上。
  ///
  /// 它们是同一段话的两个版本，纵向叠着意味着要滚过整份字幕才够得着转写稿，
  /// 而没有人会顺着读完一个再读另一个。改成一次只显示一层、用分段控件切换。
  ///
  /// 断言的是**不变量**：分层分支里必须出现按层分发的 switch，且三层各自的
  /// 渲染要互斥；只要有人把它改回顺序罗列（三个 if 并排），这条就红。
  func testSourceLayersAreSwitchedNotStacked() {
    let source = historyContentViewSource()
    let pane = section(
      in: source,
      from: "private var sourcePaneBody: some View",
      to: "private func collapsibleSourceSection"
    )
    // 分层分支的入口
    guard let branch = pane.range(of: "} else if showsLayeredSource {") else {
      return XCTFail("分层分支不见了，这条测试盯错了地方")
    }
    let layered = String(pane[branch.lowerBound...])
    XCTAssertTrue(
      layered.contains("switch activeSourceLayer"),
      "分层分支应当按选中的层分发，而不是把几层顺序铺开"
    )
    XCTAssertFalse(
      layered.contains("sourceLayerPicker"),
      "层切换已经是表头页签，原文页里不再有第二套"
    )
    // 页签本身：三层都要能选到，顺序与文档层次一致（来自 availableSourceLayers）。
    let tabs = section(
      in: source,
      from: "private var readingTabs: [ReadingTab]",
      to: "private var activeReadingTab"
    )
    XCTAssertTrue(tabs.contains("availableSourceLayers"), "可选项应当来自实际存在的层")
    XCTAssertTrue(source.contains("history-reading-tabs"))
  }

  /// 只有一层时不该出现分段控件——没有选择余地的控件只是看起来像有。
  func testSourceLayerPickerHidesWhenOnlyOneLayer() {
    let source = historyContentViewSource()
    let gate = section(
      in: source,
      from: "private var showsSourceLayerPicker: Bool",
      to: "private var showsLayeredSource"
    )
    XCTAssertTrue(
      gate.contains("availableSourceLayers.count > 1"),
      "单层记录不该显示层切换控件"
    )
  }

  /// 翻译页必须和原文页一样按层切换，不能把各层纵向叠着。
  ///
  /// 翻译是整份文档一次翻完的，回来时只剩 `## 配文` 这样的文本。第一版
  /// 忘了把开头的标题行从层数里拿掉，于是控件一次都没出现过，译文照旧
  /// 叠着——不报错，只是功能像没做。这里钉住接线和那个判据。
  func testTranslationLayersAreSwitchedNotStacked() {
    let source = historyContentViewSource()
    let pane = section(
      in: source,
      from: "private func readingPaneBody",
      to: "private var sourcePaneBody"
    )
    XCTAssertTrue(
      pane.contains("showsTranslationLayerPicker"),
      "翻译页应当按层数决定要不要出切换控件"
    )
    XCTAssertTrue(
      pane.contains("translationLayerPicker"),
      "多于一层时要给出切换控件，否则另一层没有入口"
    )
    XCTAssertTrue(
      pane.contains("activeTranslationBody"),
      "分层时只该喂当前这一层，不能把整篇译文平铺上去"
    )

    let picker = section(
      in: source,
      from: "private var translationLayerPicker: some View",
      to: "private func layerPicker"
    )
    XCTAssertTrue(picker.contains("availableTranslationLayers"), "可选项应当来自拆出来的层")
    XCTAssertTrue(picker.contains("history-translation-layer-picker"))

    let available = section(
      in: source,
      from: "private var availableTranslationLayers",
      to: "private var activeTranslationLayer"
    )
    XCTAssertTrue(
      available.contains("translationPreamble"),
      "开头的标题行必须从层数里拿掉，否则控件永远出不来"
    )
    XCTAssertTrue(available.contains("dropFirst()"))
  }

  /// 有切换控件时，层名小标题要去掉；展开/收起只留正文末尾一处。
  func testLayerHeadingIsOmittedWhenThePickerIsVisible() {
    let source = historyContentViewSource()
    let chrome = section(
      in: source,
      from: "private func collapsibleSourceSection",
      to: "private func sourceLayerHeading"
    )
    XCTAssertTrue(
      chrome.contains("let showsHeading = !showsSourceLayerPicker"),
      "有切换控件时不应再渲染一层同名小标题"
    )
    XCTAssertTrue(
      chrome.contains("history-source-expand-inline"),
      "展开入口只在正文末尾"
    )
    XCTAssertTrue(
      chrome.contains("history-source-collapse-inline"),
      "收起也只在正文末尾"
    )
    XCTAssertFalse(
      chrome.contains("history-source-expand\""),
      "顶部重复的展开/收起应已删除"
    )
    XCTAssertTrue(
      chrome.contains("readingScrollKeeper.keepDistanceFromBottom()"),
      "收起时按钮应留在原处，不再滚回该层顶部"
    )
    XCTAssertTrue(
      chrome.contains("sourceSnapshotReader(snapshot, bodyOverride: collapsed ? sourcePreview(body) : layerBody)"),
      "预览和全文必须共用一处正文：分在 if / else 两边会重建文字块，滚动位置被压回页面开头"
    )
  }

  private func historyContentViewSource() -> String {
    [
      "HistoryContentView.swift",
      "CreatorDirectoryViews.swift",
      "CreatorWorkEngagement.swift",
      "CreatorWorkCardLayout.swift",
      "PlatformHistoryGallery.swift",
      "WeChatArticleGallery.swift",
      "XPostGallery.swift",
      "HistoryMediaPlayback.swift",
      "VideoScrollWheelRouting.swift",
      "HistorySourceLinkPresentation.swift",
      "HistoryTimestampFormatters.swift",
      "CapturedSourceBodyPresentation.swift",
      "VideoDisplayGeometry.swift",
      "HistorySessionMediaPresentation.swift",
      "HistoryRowView.swift",
      "HistoryWindowChrome.swift",
    ]
      .map(appSource)
      .joined(separator: "\n\n")
  }

  @MainActor
  private func testWindow() -> NSWindow {
    NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
  }

  @MainActor
  private func testCandidate(
    window: NSWindow,
    bounds: NSRect,
    isVisible: Bool = true,
    visibleRect: NSRect? = nil,
    hasEnclosingScrollView: Bool = true,
    localPoint: NSPoint = .zero
  ) -> VideoScrollWheelAnchorCandidate {
    .init(
      id: UUID(),
      windowID: ObjectIdentifier(window),
      bounds: bounds,
      visibleRect: visibleRect ?? bounds,
      localPoint: localPoint,
      isVisible: isVisible,
      hasEnclosingScrollView: hasEnclosingScrollView
    )
  }

  /// Rebuilds candidates with the cursor expressed in each one's own space,
  /// which is what the production monitor does per anchor.
  private func withLocalPoint(
    _ candidate: VideoScrollWheelAnchorCandidate,
    windowPoint: NSPoint,
    anchorOriginInWindow: NSPoint
  ) -> VideoScrollWheelAnchorCandidate {
    .init(
      id: candidate.id,
      windowID: candidate.windowID,
      bounds: candidate.bounds,
      visibleRect: candidate.visibleRect,
      localPoint: NSPoint(
        x: windowPoint.x - anchorOriginInWindow.x,
        y: windowPoint.y - anchorOriginInWindow.y
      ),
      isVisible: candidate.isVisible,
      hasEnclosingScrollView: candidate.hasEnclosingScrollView
    )
  }

  @MainActor
  private func testSample(
    window: NSWindow,
    point: NSPoint,
    deltaX: CGFloat = 0,
    deltaY: CGFloat,
    phase: NSEvent.Phase,
    momentumPhase: NSEvent.Phase = [],
    candidates: [VideoScrollWheelAnchorCandidate],
    isForwarding: Bool = false
  ) -> VideoScrollWheelRouteSample {
    .init(
      windowID: ObjectIdentifier(window),
      point: point,
      deltaX: deltaX,
      deltaY: deltaY,
      phase: phase,
      momentumPhase: momentumPhase,
      isForwarding: isForwarding,
      candidates: candidates.map { candidate in
        withLocalPoint(candidate, windowPoint: point, anchorOriginInWindow: .zero)
      }
    )
  }

  private func linkDigestAppSource() -> String {
    let desktopDirectory = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let sourceURL = desktopDirectory.appendingPathComponent("Sources/LinkDigestApp/LinkDigestApp.swift")
    do {
      return try String(contentsOf: sourceURL, encoding: .utf8)
    } catch {
      XCTFail("Unable to read LinkDigestApp source: \(error)")
      return ""
    }
  }

  private func mediaDescriptor(
    kind: MediaKind,
    playbackURL: String? = nil,
    expiresAt: String? = nil,
    failureReason: MediaFailureReason? = nil
  ) -> MediaDescriptor {
    MediaDescriptor(
      kind: kind,
      pageURL: "https://example.test/watch",
      canonicalURL: "https://example.test/watch",
      platform: "fixture",
      ephemeralPlaybackURL: playbackURL,
      mimeType: kind == .hls ? "application/vnd.apple.mpegurl" : "video/mp4",
      expiresAt: expiresAt,
      transcriptionCapability: kind == .directFile || kind == .hls ? .supported : .unavailable,
      failureReason: failureReason
    )
  }

  private func desktopPackageSource() -> String {
    let desktopDirectory = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let packageURL = desktopDirectory.appendingPathComponent("Package.swift")
    do {
      return try String(contentsOf: packageURL, encoding: .utf8)
    } catch {
      XCTFail("Unable to read desktop Package.swift: \(error)")
      return ""
    }
  }

  /// 按起止标记切出一段源码。
  ///
  /// HistoryContentView 拆分后，很多切片的**结束锚点**留在了原文件而起始类型搬去
  /// 了新文件。这时候切不到不代表断言该失败——断言关心的是「实现里有没有这段」。
  /// 所以：起点找不到才算结构变了；只是结束锚点没了，就从起点切到文件末尾。
  /// 阅读区工具栏的「小／大」字号快捷键。
  ///
  /// 这个功能之所以成立，全靠它和外观设置页改的是**同一个** @AppStorage 键——两处因此
  /// 自动同步，不需要任何接线。断言守住这个前提，外加：调节走夹取、到边界各自禁用，
  /// 不会把值顶出 ReadingFontSize 的上下限。
  func testReadingToolbarFontSizeControlSharesStorageAndClamps() {
    let history = historyContentViewSource()
    let settings = appSource("ProviderSettingsView.swift")

    XCTAssertTrue(
      history.contains("@AppStorage(ReadingFontSize.storageKey)")
        && settings.contains("@AppStorage(ReadingFontSize.storageKey)"),
      "工具栏和设置滑块必须共用同一个存储键，否则改一处另一处不动，同步就是假的")

    // 2026-09-23 字号控件从顶栏收进阅读区「更多」菜单，入口仍在。
    XCTAssertTrue(
      history.contains(#"accessibilityIdentifier("reading-font-larger")"#)
        && history.contains(#"accessibilityIdentifier("reading-font-smaller")"#),
      "阅读区要有字号快捷控件")

    // 夹取：两端都收在合法区间内，别越过 ReadingFontSize 的上下限。
    XCTAssertTrue(history.contains("max(next, Double(ReadingFontSize.minimum))"))
    XCTAssertTrue(history.contains("Double(ReadingFontSize.maximum))"))

    // 到边界各自禁用：值已经顶在边界还响应点击，是无效反馈。
    XCTAssertTrue(history.contains("readingFontSizeRaw <= Double(ReadingFontSize.minimum)"))
    XCTAssertTrue(history.contains("readingFontSizeRaw >= Double(ReadingFontSize.maximum)"))
  }

  private func section(in source: String, from start: String, to end: String) -> String {
    guard let startRange = source.range(of: start) else {
      XCTFail("找不到起始标记「\(start)」，源码结构已变，这条断言需要同步更新。")
      return ""
    }
    let tail = startRange.upperBound..<source.endIndex
    guard let endRange = source.range(of: end, range: tail) else {
      return String(source[startRange.lowerBound...])
    }
    return String(source[startRange.lowerBound..<endRange.lowerBound])
  }

  func testDetailRemediationKeepsTrashTodayAndReadableMetrics() {
    let source = historyContentViewSource()
    XCTAssertTrue(appSource("OwnershipSourceNavigation.swift").contains("history-navigation-trash"))
    // 「今天」从侧栏移进「添加」菜单（2026-09-23），⌘⇧T 照旧。
    XCTAssertTrue(source.contains("Button(action: openTodayNote) { Label(\"今日笔记"))
    XCTAssertTrue(source.contains("rectangle.compress.vertical"))
    XCTAssertTrue(source.contains("accessibilityLabel(\"打开设置\")"))
    XCTAssertTrue(source.contains("history-unconfigured-model-banner"))
    XCTAssertTrue(source.contains("history-note-tag-bar"))
    // 2026-09-24：笔记输入框仍收在整页最后（摘录之后）；分类（归属 · 素材类型 · 标签）移到标题下。
    let annotations = source.range(of: "ReadingAnchor.module(\"annotations\")")
    // `.typeErased()` 只为断开超长的视图类型（2026-10-16 启动提速），不改位置和样式。
    let noteBarUse = source.range(of: "noteBar.typeErased()\n            .padding(.top, DesignTokens.Space.xl)")
    XCTAssertNotNil(noteBarUse)
    if let annotations, let noteBarUse {
      XCTAssertLessThan(annotations.lowerBound, noteBarUse.lowerBound)
    }
    let classification = source.range(of: "        classificationBar.typeErased()\n")
    let titleUse = source.range(of: "        titleView.typeErased()\n")
    XCTAssertNotNil(classification)
    if let classification, let titleUse, let annotations {
      XCTAssertLessThan(titleUse.lowerBound, classification.lowerBound)
      XCTAssertLessThan(classification.lowerBound, annotations.lowerBound, "分类要在正文之前，不在页尾")
    }
    XCTAssertTrue(source.contains("移到回收站…"))
    // 单层正文不挂「正文」小标题（2026-09-25）：页签上已写着「原文」；导入的图片同样不挂。
    XCTAssertTrue(source.contains("sourceLayer(heading: nil, snapshot: snapshot)"))
    XCTAssertTrue(source.contains("CreatorWorkMetricLayout.visibleSlots(forHost: host)"))
    XCTAssertEqual(DailyNoteTitleFormat.display("2026-09-15"), "9月15日")
    XCTAssertEqual(DailyNoteTitleFormat.display("无标题笔记"), "无标题笔记")
    XCTAssertEqual(DailyNoteTitleFormat.firstLinePreview("第一行\n第二行"), "第一行")
    // 标题取自正文第一行时，预览从下一行起，`#` 去掉、几行并成一行。
    XCTAssertEqual(
      DailyNoteTitleFormat.previewAfterTitle("# 指南\n\n分享一下\n## 插曲\n后来", title: "指南"),
      "分享一下 插曲 后来"
    )
    XCTAssertEqual(DailyNoteTitleFormat.previewAfterTitle("另一句\n正文", title: "我起的标题"), "另一句 正文")
    XCTAssertNil(DailyNoteTitleFormat.previewAfterTitle("# 指南", title: "指南"))
    // 笔记行的预览也只显示字（2026-10-13「回复格式」笔记露出「**多给具体事实…」）：
    // 成对的加粗去掉，被截断后只剩半边的 ** 也去掉；笔记原文不动。
    XCTAssertEqual(
      DailyNoteTitleFormat.previewAfterTitle("## 回复格式\n\n**多给具体事实和过程。** 动笔前先想清对象", title: "回复格式"),
      "多给具体事实和过程。 动笔前先想清对象"
    )
    XCTAssertEqual(
      DailyNoteTitleFormat.previewAfterTitle("## 回复格式\n\n**多给具体事实和过程，少给空概括，被截断后没有收尾", title: "回复格式"),
      "多给具体事实和过程，少给空概括，被截断后没有收尾"
    )
    XCTAssertEqual(DailyNoteTitleFormat.firstLinePreview("**重点：先写结论**\n第二行"), "重点：先写结论")
    XCTAssertEqual(DailyNoteTitleFormat.previewAfterTitle("def f(**kwargs)", title: "代码"), "def f(**kwargs)")
    // 阅读笔记时藏掉和标题框同一句的首行标题，别的标题不动。
    XCTAssertEqual(DailyNoteTitleFormat.strippingLeadingHeading("\n# 指南\n\n正文", matching: "指南"), "正文")
    XCTAssertEqual(DailyNoteTitleFormat.strippingLeadingHeading("## 指南\n正文", matching: "指南"), "正文")
    XCTAssertEqual(DailyNoteTitleFormat.strippingLeadingHeading("# 别的\n正文", matching: "指南"), "# 别的\n正文")
    XCTAssertEqual(DailyNoteTitleFormat.strippingLeadingHeading("指南\n正文", matching: "指南"), "指南\n正文")
  }
}

/// 「模型校对」按钮不能点时，必须说明为什么；已存视频和当前远程视频都要有入口。
///
/// 这个按钮受五个条件约束，而灰掉的按钮在 SwiftUI 里颜色很淡，扫一眼注意不到——
/// 实际收到过「一直没看到这个功能」的反馈，功能却一直都在。
final class TranscriptTidyBlockedReasonTests: XCTestCase {
  func testDisabledButtonAlwaysCarriesAReason() throws {
    // 整理文稿的入口和理由都在正文表头（HistoryContentView）；本地视频和当前远程
    // 视频共用同一份，视频卡上不再各放一套。
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    // 禁用状态与理由必须来自同一个来源，否则两者会各改各的、说法不一致。
    XCTAssertTrue(source.contains("private var transcriptTidyBlockedReason: String? {"))
    // 09-28「处理」改为自绘面板：禁用与理由同出一处。10-04 起理由写在这一项标题下面那行小字里
    //（原来挤在标题括号里，和其它步骤的「模型：…」那行同一个位置）。
    XCTAssertTrue(source.contains("isEnabled: transcriptTidyBlockedReason == nil"))
    XCTAssertTrue(source.contains("ProcessFailureCopy.subtitle(step: ProcessStep.proof.title, reason: $0)"))
    XCTAssertTrue(source.contains("subtitle: failedLine"))
    XCTAssertTrue(source.contains("?? transcriptTidyBlockedReason"))
    // 理由要显示出来，不能只放在悬停提示里——鼠标不停上去就看不到。
    XCTAssertTrue(source.contains("history-transcript-tidy-blocked-reason"))
    XCTAssertTrue(source.contains("transcriptTidyVisibleBlockedReason"))
    // 没有文稿时菜单里根本不出现整理项，不平铺灰掉的「整理文稿」。
    XCTAssertTrue(source.contains("if hasCompletedTranscript {"))

    let playback = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryMediaPlayback.swift"),
      encoding: .utf8
    )
    XCTAssertFalse(playback.contains("requestTranscriptTidy"), "视频卡上不再有整理入口")
    XCTAssertFalse(playback.contains("改进转写"))
  }

  func testCurrentRemoteVideoExposesManualTidyWithoutAutoTriggerOnTranscriptionComplete() throws {
    let playbackSource = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryMediaPlayback.swift"),
      encoding: .utf8
    )
    let remote = section(
      in: playbackSource,
      from: "struct CurrentCaptureMediaPreviewCard: View",
      to: "/// Top-of-detail video card"
    )
    XCTAssertFalse(remote.contains("let autoTidyEnabled: Bool"))
    XCTAssertFalse(remote.contains("requestTranscriptTidy"), "整理入口在正文表头，不在视频卡")
    XCTAssertFalse(
      remote.contains("startTranscriptTidyAuto"),
      "视频卡不应在转写完成时自动校对，应交给设置里的自动管线或用户手动点按钮"
    )
    XCTAssertFalse(
      remote.contains("descriptor.author"),
      "详情头部已有作者行，当前视频卡不能再显示一份可能混入统计的 author"
    )
    XCTAssertTrue(
      remote.contains("if state != .idle || preview?.isEmpty == false || timings != nil || cleanupFailure != nil"),
      "空闲的转写状态不能留下一个会参与外层 spacing 的空 VStack"
    )

    let local = section(
      in: playbackSource,
      from: "struct HistoryVideoPlayerCard: View",
      to: "private struct HistoryStreamingMediaCard: View"
    )
    XCTAssertFalse(
      local.contains("startTranscriptTidyAuto"),
      "本机视频卡也不应在转写完成时自动校对"
    )
    XCTAssertFalse(
      local.contains("media?.author"),
      "已存视频卡同样不能重复显示详情头部已经呈现的作者"
    )

    let playable = section(
      in: remote,
      from: "private func playableContent",
      to: "/// 清晰度切换"
    )
    XCTAssertFalse(playable.contains("remoteTranscriptTidyControl"), "校对入口已并入正文表头")
    XCTAssertFalse(playable.contains("remoteTranscriptionControl"), "转写入口已并入正文表头")

    let contentSource = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(
      contentSource.contains("model.requestTranscriptTidy(taskID: taskID, model: providerSettings.effectiveTidyModelName)"),
      "本机媒体与当前远程媒体共用表头上同一个校对入口、同一个校对模型"
    )
    XCTAssertTrue(
      contentSource.contains("tidy: settings.autoTidyTranscription"),
      "自动校对只应通过新内容自动管线触发，不应在视频卡 onChange 里硬接"
    )
  }

  /// 判断与理由必须由同一个方法推导，不能是两套独立逻辑。
  func testCanTidyIsDerivedFromTheReason() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryViewModel.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(source.contains("transcriptTidyUnavailableReason(taskID: taskID) == nil"))
    XCTAssertTrue(
      source.contains("mindMapUnavailableReason(taskID: taskID) == nil"),
      "生成脑图的判断必须从理由推导，不能再各写一套门禁"
    )
  }

  private func section(in source: String, from start: String, to end: String) -> String {
    guard let startRange = source.range(of: start) else {
      XCTFail("找不到起始标记「\(start)」")
      return ""
    }
    let tail = startRange.upperBound..<source.endIndex
    guard let endRange = source.range(of: end, range: tail) else {
      XCTFail("找不到结束标记「\(end)」")
      return ""
    }
    return String(source[startRange.lowerBound..<endRange.lowerBound])
  }
}

/// 自动校对：设置开着时，任何一次转写完成都接着校对（2026-10-03 起，取代 08-18 的「只走自动管线」）。
final class AutoPipelineTidyHintTests: XCTestCase {
  func testTidyHintSaysManualTranscriptionAlsoGetsProofed() throws {
    let settings = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/ProviderSettingsView.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(settings.contains("手动转写完也会接着校对"))
    XCTAssertFalse(settings.contains("手动转写完成后请点"), "旧说法和现在的行为相反")
  }

  /// 钉住接线：只在根视图挂一处，视频卡片里不挂；自动管线里的条目不重复校对。
  func testAutoTidyContinuesAfterAnyTranscriptionWithoutDoubleRun() throws {
    let playback = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryMediaPlayback.swift"),
      encoding: .utf8
    )
    XCTAssertFalse(playback.contains("guard autoTidyEnabled, oldState.isActive, newState == .completed"))
    XCTAssertFalse(playback.contains("continueWithTidyAfterTranscription"), "卡片换条目、收起时会错过完成那一刻")
    let content = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryContentView.swift"),
      encoding: .utf8
    )
    XCTAssertEqual(content.components(separatedBy: "model.continueWithTidyAfterTranscription(").count - 1, 1)
    XCTAssertTrue(content.contains("guard oldState.isActive, newState == .completed"), "打开已转写的记录不能重复计费")
    let viewModel = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/HistoryViewModel.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(viewModel.contains("if request.tidy, Self.latestTranscriptText(in: storedDetail) != nil"))
    XCTAssertTrue(viewModel.contains("guard autoTidyEnabled, !wasAutomaticQueue, !autoPipelineQueuedTaskIDs.contains(taskID)"))
  }
}

/// 工序行失败时，原因要出现在标题下那行字里。只挂在「再试」的悬停提示上，鼠标不停上去就看不到。
final class ProcessStepFailureVisibilityTests: XCTestCase {
  func testFailedReasonReplacesModelSubtitleAndBlankReasonFallsBack() {
    XCTAssertEqual(
      ProcessStepRow.displayedSubtitle(state: .failed("连接超时"), subtitle: "模型：haiku"),
      "连接超时"
    )
    XCTAssertEqual(
      ProcessStepRow.displayedSubtitle(state: .failed("转写失败"), subtitle: nil),
      "转写失败"
    )
    XCTAssertEqual(
      ProcessStepRow.displayedSubtitle(state: .failed("   "), subtitle: "模型：haiku"),
      "模型：haiku"
    )
    XCTAssertEqual(
      ProcessStepRow.displayedSubtitle(state: .pending, subtitle: "模型：haiku"),
      "模型：haiku"
    )
    XCTAssertNil(ProcessStepRow.displayedSubtitle(state: .done("10-10"), subtitle: nil))
  }

  func testRowDrawsDisplayedSubtitleAsText() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LinkDigestApp/ProcessSteps.swift"),
      encoding: .utf8
    )
    let bodyStart = try XCTUnwrap(source.range(of: "var body: some View"))
    let bodyEnd = try XCTUnwrap(source.range(of: "private var accessibilityState"))
    let body = source[bodyStart.lowerBound..<bodyEnd.lowerBound]
    XCTAssertTrue(body.contains("displayedSubtitle(state: state, subtitle: subtitle)"))
    XCTAssertTrue(body.contains("Text(shown)"), "失败原因要画成正文，不能只留在 .help")
  }
}

@MainActor
final class MenuSavePanelTests: XCTestCase {
  func testSavePanelOpensAfterTheMenuActionReturns() {
    let panel = NSSavePanel()
    let expected = URL(fileURLWithPath: "/tmp/linkdigest-export.txt")
    var ranDuringCall = false
    let original = MenuSavePanel.run
    MenuSavePanel.run = { _ in
      ranDuringCall = true
      return expected
    }
    defer { MenuSavePanel.run = original }
    var received: URL?
    let done = expectation(description: "panel")
    MenuSavePanel.present(panel) { url in
      received = url
      done.fulfill()
    }
    XCTAssertFalse(ranDuringCall, "菜单动作还没返回就不能弹保存框")
    wait(for: [done], timeout: 1)
    XCTAssertEqual(received, expected)
  }
}

@MainActor
final class ReadingTextDeleteCommandTests: XCTestCase {
  override func tearDown() {
    HistoryDeleteCommandRouter.shared.handler = nil
    super.tearDown()
  }

  func testReadOnlyTextSendsEditMenuDeleteToTheTrashConfirmation() {
    let view = SelectableReadingTextView.SelfSizingTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
    view.isEditable = false
    view.string = "只读正文"
    var calls = 0
    HistoryDeleteCommandRouter.shared.handler = { calls += 1 }
    view.delete(nil)
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(view.string, "只读正文")
  }

  func testEditableTextDoesNotTrashTheItem() {
    let view = SelectableReadingTextView.SelfSizingTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
    view.isEditable = true
    view.string = "可写"
    var calls = 0
    HistoryDeleteCommandRouter.shared.handler = { calls += 1 }
    view.delete(nil)
    XCTAssertEqual(calls, 0)
  }

  func testEditMenuDeleteEnablesForASelectionAndStaysACharacterDeleteWhileEditing() {
    // 列表有焦点、或只读正文有焦点：有选中条目就亮，点了进回收站确认。
    XCTAssertTrue(EditMenuDelete.isEnabled(textIsEditable: false, hasSelectionHandler: true))
    XCTAssertTrue(EditMenuDelete.usesTrashConfirmation(textIsEditable: false, hasSelectionHandler: true))
    // 正在改字：菜单可以亮，但删的是字，不是这一条。
    XCTAssertTrue(EditMenuDelete.isEnabled(textIsEditable: true, hasSelectionHandler: true))
    XCTAssertFalse(EditMenuDelete.usesTrashConfirmation(textIsEditable: true, hasSelectionHandler: true))
    // 没选中：保持灰色。
    XCTAssertFalse(EditMenuDelete.isEnabled(textIsEditable: false, hasSelectionHandler: false))
    XCTAssertFalse(EditMenuDelete.usesTrashConfirmation(textIsEditable: false, hasSelectionHandler: false))
    XCTAssertTrue(EditMenuDelete.claims(action: #selector(NSText.delete(_:)), isMainMenuSubmenu: true))
    XCTAssertFalse(EditMenuDelete.claims(action: #selector(NSText.delete(_:)), isMainMenuSubmenu: false))
    XCTAssertFalse(EditMenuDelete.claims(action: #selector(NSText.copy(_:)), isMainMenuSubmenu: true))

    let view = SelectableReadingTextView.SelfSizingTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
    view.isEditable = false
    view.string = "只读正文"
    let item = NSMenuItem(title: "删除", action: #selector(NSText.delete(_:)), keyEquivalent: "")
    HistoryDeleteCommandRouter.shared.handler = {}
    XCTAssertTrue(view.validateUserInterfaceItem(item), "只读正文聚焦、条目已选中时，编辑菜单的删除不能是灰的")
    HistoryDeleteCommandRouter.shared.handler = nil
    XCTAssertFalse(view.validateUserInterfaceItem(item), "没有选中条目时仍然灰掉")
  }

  /// 编辑菜单的删除改由应用委托校验之后，只读正文里选中的字仍要能拷走。
  /// 委托不实现 `copy:`，正文自己的校验也不能把拷贝关掉。
  func testReadOnlySelectionCopyWritesThePasteboardAndCommandCDoesToo() {
    let board = NSPasteboard.general
    let previous = board.string(forType: .string)
    defer {
      board.clearContents()
      if let previous {
        board.setString(previous, forType: .string)
      }
    }

    let view = SelectableReadingTextView.SelfSizingTextView(usingTextLayoutManager: true)
    view.isEditable = false
    view.isSelectable = true
    // TextKit 2 的 copy: 要挂在窗口上才写得进剪贴板，不必让窗口变成按键窗口。
    let window = NSWindow(
      contentRect: NSRect(x: -2400, y: -2400, width: 360, height: 120),
      styleMask: [.titled],
      backing: .buffered,
      defer: false
    )
    defer { window.orderOut(nil) }
    window.contentView?.addSubview(view)
    window.orderFrontRegardless()
    view.frame = window.contentView?.bounds ?? .zero
    view.string = "可复制的正文"
    view.setSelectedRange(NSRange(location: 0, length: 3))

    let copyItem = NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    XCTAssertTrue(view.validateUserInterfaceItem(copyItem), "有选中文字时，正文自己的校验不能把拷贝关掉")

    board.clearContents()
    view.copy(nil)
    XCTAssertEqual(board.string(forType: .string) ?? "", "可复制", "只读正文的 copy: 应写入选中文字")

    // 菜单项的目标一旦是这篇正文，⌘C 走的就是 sendAction → copy:。
    board.clearContents()
    view.setSelectedRange(NSRange(location: 3, length: 2))
    XCTAssertTrue(NSApp.sendAction(#selector(NSText.copy(_:)), to: view, from: copyItem))
    XCTAssertEqual(board.string(forType: .string) ?? "", "的正", "⌘C 送到正文后应写入选中文字")

    let delegate = LinkDigestAppDelegate()
    XCTAssertFalse(delegate.responds(to: #selector(NSText.copy(_:))), "删除的委托不能自己接住 copy:")
    XCTAssertTrue(delegate.responds(to: #selector(NSText.delete(_:))))

    // 正式响应链里委托排在窗口后面。从正文往上找，拷贝必须先落在正文上。
    window.nextResponder = delegate
    var foundCopy: NSResponder?
    var responder: NSResponder? = view
    while let current = responder {
      if current.responds(to: #selector(NSText.copy(_:))) {
        foundCopy = current
        break
      }
      responder = current.nextResponder
    }
    XCTAssertIdentical(foundCopy, view)

    // 没有按键窗口时，系统会来问应用委托。一个什么都不校验的委托，和这个只认删除的委托，
    // 对「拷贝」亮不亮必须一样——不能因为删除的校验把拷贝关掉。
    let menu = NSMenu(title: "编辑")
    menu.addItem(copyItem)
    let previousDelegate = NSApp.delegate
    defer { NSApp.delegate = previousDelegate }

    final class PlainDelegate: NSObject, NSApplicationDelegate {}
    let plainDelegate = PlainDelegate()
    NSApp.delegate = plainDelegate
    copyItem.isEnabled = true
    menu.update()
    let enabledWithoutDeleteValidator = copyItem.isEnabled

    NSApp.delegate = delegate
    copyItem.isEnabled = true
    menu.update()
    // 没有按键窗口时两边都是灰的，和改删除校验之前一样。
    XCTAssertEqual(
      copyItem.isEnabled,
      enabledWithoutDeleteValidator,
      "删除的校验不该单独把编辑 → 拷贝关掉"
    )
  }
}

// MARK: - 侧栏容器夹具

private final class SidebarIdentityMarkerView: NSView {}

private struct SidebarIdentityMarker: NSViewRepresentable {
  func makeNSView(context: Context) -> SidebarIdentityMarkerView { SidebarIdentityMarkerView() }
  func updateNSView(_ nsView: SidebarIdentityMarkerView, context: Context) {}
}

@MainActor
private final class SidebarContainerFixtureState: ObservableObject {
  @Published var fullWidth = false
}

private struct SidebarContainerFixture: View {
  @ObservedObject var state: SidebarContainerFixtureState
  @State private var visibility: NavigationSplitViewVisibility = .all

  var body: some View {
    NavigationSplitView(columnVisibility: $visibility) {
      List { Text("全部"); Text("全部博主") }
        .listStyle(.sidebar)
        .background(SidebarIdentityMarker())
        .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 300)
    } content: {
      Group {
        if state.fullWidth { Color.clear } else { List { Text("列表一"); Text("列表二") } }
      }
      .navigationSplitViewColumnWidth(
        min: state.fullWidth ? 0 : 240, ideal: state.fullWidth ? 0 : 280, max: state.fullWidth ? 0 : 340
      )
    } detail: {
      Group {
        if state.fullWidth {
          ScrollView { Text("卡片墙").frame(maxWidth: .infinity) }
        } else {
          ScrollViewReader { _ in ScrollView { Text("阅读").frame(maxWidth: .infinity) } }
        }
      }
    }
  }
}
