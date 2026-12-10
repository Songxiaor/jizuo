import Combine
import Foundation
import Observation
import LinkDigestMCPKit
import LinkDigestAdapters
import LinkDigestCore

enum HistoryListState: Equatable { case idle, loading, empty, loaded, failed }
enum HistoryDetailState: Equatable { case idle, loading, loaded, failed }
enum TranscriptionUIState: Equatable {
  case idle
  case preparingMedia
  case checkingModel
  case awaitingModelDownload
  case preparingModel
  case extractingAudio
  case transcribing
  case completed
  case cancelled
  case failed(String)

  var isActive: Bool {
    switch self {
    case .preparingMedia, .checkingModel, .awaitingModelDownload, .preparingModel, .extractingAudio, .transcribing: true
    default: false
    }
  }
}
enum ImageTextRecognitionUIState: Equatable {
  case idle
  case recognizing
  case completed
  case cancelled
  case failed(String)
}
enum TranscriptTidyUIState: Equatable {
  case idle
  case running
  case completed
  case cancelled
  case failed(String)

  var isActive: Bool { self == .running }
}
private enum PageResult: Sendable { case success(HistoryPage), failure(StorageErrorCode) }
private enum DetailResult: Sendable { case success(HistoryDetailProjection), failure(StorageErrorCode) }
private enum DeleteResult: Sendable {
  case success(BatchDeleteResult, media: [MediaAsset])
  case failure(StorageErrorCode)
}
private enum ExportResult: Sendable { case success(HistoryExportFile), failure }
private enum TagsResult: Sendable { case success([HistoryTag]), failure }
private enum NavigationCountsResult: Sendable { case success(HistoryNavigationCounts), failure }
private enum CreatorPageResult: Sendable { case success(CreatorPage), failure }
private enum CreatorPinResult: Sendable { case success, pinLimit, failure }
private enum TagMutationResult: Sendable { case success, failure(StorageErrorCode) }
private enum SnapshotEditResult: Sendable { case success, failure(StorageErrorCode) }
private enum PiecesResult: Sendable { case success([PieceSummary]), failure }
private enum BeginTranscriptionPersistenceResult: Sendable {
  case success(TranscriptionAttemptToken)
  case failure(StorageErrorCode)
}
private enum BeginTaskTranscriptionPersistenceResult: Sendable {
  case success(TaskTranscriptionAttemptToken)
  case failure(StorageErrorCode)
}
private enum TranscriptionPersistenceResult: Sendable {
  case applied
  case stale
  case replay
  case failure(StorageErrorCode)
}

/// 批量总结的预检结论：哪些真要发给模型，哪些为什么被跳过。
/// 跳过的三类分开计数，是因为它们在确认弹窗里对用户意味着完全不同的事——
/// 「已有总结」是正常省钱，「没有正文」说明抓取本身就没成，「读不出来」是存储故障。
struct BatchSummaryPlan: Sendable, Equatable {
  struct Item: Sendable, Equatable {
    let taskID: TaskID
    let title: String
    let estimatedInputTokens: Int
  }
  var pending: [Item] = []
  var alreadySummarized = 0
  var withoutContent = 0
  var unreadable = 0

  var estimatedInputTokens: Int { pending.reduce(0) { $0 + $1.estimatedInputTokens } }
  var skippedCount: Int { alreadySummarized + withoutContent + unreadable }
}

/// 单条在批量里的处理结论。也用作事后复核的权威判据：库里落地了 completed 的
/// 总结 Run 才算成功，不看内存里的 `runState`——那是「点了没反应」最容易骗过
/// 自己的地方。
enum BatchSummaryItemState: Sendable {
  case needsSummary(HistoryDetailProjection)
  case alreadySummarized
  case withoutContent
  case unreadable
}

/// 一条新捕获的自动处理配方。队列只活在当前进程；真正产物仍逐步写回本机历史。
/// 闭包显式接收 detail，不能再偷读「此刻选中的那一条」。
private struct AutoPipelineRequest {
  let taskID: TaskID
  /// 这次捕获落下的快照。重抓同一链接时 taskID 不变，必须靠它认「这一批媒体到了没有」。
  let snapshotID: ContentSnapshotID?
  let expectsMedia: Bool
  let transcribe: Bool
  let tidy: Bool
  let summarize: Bool
  let mindMap: Bool
  let tidyModel: String?
  let configurationGeneration: UUID
  let summarizeAction: @MainActor (HistoryDetailProjection) async -> Bool
  let isSummaryBusy: @MainActor () -> Bool
  var readAttempts = 0
}

private struct AutoTitleLocalizationRequest: Sendable {
  let taskID: TaskID
  let outputLanguage: String
  let model: String?
  var readAttempts = 0
}

/// 批量总结的实时进度。`skipped` 指执行期间才发现可跳过的条目（预检之后、
/// 轮到它之前被别的路径总结掉了）。
struct BatchSummaryProgress: Sendable, Equatable {
  var total = 0
  var finished = 0
  var succeeded = 0
  var failed = 0
  var skipped = 0
  var currentTitle = ""
  var isStopping = false
}

/// 批量翻译的预检结论。跳过原因与批量总结分开计数，确认弹窗里各自说明。
struct BatchTranslationPlan: Sendable, Equatable {
  struct Item: Sendable, Equatable {
    let taskID: TaskID
    let title: String
    let estimatedInputTokens: Int
  }
  var pending: [Item] = []
  var alreadyTranslated = 0
  var withoutContent = 0
  var unreadable = 0
  var sameLanguage = 0

  var estimatedInputTokens: Int { pending.reduce(0) { $0 + $1.estimatedInputTokens } }
}

enum BatchTranslationItemState: Sendable {
  case needsTranslation(HistoryDetailProjection)
  case alreadyTranslated
  case withoutContent
  case unreadable
  case sameLanguage
}

typealias BatchTranslationProgress = BatchSummaryProgress

/// 库里有没有落地成功的总结。与自动管线第 4 步同一判据。
private func batchSummaryIsSummarized(_ detail: HistoryDetailProjection) -> Bool {
  detail.runs.contains { $0.run.kind == .summarize && $0.run.status == .completed }
}

private func batchTranslationIsTranslated(_ detail: HistoryDetailProjection) -> Bool {
  detail.runs.contains { $0.run.kind == .translate && $0.run.status == .completed }
}

private func batchSummaryTitle(for detail: HistoryDetailProjection) -> String {
  let title = detail.snapshots.last?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
  if let title, !title.isEmpty { return title }
  return detail.task.canonicalURL
}

/// 粗估这次要发出去的输入 token：CJK 按 1 字 1 token，其余按 4 字符 1 token。
///
/// 只用于在确认之前给出**量级**，不是账单：真实用量以每条详情里的台账为准，
/// 而且这里不含模型返回部分，也不含 prompt 模板。宁可让弹窗里的数字偏小也
/// 不假装精确——文案必须写明是粗估。
private func batchSummaryEstimatedTokens(in text: String) -> Int {
  var cjk = 0
  var other = 0
  for scalar in text.unicodeScalars {
    switch scalar.value {
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
      cjk += 1
    default:
      other += 1
    }
  }
  return cjk + other / 4
}

/// The one serial, non-MainActor boundary for all synchronous repository work.
/// SwiftUI state remains on MainActor while SQLite never executes there.
private actor HistoryRepositoryWorker {
  func delete(_ history: HistoryApplicationService, taskIDs: Set<TaskID>) -> DeleteResult {
    do {
      // 必须收集每个任务名下的**全部**媒体资产。
      //
      // `mediaAsset(taskID:)` 是 `ORDER BY created_at_ms DESC LIMIT 1`，只给最新
      // 一条。而 media_assets 的唯一键是 (task_id, content_sha256)，同一任务可以
      // 有多行：重抓后字节不同、B 站合流成功与失败产出不同 sha。只删最新那条，
      // 其余文件的 DB 行随 CASCADE 消失、磁盘文件却留了下来，成为再也没人能发现
      // 的孤儿——没有任何清扫器会扫它们。
      let media = taskIDs.flatMap { taskID in
        (try? history.mediaAssets(taskID: taskID)) ?? []
      }
      return .success(try history.deleteTasks(taskIDs: taskIDs), media: media)
    }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func moveToTrash(_ history: HistoryApplicationService, taskIDs: Set<TaskID>) -> DeleteResult {
    do {
      return Self.trashOutcome(changed: try history.moveToTrash(taskIDs: taskIDs), requested: taskIDs)
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func restoreFromTrash(_ history: HistoryApplicationService, taskIDs: Set<TaskID>) -> DeleteResult {
    do {
      return Self.trashOutcome(changed: try history.restoreFromTrash(taskIDs: taskIDs), requested: taskIDs)
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  /// 把「请求集」和「真的改动集」分开记账。
  ///
  /// 请求集不等于完成集：已经在回收站里的、或已被 30 天清理掉的 id 改不动任何行。
  /// 以前这里把请求集原样当成功返回（`failedTaskIDs: []` 是写死的），表现是
  /// 「行从界面消失了、侧边栏计数没变、切走再回来它又在那儿」。
  private static func trashOutcome(changed: [TaskID], requested: Set<TaskID>) -> DeleteResult {
    let ordered = requested.sorted { $0.rawValue < $1.rawValue }
    let done = Set(changed)
    return .success(
      .init(
        requestedTaskIDs: ordered,
        deletedTaskIDs: ordered.filter { done.contains($0) },
        failedTaskIDs: ordered.filter { !done.contains($0) }
      ),
      media: []
    )
  }

  func purgeTrash(
    _ history: HistoryApplicationService, olderThanDays: Int, doubtStore: TranscriptDoubtStore? = nil
  ) -> (Int?, StorageErrorCode?) {
    do {
      let purged = try history.purgeTrash(olderThanDays: olderThanDays)
      // 回收站里清掉的记录，存疑清单里也不该再留着它们的原文片段。
      if purged > 0 { _ = doubtStore?.prune(using: history) }
      return (purged, nil)
    }
    catch { return (nil, HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func export(_ history: HistoryApplicationService, taskID: TaskID, format: HistoryExportFormat) -> ExportResult {
    do { return .success(try HistoryExportRenderer.render(history.exportProjection(taskID: taskID), as: format)) }
    catch { return .failure }
  }

  func tags(_ history: HistoryApplicationService) -> TagsResult {
    do { return .success(try history.allTags()) }
    catch { return .failure }
  }

  func navigationCounts(_ history: HistoryApplicationService) -> NavigationCountsResult {
    do { return .success(try history.navigationCounts()) }
    catch { return .failure }
  }

  /// 「待转写」里的全部条目，不止界面已经载入的那一页；按列表顺序（新存的在前）。
  /// 上次转写失败的跳过：多半没有中文人声，再排一遍也是白跑。
  func untranscribedBacklog(_ history: HistoryApplicationService) -> [(taskID: TaskID, name: String)]? {
    let filter = HistoryListFilter(scope: .untranscribed, ordersBySavedTime: true)
    var items: [(taskID: TaskID, name: String)] = []
    var cursor: HistoryPageCursor?
    repeat {
      guard let page = try? history.historyPage(limit: 200, after: cursor, filter: filter) else { return nil }
      items += page.rows.filter { $0.transcriptionFailed != true }.map { row in
        let title = row.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (row.taskID, title.isEmpty ? row.sourceLabel : title)
      }
      cursor = page.nextCursor
    } while cursor != nil
    return items
  }

  /// 合集的读写（2026-09-29）走同一条串行边界，不在主线程碰 SQLite。
  func collectionOperation<T: Sendable>(
    _ history: HistoryApplicationService,
    _ body: @Sendable (any CollectionStoring) throws -> T
  ) -> Result<T, Error> {
    do { return .success(try body(history.requireCollectionStore())) }
    catch { return .failure(error) }
  }

  func creatorPage(
    _ history: HistoryApplicationService,
    cursor: CreatorPageCursor?,
    searchText: String,
    loadsAllPages: Bool = false
  ) -> CreatorPageResult {
    // 「按最近保存」要在客户端一次拿全再排，单页放大到仓储的上限（200）。
    let limit = loadsAllPages ? 200 : 50
    do { return .success(try history.creatorPage(limit: limit, after: cursor, searchText: searchText)) }
    catch { return .failure }
  }

  func creator(_ history: HistoryApplicationService, id: CreatorID) -> CreatorSummary? {
    try? history.creator(id: id)
  }

  /// 重新定位原文件后写回新书签。
  func attachRelocatedMedia(_ history: HistoryApplicationService, asset: MediaAsset) -> Bool {
    (try? history.attachMedia(.init(asset: asset))) != nil
  }

  func mediaAsset(_ history: HistoryApplicationService, taskID: TaskID) -> MediaAsset? {
    try? history.mediaAsset(taskID: taskID)
  }

  func setCreatorPinned(
    _ history: HistoryApplicationService,
    creatorID: CreatorID,
    pinned: Bool
  ) -> CreatorPinResult {
    do {
      try history.setCreatorPinned(creatorID: creatorID, pinned: pinned)
      return .success
    } catch RepositoryFailure.invalidInput {
      return .pinLimit
    } catch {
      return .failure
    }
  }

  func deleteCreator(_ history: HistoryApplicationService, creatorID: CreatorID) -> Bool {
    do {
      try history.deleteCreator(creatorID: creatorID)
      return true
    } catch RepositoryFailure.notFound {
      // 已经不在了，对用户来说就是删成功。
      return true
    } catch {
      return false
    }
  }

  func addTag(_ history: HistoryApplicationService, rawName: String, taskID: TaskID) -> TagMutationResult {
    do { _ = try history.addTags([rawName], to: taskID); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func removeTag(_ history: HistoryApplicationService, normalizedName: String, taskID: TaskID) -> TagMutationResult {
    do { try history.removeTag(normalizedName: normalizedName, from: taskID); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func renameTag(_ history: HistoryApplicationService, normalizedName: String, to rawName: String) -> TagMutationResult {
    do { _ = try history.renameTag(normalizedName: normalizedName, to: rawName); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func mergeTags(_ history: HistoryApplicationService, sources: [String], into rawTarget: String) -> TagMutationResult {
    do { _ = try history.mergeTags(sources, into: rawTarget); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func deleteTagEverywhere(_ history: HistoryApplicationService, normalizedName: String) -> TagMutationResult {
    do { _ = try history.deleteTagEverywhere(normalizedName: normalizedName); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func setFavorite(_ history: HistoryApplicationService, isFavorite: Bool, taskID: TaskID) -> TagMutationResult {
    do { try history.setFavorite(isFavorite, for: taskID); return .success }
    catch { return .failure(HistoryViewModel.storageCode(for: error, context: .write)) }
  }

  func updateSnapshotBodyText(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    bodyText: String,
    updatedAtMilliseconds: Int64
  ) -> SnapshotEditResult {
    do {
      try history.updateSnapshotBodyText(
        taskID: taskID,
        snapshotID: snapshotID,
        bodyText: bodyText,
        updatedAtMilliseconds: updatedAtMilliseconds
      )
      return .success
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  /// 保存正文后顺带的「创作修订」记录（工作台）。
  ///
  /// 修订不是每次保存都值得记：随手改错字和真正的一版修订之间没有分界
  /// 可言，存进去只会稀释真正有信号的那些配对。
  ///
  /// 这条路每保存一次就走一遍，所以三次查询都必须是定点的：按 note task
  /// 找创作、取最后一条起草、取最后一条修订。它们跟保存同在这个 worker
  /// 的串行线上，主线程不再为此碰 SQLite。
  func recordPieceRevisionIfNeeded(
    _ history: HistoryApplicationService,
    noteTaskID: TaskID,
    bodyText: String,
    nowMilliseconds: Int64
  ) {
    guard let piece = try? history.piece(noteTaskID: noteTaskID),
          let lastDraft = try? history.lastPieceEvent(of: piece.id, kind: .drafted)
    else { return }
    let trimmed = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    // 和 AI 那版一字不差就不记：那是「没改」，不是一次修订。
    guard !trimmed.isEmpty, trimmed != lastDraft.detail else { return }
    // 同一版反复保存（自动保存每秒都可能触发）只保留最后一条，
    // 否则一次写作会灌进几十条几乎相同的记录。
    if let lastRevision = try? history.lastPieceEvent(of: piece.id, kind: .revised),
       lastRevision.detail == trimmed { return }
    try? history.recordPieceEvent(.init(
      pieceID: piece.id, kind: .revised, detail: trimmed,
      createdAtMilliseconds: nowMilliseconds
    ))
  }

  // MARK: - 工作台读写
  //
  // 下面这批以前都在 @MainActor 上同步进 SQLite。单次都不慢，但它们出现在
  // 启动、进工作台、每次起草/保存的路上，叠起来就是主线程卡顿的来源。

  func pieces(_ history: HistoryApplicationService) -> PiecesResult {
    do { return .success(try history.pieces()) }
    catch { return .failure }
  }

  func selectedPiece(
    _ history: HistoryApplicationService,
    id: PieceID
  ) -> (piece: PieceSummary?, materials: [PieceMaterial]) {
    (try? history.piece(id: id), (try? history.materials(of: id)) ?? [])
  }

  func hitPredictions(_ history: HistoryApplicationService) -> [HitPrediction] {
    (try? history.hitPredictions()) ?? []
  }

  func writingMethods(_ history: HistoryApplicationService) -> [WritingMethod] {
    (try? history.writingMethods()) ?? []
  }

  func draftRevisionPairs(_ history: HistoryApplicationService) -> [DraftRevisionPair] {
    (try? history.draftRevisionPairs()) ?? []
  }

  func recentTopicCandidates(_ history: HistoryApplicationService) -> [TopicCandidate] {
    (try? history.recentTopicCandidates()) ?? []
  }

  /// 出选题的素材整批在这里取齐：召回加逐条 detail 正文一次做完，
  /// 而不是主线程和仓库之间往返 N 次。
  func collectTopicMaterials(
    _ history: HistoryApplicationService,
    lanes: [TopicRecall.Lane],
    now: Int64
  ) -> (materials: [TopicPrompt.Material], taskIDs: [TaskID]) {
    var materials: [TopicPrompt.Material] = []
    var taskIDs: [TaskID] = []
    for lane in lanes {
      for recalled in (try? history.recallMaterials(lane: lane, now: now)) ?? [] {
        guard recalled.isAvailable, !taskIDs.contains(recalled.id) else { continue }
        // 摘录取配文层，不取 `snapshots.last`。
        //
        // last 是最新的派生层：有听写稿就是听写稿，有画面字幕就是字幕稿。摘录
        // 会被截断到很短，截出来的那点开头远不如配文能说明这条讲的是什么。
        guard let detail = try? history.detail(taskID: recalled.id),
              let snapshot = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)
                ?? detail.snapshots.last else { continue }
        taskIDs.append(recalled.id)
        materials.append(.init(
          index: materials.count + 1,
          title: recalled.title,
          lane: lane.name,
          excerpt: MarkdownNoteFrontmatter.parse(snapshot.bodyText).body
        ))
      }
    }
    return (materials, taskIDs)
  }

  /// 起草的输入同理：创作本体加素材循环读全部在这里完成。
  func draftInputs(
    _ history: HistoryApplicationService,
    pieceID: PieceID
  ) -> (piece: PieceSummary, materials: [DraftPrompt.Material])? {
    guard let piece = try? history.piece(id: pieceID) else { return nil }
    let materials: [DraftPrompt.Material] = ((try? history.materials(of: pieceID)) ?? [])
      .filter(\.isAvailable)
      .compactMap { material in
        // 同上：摘录取配文层。
        guard let detail = try? history.detail(taskID: material.id),
              let snapshot = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)
                ?? detail.snapshots.last else { return nil }
        return .init(
          title: material.title,
          source: HistoryPlatformDisplay.name(forHost: material.host),
          body: MarkdownNoteFrontmatter.parse(snapshot.bodyText).body
        )
      }
    return (piece, materials)
  }

  /// 删除后的共享媒体引用检查：按 content hash 回答「库里还有没有别的行引用它」。
  /// 查询失败的哈希不出现在结果里——不确定的引用永远不能换成删除许可。
  func mediaReferenceStates(
    _ history: HistoryApplicationService,
    contentSHA256s: [String]
  ) -> [String: Bool] {
    var states: [String: Bool] = [:]
    for hash in contentSHA256s {
      if let referenced = try? history.isMediaContentReferenced(contentSHA256: hash) {
        states[hash] = referenced
      }
    }
    return states
  }

  /// 「加素材」整套写入：挂素材、取标题、记事件，一次进来做完。
  func addPieceMaterial(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    pieceID: PieceID,
    nowMilliseconds: Int64
  ) -> Bool {
    do {
      try history.addMaterial(taskID: taskID, to: pieceID, addedAtMilliseconds: nowMilliseconds)
      let title = (try? history.detail(taskID: taskID))?.snapshots.last?.title ?? ""
      try? history.recordPieceEvent(.init(
        pieceID: pieceID, kind: .materialAdded, detail: title,
        createdAtMilliseconds: nowMilliseconds
      ))
      return true
    } catch { return false }
  }

  /// 媒体挂接走这里抛错：调用方的失败分类（回滚已落盘文件、fail-open 保留
  /// 文字抓取）依赖原始错误类型，不做 result 化。
  func attachMedia(_ history: HistoryApplicationService, asset: MediaAsset) throws {
    try history.attachMedia(.init(asset: asset))
  }

  func latestMediaAsset(_ history: HistoryApplicationService, taskID: TaskID) throws -> MediaAsset? {
    try history.mediaAsset(taskID: taskID)
  }

  func beginTranscription(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    mediaID: String
  ) -> BeginTranscriptionPersistenceResult {
    do {
      return .success(try history.beginMediaTranscription(taskID: taskID, mediaID: mediaID))
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func beginTaskTranscription(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    createdAtMilliseconds: Int64
  ) -> BeginTaskTranscriptionPersistenceResult {
    do {
      return .success(try history.beginTaskTranscription(
        taskID: taskID,
        createdAtMilliseconds: createdAtMilliseconds
      ))
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func updateTranscriptionStatus(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TranscriptionAttemptToken,
    status: TranscriptionStatusMutation
  ) -> TranscriptionPersistenceResult {
    do {
      switch try history.updateMediaTranscriptionStatus(taskID: taskID, attempt: attempt, status: status) {
      case .applied: return .applied
      case .stale: return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func updateTaskTranscriptionStatus(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TaskTranscriptionAttemptToken,
    status: TaskTranscriptionStatusMutation,
    updatedAtMilliseconds: Int64
  ) -> TranscriptionPersistenceResult {
    do {
      switch try history.updateTaskTranscriptionStatus(
        taskID: taskID,
        attempt: attempt,
        status: status,
        updatedAtMilliseconds: updatedAtMilliseconds
      ) {
      case .applied: return .applied
      case .stale: return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func saveTranscription(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TranscriptionAttemptToken,
    detail: HistoryDetailProjection,
    text: String,
    localeIdentifier: String,
    receivedAtMilliseconds: Int64
  ) -> TranscriptionPersistenceResult {
    let timestamp = ISO8601DateFormatter().string(
      from: Date(timeIntervalSince1970: Double(receivedAtMilliseconds) / 1_000)
    )
    let latest = detail.snapshots.last
    let document = CapturedDocument(
      createdAt: timestamp,
      origin: .localTranscription,
      url: detail.task.canonicalURL,
      title: latest?.title,
      platform: detail.media?.platform ?? latest?.platform ?? "local_video",
      method: "speech_analyzer_local",
      text: text,
      completeness: "complete",
      capturedAt: timestamp,
      sourceLabel: "本机视频转写"
    )
    do {
      let result = try history.completeMediaTranscription(.init(
        taskID: taskID, attempt: attempt, document: document,
        evidence: .appleSpeechAnalyzer(
          localeIdentifier: localeIdentifier,
          language: CapturedContentLanguage.speechLanguageCode(forLocaleIdentifier: localeIdentifier),
          completedAtMilliseconds: receivedAtMilliseconds
        ),
        receivedAtMilliseconds: receivedAtMilliseconds
      ))
      switch result {
      case let .accepted(accepted):
        guard accepted.taskID == taskID else { throw RepositoryFailure.invalidInput }
        return .applied
      case let .replay(replayed):
        guard replayed.taskID == taskID else { throw RepositoryFailure.invalidInput }
        return .replay
      case .stale:
        return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func saveTaskTranscription(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TaskTranscriptionAttemptToken,
    detail: HistoryDetailProjection,
    text: String,
    platform: String,
    localeIdentifier: String,
    receivedAtMilliseconds: Int64
  ) -> TranscriptionPersistenceResult {
    let timestamp = ISO8601DateFormatter().string(
      from: Date(timeIntervalSince1970: Double(receivedAtMilliseconds) / 1_000)
    )
    let document = CapturedDocument(
      createdAt: timestamp,
      origin: .localTranscription,
      url: detail.task.canonicalURL,
      title: detail.snapshots.last?.title,
      platform: platform,
      method: "speech_analyzer_local",
      text: text,
      completeness: "complete",
      capturedAt: timestamp,
      sourceLabel: "本机视频转写"
    )
    do {
      switch try history.completeTaskTranscription(.init(
        taskID: taskID,
        attempt: attempt,
        document: document,
        evidence: .appleSpeechAnalyzer(
          localeIdentifier: localeIdentifier,
          language: CapturedContentLanguage.speechLanguageCode(forLocaleIdentifier: localeIdentifier),
          completedAtMilliseconds: receivedAtMilliseconds
        ),
        receivedAtMilliseconds: receivedAtMilliseconds
      )) {
      case let .accepted(value):
        guard value.taskID == taskID else { throw RepositoryFailure.invalidInput }
        return .applied
      case let .replay(value):
        guard value.taskID == taskID else { throw RepositoryFailure.invalidInput }
        return .replay
      case .stale:
        return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  func saveOnlineTaskTranscription(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TaskTranscriptionAttemptToken,
    detail: HistoryDetailProjection,
    text: String,
    platform: String,
    provider: String,
    model: String,
    receivedAtMilliseconds: Int64
  ) -> TranscriptionPersistenceResult {
    let timestamp = ISO8601DateFormatter().string(
      from: Date(timeIntervalSince1970: Double(receivedAtMilliseconds) / 1_000)
    )
    let document = CapturedDocument(
      createdAt: timestamp,
      origin: .localTranscription,
      url: detail.task.canonicalURL,
      title: detail.snapshots.last?.title,
      platform: platform,
      method: "openai_compatible_audio_transcriptions",
      text: text,
      completeness: "complete",
      capturedAt: timestamp,
      sourceLabel: "在线视频转写"
    )
    do {
      switch try history.completeTaskTranscription(.init(
        taskID: taskID,
        attempt: attempt,
        document: document,
        evidence: .onlineSpeechToText(
          provider: provider,
          model: model,
          language: nil,
          completedAtMilliseconds: receivedAtMilliseconds
        ),
        receivedAtMilliseconds: receivedAtMilliseconds
      )) {
      case let .accepted(value): return value.taskID == taskID ? .applied : .failure(.writeFailed)
      case let .replay(value): return value.taskID == taskID ? .replay : .failure(.writeFailed)
      case .stale: return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }

  /// Persists a tidy pass as a fresh transcript snapshot. The pre-tidy
  /// snapshot stays untouched in history, so tidying is always reversible.
  func saveTidiedTranscript(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    attempt: TaskTranscriptionAttemptToken,
    detail: HistoryDetailProjection,
    text: String,
    platform: String,
    model: String,
    receivedAtMilliseconds: Int64
  ) -> TranscriptionPersistenceResult {
    let timestamp = ISO8601DateFormatter().string(
      from: Date(timeIntervalSince1970: Double(receivedAtMilliseconds) / 1_000)
    )
    let document = CapturedDocument(
      createdAt: timestamp,
      origin: .localTranscription,
      url: detail.task.canonicalURL,
      title: detail.snapshots.last?.title,
      platform: platform,
      method: "openai_compatible_chat_tidy",
      text: text,
      completeness: "complete",
      capturedAt: timestamp,
      sourceLabel: "模型校对稿"
    )
    do {
      switch try history.completeTaskTranscription(.init(
        taskID: taskID,
        attempt: attempt,
        document: document,
        evidence: .onlineTextTidy(
          provider: "configured_provider",
          model: model,
          completedAtMilliseconds: receivedAtMilliseconds
        ),
        receivedAtMilliseconds: receivedAtMilliseconds
      )) {
      case let .accepted(value): return value.taskID == taskID ? .applied : .failure(.writeFailed)
      case let .replay(value): return value.taskID == taskID ? .replay : .failure(.writeFailed)
      case .stale: return .stale
      }
    } catch {
      return .failure(HistoryViewModel.storageCode(for: error, context: .write))
    }
  }
}

private struct TranscriptionContext {
  let taskID: TaskID
  let detail: HistoryDetailProjection
  let fileURL: URL
  let workspaceURL: URL
  let attempt: TranscriptionAttemptToken
  let localeIdentifier: String
  /// 本机导入的录音转写时顺带在本机分说话人。批量转写关掉：没人打开那条时，
  /// 分出来的结果接不上（要等详情载入才合并），只会和下一条转写抢神经网络引擎。
  var autoDiarize = true
  /// 这一次转写请求的发起方。只有 `.manualSingle`（阅读页手动单条）完成后可能带出自动素材卡；
  /// 它随请求一路带到完成回调，取消、失败、被顶掉都不会遗留到别的转写上。
  var origin: TranscriptionOrigin = .batchOrQueue
}

private struct RemoteTranscriptionContext {
  let taskID: TaskID
  let detail: HistoryDetailProjection
  let descriptor: MediaDescriptor
  let fileURL: URL
  let workspaceURL: URL
  let attempt: TaskTranscriptionAttemptToken
  let tempAttemptID: String
  let localeIdentifier: String
}

private struct PendingOnlineTranscriptionContext {
  let taskID: TaskID
  let detail: HistoryDetailProjection
  /// 已解析的音频源：捕获现场的 HTTPS 流，或已存任务的本机视频文件。
  /// 两者都只在本机提取音频分片后上传，媒体本体不发给模型商家。
  let mediaURL: URL
  let platform: String
  let model: String
  /// 远程流场景保留 descriptor：AVAssetExportSession 拒绝对远程流式 asset
  /// 导出分片（实测 -11838 / -12109 瞬时失败，与网络无关），所以上传前必须
  /// 先经 TranscriptionTempStore 把音轨落到本地临时文件。本机视频场景为 nil。
  let descriptor: MediaDescriptor?
}

private struct PendingTranscriptTidyContext {
  let taskID: TaskID
  let detail: HistoryDetailProjection
  /// 待还原的转写正文。标题和配文另放 `tidyContext`，不发送媒体或链接。
  let text: String
  let platform: String
  /// nil 表示继承设置页的总结模型。
  let model: String?
  let tidyContext: TranscriptTidyContext
  /// 校对哪一类稿子。听写和 OCR 错的不是一类字，提示词也不同。
  let style: TidyStyle
  /// 仅字幕校对使用：结果原地写回这条快照。
  ///
  /// 听写校对走的是「新建一条转写快照」，那条路径对字幕是错的——会把校对
  /// 结果存成听写层，等于凭空多出一份听写稿，真正的字幕层还是错的。
  let targetSnapshotID: ContentSnapshotID?
}

enum RemoteMediaFavoriteState: Equatable {
  case idle
  case saving
  case saved
  case failed(String)

  var isSaving: Bool { self == .saving }
}

/// 起草时的流式缓冲。
///
/// 子进程的读取回调不在主线程,而 `@Published` 只能在主线程改。
/// 中间放一个 actor,两边各自安全。
private actor DraftStreamBuffer {
  private(set) var text = ""
  func append(_ chunk: String) { text += chunk }
}

/// 方向键连按和单次点选要分开。
///
/// 连按（两次选中隔得比 `settle` 近）时，前一条的详情还没画完，下一条的按键
/// 已经到了。这时再读、再排版，主线程就顾不上把选中高亮画出来。
/// 隔得够开的那一次是认真点的，马上读，不能为了连按让平常打开变慢。
struct DetailSelectionPace: Equatable {
  static let settle = Duration.milliseconds(120)
  private var lastChange: ContinuousClock.Instant?

  /// 返回 true 表示这一下马上读详情。
  ///
  /// 上一条已经显示在屏幕上时，哪怕隔得很近也马上读：那是点完一条再点下一条，
  /// 不是按住方向键。上一条还没出来又换了选中，才是连按，先取消，停稳再读最后一条。
  mutating func loadsImmediately(
    displayedTaskID: TaskID?,
    previousSelection: TaskID?,
    now: ContinuousClock.Instant = .now
  ) -> Bool {
    let gapOpen: Bool
    if let lastChange {
      gapOpen = lastChange.duration(to: now) >= Self.settle
    } else {
      gapOpen = true
    }
    self.lastChange = now
    if gapOpen { return true }
    if let previousSelection, displayedTaskID == previousSelection { return true }
    return false
  }
}

/// 「全部博主」页的两种排列（2026-10-12 走查 #34）。
enum CreatorArrangement: String, CaseIterable, Identifiable {
  case byPlatform
  case byRecentSave
  var id: String { rawValue }
  var title: String {
    switch self {
    case .byPlatform: "按平台"
    case .byRecentSave: "按最近保存"
    }
  }
}

/// 用 Observation 而不是 ObservableObject：视图只在自己读过的属性变化时重绘。
/// 原来 113 个 任一变化都让整个主界面（侧栏、列表、详情三棵树）重排，
/// 「打开长文后点哪都顿一下」就是这么来的。
@MainActor
@Observable
final class HistoryViewModel {
  struct ProfileImportReturnTarget: Equatable {
    let taskID: TaskID
    let batchID: UUID
    let itemID: UUID
  }

  private(set) var rows: [HistoryRowProjection] = []
  /// 搜索时「意思相近」的那一组（2026-09-29）：按相似度排，套用当前筛选。
  /// 关键词已经搜到的不在这里重复，见 `visibleRelatedRows`。
  private(set) var relatedRows: [HistoryRowProjection] = []
  /// 由 App 注入；没开「按意思搜」或还没就绪时，搜索照旧只按关键词。
  @ObservationIgnored var semanticSearch: SemanticSearchService?
  @ObservationIgnored private var relatedTask: Task<Void, Never>?
  private var isSelectingGalleryItems = false
  var selectedTaskIDs: Set<TaskID> = [] {
    didSet {
      let previous = Self.singleSelection(in: oldValue)
      let current = selectedTaskID
      // 不是切范围时把选中清空（取消选择、删掉了这一条……）：替身也撤掉，右边照常显示空状态。
      if selectedTaskIDs.isEmpty, !isDroppingSelectionForNavigation, navigationStandInDetail != nil {
        navigationStandInDetail = nil
      }
      if current != previous {
        if profileImportReturnTarget?.taskID != current {
          profileImportReturnTarget = nil
        }
        if isCreatorDirectoryActive, current != nil, !isSelectingGalleryItems {
          isReadingCreatorWorkInDirectory = true
        }
        remoteMediaFavoriteState = .idle
        clearProofreadHints()
        selectionLoadsImmediately = selectionPace.loadsImmediately(
          displayedTaskID: detail?.task.id,
          previousSelection: previous
        )
        scheduleDetailAfterSelectionChange()
        refreshSelectedTaskCollections()
      }
    }
  }
  /// 这一下选中要不要马上读详情、预热视频。连按时为 false，视图不要跟着每一条去准备播放器。
  @ObservationIgnored private(set) var selectionLoadsImmediately = true
  @ObservationIgnored private var selectionPace = DetailSelectionPace()
  @ObservationIgnored private var detailSettleTask: Task<Void, Never>?
  var selectedTaskID: TaskID? {
    get { Self.singleSelection(in: selectedTaskIDs) }
    set { selectedTaskIDs = newValue.map { [$0] } ?? [] }
  }
  /// Selecting a checkbox is not a request to open a creator's reader.
  func toggleGallerySelection(_ taskID: TaskID) {
    isSelectingGalleryItems = true
    defer { isSelectingGalleryItems = false }
    var selection = selectedTaskIDs
    if !selection.insert(taskID).inserted { selection.remove(taskID) }
    selectedTaskIDs = selection
  }

  /// Intentional batch checks stashed while a platform-gallery card is opened for reading.
  /// `nil` means not inside a platform-gallery reading session.
  private var platformGallerySelectionStash: Set<TaskID>?

  /// Open one card for reading without permanently replacing the user's batch checks.
  func beginPlatformGalleryReading(taskID: TaskID) {
    if platformGallerySelectionStash == nil {
      platformGallerySelectionStash = selectedTaskIDs
    }
    selectedTaskID = taskID
  }

  /// Leave reading and restore the stashed batch selection (possibly empty).
  /// Returns the reading task id for scroll restore.
  @discardableResult
  func endPlatformGalleryReading() -> TaskID? {
    let anchor = selectedTaskID
    let restore = platformGallerySelectionStash ?? []
    platformGallerySelectionStash = nil
    isSelectingGalleryItems = true
    selectedTaskIDs = restore
    isSelectingGalleryItems = false
    if restore.isEmpty {
      detail = nil
      setDetailState(.idle)
    } else if restore.count == 1 {
      loadDetailForSelection()
    } else {
      detail = nil
      setDetailState(.idle)
    }
    return anchor
  }

  /// Host/filter changed mid-read: drop the stash; do not restore onto the new platform.
  func abandonPlatformGalleryReadingStash() {
    platformGallerySelectionStash = nil
  }

  var hasPlatformGalleryReadingStash: Bool { platformGallerySelectionStash != nil }

  private(set) var detail: HistoryDetailProjection?
  /// 转写校对保存失败的人话提示；nil 表示无待展示错误。
  private(set) var snapshotEditFailure: String?
  private(set) var listState: HistoryListState = .idle
  /// 详情读取的状态机。刻意不是 `@Published`。
  ///
  /// 界面只有在没有内容可显示时才看它——`detail == nil` 那条分支里的转圈和失败页。
  /// 上一条详情还留在屏幕上时把它翻成 `.loading`，画面一个像素都不会变，却会通知
  /// 整个历史窗口重求值，连带一整轮 AppKit 布局递归。实测切换文章时这一拍空转
  /// 稳定占 60–125ms，是两拍停顿里的头一拍。
  ///
  /// 所以值照常更新（`detailState == .loading` 仍然是「读取进行中」的可靠判据），
  /// 只有在真会改变画面时才发通知。
  /// 切侧栏范围时，新列表和它的第一条到手之前那一小段空档里，右边留着的上一条详情。
  ///
  /// 只当「替身」：详情页挂着不拆，但不显示、不能点（见 `HistoryContentView.detailStateContent`）。
  /// 拆掉再重建时，右上角那排按钮要整排换成占位、新的一条到了再换回来，每次切换多花约 90ms
  /// （2026-10-16 测速）。新的一条一到、或这一页没有可选的，就撤掉。
  private(set) var navigationStandInDetail: HistoryDetailProjection?
  @ObservationIgnored private var isDroppingSelectionForNavigation = false

  @ObservationIgnored private var detailStateStorage: HistoryDetailState = .idle
  var detailState: HistoryDetailState {
    access(keyPath: \.detailState)
    return detailStateStorage
  }

  private func setDetailState(_ newValue: HistoryDetailState) {
    guard newValue != detailStateStorage else { return }
    if detail == nil {
      withMutation(keyPath: \.detailState) { detailStateStorage = newValue }
    } else {
      detailStateStorage = newValue
    }
  }
  private(set) var isLoadingNextPage = false
  private(set) var isReadOnly = false
  private(set) var historyReadOnlyReason: RepositoryRecoveryReason?
  private(set) var historyReadOnlyRecoveryHint: String?
  private(set) var blockingErrorCode: StorageErrorCode?
  private(set) var listErrorCode: StorageErrorCode?
  private(set) var detailErrorCode: StorageErrorCode?
  private(set) var deleteErrorCode: StorageErrorCode?
  var isDeleteConfirmationPresented = false
  var isDeleteFailurePresented = false
  var isProtectedDeletionAlertPresented = false
  var isDeleteOutcomePresented = false
  private(set) var deleteOutcomeTitle = ""
  private(set) var deleteOutcomeMessage = ""
  private(set) var isDeleting = false
  var isBatchSummaryConfirmationPresented = false
  private(set) var batchSummaryProgress: BatchSummaryProgress?
  var isBatchSummaryOutcomePresented = false
  private(set) var batchSummaryOutcomeMessage = ""
  var isBatchTranslationConfirmationPresented = false
  private(set) var batchTranslationProgress: BatchTranslationProgress?
  var isBatchTranslationOutcomePresented = false
  private(set) var batchTranslationOutcomeMessage = ""
  private(set) var isPreparingExport = false
  /// PDF / Word 正在后台生成。保存框已经关掉，界面只留这一行状态。
  private(set) var isStyledExportRunning = false
  private(set) var exportFile: HistoryExportFile?
  var isExportPanelPresented = false
  var isExportPreparationFailurePresented = false
  var isExportSaveFailurePresented = false
  private(set) var localImageURLs: [URL] = []
  private(set) var localMediaFileURL: URL?
  private(set) var localMediaResolutionFailure: String?
  /// 本机导入的音视频引用的原文件找不到了（2026-09-29 起不复制原文件）。阅读页据此
  /// 说明原因、给出「重新定位…」；转写文字、总结和笔记都不受影响。
  private(set) var localMediaOriginalMissing: MissingOriginalMedia?
  private(set) var originalRelocationState: OriginalRelocationState = .idle
  struct MissingOriginalMedia: Equatable {
    let taskID: TaskID
    let fileName: String?
    let lastKnownPath: String?
  }
  enum OriginalRelocationState: Equatable {
    case idle
    case verifying
    case failed(String)
  }
  /// 这条的本机视频已按「转写后清理」删掉（App 自己目录里的文件不在了）。
  /// 阅读页据此显示「视频已清理」而不是「文件不见了」的警告。
  private(set) var localMediaCleared = false
  @ObservationIgnored private var transcribedVideoCleanupTask: Task<Void, Never>?
  /// 「视频已清理」卡片上的重新下载进度。
  enum ClearedVideoRedownloadState: Equatable {
    case idle
    case running
    case failed(String)
  }
  private(set) var clearedVideoRedownloadState: ClearedVideoRedownloadState = .idle
  private(set) var faviconImageURLs: [TaskID: URL] = [:]
  var searchText = "" {
    didSet {
      if oldValue != searchText { scheduleSearchReload() }
    }
  }
  private(set) var availableTags: [HistoryTag] = []
  private(set) var selectedTagNormalizedNames: Set<String> = []
  private(set) var navigationCounts = HistoryNavigationCounts()
  private(set) var selectedHosts: Set<String> = []
  private(set) var selectedScope: HistoryListScope = .all
  /// 列头「显示」菜单选中的形式（视频、录音……），nil = 全部形式。
  ///
  /// 2026-10-12（Syc 定）：形式从侧栏挪到列表列头，和侧栏选的东西是「且」的关系——
  /// 在「外部」「收藏」「某个合集」里都能只看视频，换侧栏时它留着；列头按钮一直亮着，不会藏起来。
  private(set) var selectedForm: ContentForm?
  /// 当前侧栏选择下（不看形式）每种形式各几条，给列头菜单用。随列表一起刷新。
  private(set) var listFormCounts: [HistoryNavigationForm] = []
  // MARK: 合集（2026-09-29）
  /// 侧栏「合集」分组：全部合集和各自看得见的条数。
  private(set) var collections: [HistoryCollectionSummary] = []
  /// 正在看的合集。和作用域、形式、平台、标签、博主互斥；选中时列表按合集顺序排、不按日期分组。
  private(set) var selectedCollectionID: CollectionID?
  /// 当前单选那一条在哪些合集里，给「加入合集」菜单打勾。
  private(set) var selectedTaskCollectionIDs: Set<CollectionID> = []
  /// 每条内容在哪些合集里（只含至少在一个合集里的），随侧栏合集一起刷新。
  private(set) var collectionMembership: [TaskID: Set<CollectionID>] = [:]
  /// 新建 / 改名 / 删除合集的弹窗；nil = 没有弹窗。
  var collectionPrompt: CollectionPrompt?
  /// 新建、改名弹窗里输入框的内容。
  var collectionNameDraft = ""
  /// 加入 / 移出合集之后浮在窗口底部的一句话。
  private(set) var collectionFeedback: String?
  private(set) var collectionFeedbackSymbol: String = CollectionIcon.collection
  @ObservationIgnored private var feedbackUndoTaskIDs: Set<TaskID>? {
    didSet { canUndoFeedbackObserved = feedbackUndoTaskIDs?.isEmpty == false }
  }
  /// 视图读这个决定要不要画「撤销」（上面那个存储不参与观察）。
  private(set) var canUndoFeedbackObserved = false
  @ObservationIgnored private var collectionsTask: Task<Void, Never>?
  @ObservationIgnored private var selectedTaskCollectionsTask: Task<Void, Never>?
  @ObservationIgnored private var collectionFeedbackTask: Task<Void, Never>?
  private(set) var selectedCreatorID: CreatorID?
  private(set) var selectedCreatorSnapshot: CreatorSummary?
  private(set) var isCreatorDirectoryActive = false
  private(set) var profileImportReturnTarget: ProfileImportReturnTarget?
  private(set) var profileImportScrollTarget: UUID?
  /// 从别处（链接、MCP、笔记互链、新建）打开一条时，中栏要滚到它那一行。
  /// 原来详情换了，列表停在原处，看不出正在读的是列表里哪一条（2026-10-01 走查）。
  private(set) var revealScrollTarget: TaskID?
  /// 搜索命中总数（列表头「搜索 · N 条」）；不在搜索时为 nil。
  private(set) var searchResultCount: Int?
  /// 搜索词变了、新结果到了、从博主页回来时加一：列表整表重建、回到最上面。
  /// 原来沿用之前的滚动位置，第一眼看到的是一个月前的（2026-10-01 走查）。
  private(set) var searchScrollToTopToken = 0
  /// 列表整表重建的信号：只在同一个列表里顶上冒出新条目时加一。
  ///
  /// macOS List 给插入的行用估算行高，新到的卡片会被压扁；整表重建能按真实内容量高。
  /// 原来拿「第一行是谁」当重建标记，切一次侧栏就整表拆掉重建两次（清空一次、新页一次），
  /// 每次 150ms 以上，点侧栏要等半秒（2026-10-02 实测）。切换列表时行是从空表装进来的，
  /// 没有这个问题，不需要重建。
  private(set) var listRebuildToken = 0
  /// 选中项离开列表后要接住的那一条（见 `reloadKeepingNeighbor`）。
  @ObservationIgnored private var fallbackSelectionTaskID: TaskID?
  private var lastReceivedSearchText = ""
  /// Directory browsing shows the creator's works in the detail column.
  /// Selecting a work turns this on so the reader appears; it must not follow
  /// the list's usual auto-select-first-row behavior.
  private(set) var isReadingCreatorWorkInDirectory = false
  private(set) var creatorDirectoryRows: [CreatorSummary] = []
  var creatorSearchText = "" { didSet { scheduleCreatorSearchReload() } }
  private(set) var creatorFailure: String?
  private(set) var isLoadingCreatorPage = false
  private(set) var creatorDirectoryLoadFailed = false

  // MARK: - 工作台
  //
  // 工作台不是 history 列表的一个筛选——它的单位是「一件创作」而不是「一份内容」，
  // 所以不塞进 `HistoryListScope`（那个枚举会进 SQL where 子句，加一个不参与筛选的
  // case 只会污染那条查询）。用一个独立开关表示「现在在工作台里」。
  private(set) var isWorkbenchActive = false
  private(set) var pieces: [PieceSummary] = []
  var selectedPieceID: PieceID? {
    didSet {
      guard selectedPieceID != oldValue else { return }
      reloadSelectedPiece()
    }
  }
  private(set) var selectedPiece: PieceSummary?
  private(set) var pieceMaterials: [PieceMaterial] = []
  private(set) var workbenchFailure: String?
  /// 起草进行中的那件创作。
  private(set) var draftingPieceID: PieceID?
  /// 起草时流式产出的文字,直接往界面上刷。
  private(set) var draftingText = ""
  /// 方法库。启用与否都在里面——界面要能看到停用的那些。
  private(set) var writingMethods: [WritingMethod] = []
  /// 选题板上的候选,新的一天在前。
  private(set) var topicCandidates: [TopicCandidate] = []
  /// 正在出选题。
  private(set) var isGeneratingTopics = false
  /// 正在按配方试跑。和正式出选题分开:试跑不落库，界面上也不该
  /// 让人以为选题板马上会多出几条。
  private(set) var isDryRunningTopics = false
  /// 上一次试跑的结论。改配方时唯一能立刻验证的东西。
  var topicDryRunResult: String?
  /// 标签管理窗（2026-09-24）。
  var isTagManagerPresented = false
  /// 「全部博主」的排列（2026-10-12 走查 #34）。「按最近保存」要把博主一次取完
  /// 再排（只排已加载的一页在博主多时顺序会错，翻页还会整片重排），所以放在
  /// 模型上而不是视图的 @State 里，reloadCreators 看得见。
  var creatorArrangement: CreatorArrangement = .byPlatform {
    didSet {
      guard creatorArrangement != oldValue, isCreatorDirectoryActive else { return }
      reloadCreators()
    }
  }
  /// 标签管理最近一次操作的结果，给窗里那一行提示用；失败时写明原因。
  private(set) var tagManagementMessage: String?
  private(set) var tagErrorCode: StorageErrorCode?
  private(set) var transcriptionState: TranscriptionUIState = .idle {
    // 任何终态都必须带走阶段文案，不能让「正在下载音频轨…」陪着失败提示常驻。
    didSet {
      if !transcriptionState.isActive {
        mcpTranscriptionLease = nil
        onlineTranscriptionPhase = nil
        setOnlineTranscriptionPreview(nil)
      }
      if case .cancelled = transcriptionState {
        setTranscriptionText("")
      }
      // 转写落库后排一次知识库（Obsidian）同步：原来只在新链接进库时排，
      // 转写往往晚于那 20 秒，笔记里就一直缺稿或留着旧视频的稿。
      if transcriptionState == .completed, oldValue != .completed {
        onTranscriptSaved?()
      }
    }
  }
  /// 转写成功落库的回调，由 App 接到知识库自动同步。
  @ObservationIgnored var onTranscriptSaved: (@MainActor () -> Void)?
  /// 非 @Published：写入统一走 `setTranscriptionText`。转写 partial 每
  /// 250ms 一个增长拍点，只更新 `liveTranscriptionText` 收窄重绘；
  /// 空↔非空边界与终态清空仍整体通知。
  @ObservationIgnored private var transcriptionTextStorage = ""
  private(set) var transcriptionText: String {
    get { access(keyPath: \.transcriptionText); return transcriptionTextStorage }
    set { withMutation(keyPath: \.transcriptionText) { transcriptionTextStorage = newValue } }
  }
  /// 转写流式正文的热路径发布通道，与 transcriptionText 同步更新。
  let liveTranscriptionText = LiveRunTextModel()
  private(set) var transcriptionTaskID: TaskID?
  private(set) var transcriptionUsesOnlineService = false
  /// 在线转写进行到哪一步。「正在在线转写…」曾覆盖从建任务记录到最后一片
  /// 上传的全过程——挂在数据库、挂在下载、挂在导出、挂在上传，界面上
  /// 一模一样。这里按真实阶段更新，卡住时直接读出卡在哪个字。
  private(set) var onlineTranscriptionPhase: String?
  /// 流式通道下已确定的文稿前缀，边转写边显示。终态时清空，成品由
  /// `transcriptionText` 接管，避免同一段文字在界面上出现两份。
  /// 非 @Published：partial 增长拍点只写 `liveOnlineTranscriptionPreview`
  /// 收窄重绘（见 setOnlineTranscriptionPreview）。
  @ObservationIgnored private var onlineTranscriptionPreviewStorage: String?
  private(set) var onlineTranscriptionPreview: String? {
    get { access(keyPath: \.onlineTranscriptionPreview); return onlineTranscriptionPreviewStorage }
    set { withMutation(keyPath: \.onlineTranscriptionPreview) { onlineTranscriptionPreviewStorage = newValue } }
  }
  /// 在线转写预览的热路径发布通道，与 onlineTranscriptionPreview 同步。
  let liveOnlineTranscriptionPreview = LiveRunTextModel()
  /// 上一次在线转写的分段耗时，终态后保留（阶段文案会被清掉，这条不能跟着走）。
  /// 「慢」必须先拆开看：下载音轨慢、本机切片导出慢、等 ASR 返回慢，
  /// 三段的修法完全不同（带宽 / 编码 preset / 分片粒度与并发），
  /// 凭感觉挑一处改是今天已经栽过的坑。
  private(set) var onlineTranscriptionTimings: String?
  /// 上传段起点：`progress(0, total)` 恰好发生在全部分片导出完成、
  /// 第一片上传之前，是切片段与上传段之间唯一可靠的分界。
  private var onlineUploadStartInstant: ContinuousClock.Instant?
  private var onlineChunkTotal: Int?
  private(set) var imageTextRecognitionState: ImageTextRecognitionUIState = .idle
  private(set) var recognizedImageText = ""
  private(set) var imageTextRecognitionTaskID: TaskID?
  private(set) var transcriptionCleanupFailure: String?
  /// 启动时的临时目录清理已挪到后台，失败时从那里回报。
  func reportTranscriptionCleanupFailure(_ message: String) {
    transcriptionCleanupFailure = message
  }
  var isTranscriptionModelConfirmationPresented = false
  var isOnlineTranscriptionConfirmationPresented = false
  private(set) var transcriptTidyState: TranscriptTidyUIState = .idle {
    // 任何终态都必须带走进度文案，不能让「已校对 5/18 段」陪着失败提示常驻。
    didSet {
      if !transcriptTidyState.isActive { transcriptTidyProgress = nil }
    }
  }
  private(set) var transcriptTidyTaskID: TaskID?
  var isTranscriptTidyConfirmationPresented = false
  /// 展示用 token 摘要；evidence 表列固定，本轮不入库。
  private(set) var transcriptTidyTokenSummary: String?
  private(set) var mindMapRecord: TaskMindMapRecord?
  private(set) var mindMapState: TranscriptTidyUIState = .idle
  private(set) var mindMapTaskID: TaskID?
  var isMindMapConfirmationPresented = false
  /// 台账（整理/脑图）部分的 token 合计；Run 部分由 detail 投影自带。
  private(set) var ledgerTokenTotals: TaskTokenTotals?
  /// 学习批注：用户的摘录与笔记，与机器产物分离。
  private(set) var taskExcerpts: [TaskExcerpt] = []
  var taskNoteDraft = ""
  @ObservationIgnored private var noteSaveTask: Task<Void, Never>?
  /// 正文保存链的末端。新保存任务先 await 前一个，保证连续两次
  /// 自动保存不会在 worker 上乱序落库（后写的旧内容盖掉新内容）。
  @ObservationIgnored private var snapshotSaveTask: Task<Void, Never>?
  /// 脑图保存链的末端，作用同上：编辑脑图是连续操作（改一个字存一次、
  /// 换个配色又存一次），独立 detached 任务之间没有先后保证，旧记录
  /// 后落库就会盖掉新编辑。
  @ObservationIgnored private var mindMapSaveTask: Task<Void, Never>?
  /// 待落库的笔记。存在这里而不是只活在 Task 闭包里，切换条目时才能先冲刷再覆盖草稿。
  private var pendingNote: (taskID: TaskID, body: String, timestamp: Int64)?
  /// 笔记/摘录落库失败的提示。这条路径原来全是 `try?`，失败完全无声，
  /// 而界面上写着「笔记自动保存」。
  var annotationFailureMessage: String?
  private var loadedNoteTaskID: TaskID?
  private(set) var remoteMediaFavoriteState: RemoteMediaFavoriteState = .idle
  private(set) var capturedMediaAutoSaveStates: [TaskID: RemoteMediaFavoriteState] = [:]
  private(set) var capturedMediaAutoSaveFailureMessage = ""
  var isCapturedMediaAutoSaveFailurePresented = false

  private let worker = HistoryRepositoryWorker()
  private let imageCache: GitHubREADMEImageCache?
  private let imageResources: (any SafeResourceFetching)?
  private let mediaStore: LocalMediaStore?
  private let mediaDownloader: VideoMediaDownloader?
  private let mediaDownloadOperation: (@Sendable (
    _ media: CaptureMedia,
    _ taskID: TaskID,
    _ snapshotID: ContentSnapshotID,
    _ pageURL: String?
  ) async throws -> MediaAsset)?
  private let faviconCache: WebsiteFaviconCache?
  private let faviconResources: (any SafeResourceFetching)?
  private let videoTranscriber: (any LocalVideoTranscribing)?
  private let subtitleReader: (any VideoSubtitleReading)?
  private let imageTextRecognizer: (any LocalImageTextRecognizing)?
  private let onlineAudioTranscriber: (any OnlineAudioTranscribing)?
  private let transcriptTidier: (any TranscriptTidying)?
  private let titleLocalizer: (any TitleLocalizing)?
  /// 起草用的 Agent。没有就是没装 CLI,那一步的入口会说清楚缺什么。
  private let draftAgent: ClaudeCLIAgent?
  private let mindMapExtractor: (any MindMapExtracting)?
  /// 常用标签表（第二批）。由 LinkDigestApp 在启动时挂上；nil 或表为空时行为和以前一样。
  var frequentTagStore: FrequentTagStore?
  /// 常用名字表（第二批「录音校对变轻松」）：校对时把名字和词附进提示词，nil 或空表时和以前一样。
  var knownNameStore: KnownNameStore?
  /// 校对时拿不准的地方（存在数据目录的 JSON 里，见 `TranscriptDoubtStore`）。
  var transcriptDoubtStore: TranscriptDoubtStore?
  /// 存疑清单或名字表变了就加一，让界面重读（两个 store 本身不可观察）。
  var proofreadRevision = 0
  /// 这条提示或建议属于哪一条记录：只在同一条记录上显示，切走、关掉详情就清掉。
  struct ProofreadHint: Equatable {
    let taskID: TaskID
    let text: String
  }
  /// 采纳存疑、记名字时的说明（例如「这一处已经找不到了」「没能保存名字表」）。
  private(set) var proofreadHint: ProofreadHint?
  /// 改名后「记住这个名字」的轻提示（带着是哪一条记录改的名）；nil 表示没有。
  private(set) var nameSuggestion: ProofreadHint?
  /// 采纳结果正在写入、详情还没刷新到新稿子的那条记录：这段时间界面禁用采纳按钮。
  private(set) var doubtSaveTaskID: TaskID?

  func proofreadNotice(for taskID: TaskID) -> String? {
    proofreadHint?.taskID == taskID ? proofreadHint?.text : nil
  }

  func nameToRemember(for taskID: TaskID) -> String? {
    nameSuggestion?.taskID == taskID ? nameSuggestion?.text : nil
  }

  func isSavingDoubts(for taskID: TaskID) -> Bool { doubtSaveTaskID == taskID }

  private func clearProofreadHints() {
    proofreadHint = nil
    nameSuggestion = nil
    doubtSaveTaskID = nil
  }
  /// 标签管理里的「AI 整理标签」与常用表界面模型（第二批，由 `installTagTidy` 挂上）。
  private(set) var tagTidy: TagTidyController?
  /// 素材卡（第二批，由 `installMaterialCards` 挂上）。
  private(set) var materialCards: MaterialCardController?
  private var materialCardDependencies: (extractor: any MaterialCardExtracting, gate: ModelCallGate)?
  private(set) var frequentTagsModel: FrequentTagsModel?
  private let transcriptionTempStore: TranscriptionTempStore?
  /// 转写专用音轨解析（platform, pageURL) -> 音轨地址。整段 progressive 没有
  /// 独立音轨时用它单独问一次 playurl，避免为了声音下载整段视频。
  private let transcriptionAudioTrackURL: (@Sendable (String?, String) async -> String?)?
  /// 内嵌播放器实时音频转写（YouTube 无字幕视频）；注入以便测试。
  /// 第二参数是优雅停止信号：yield 即关流、保存已转写文本（非硬取消）。
  private let livePlaybackTranscribe: (@Sendable (String, AsyncStream<Void>) -> AsyncThrowingStream<LocalVideoTranscriptionEvent, Error>)?
  /// 当前实时转写的停止信号；停止/视频播完时 yield。
  private var livePlaybackStopContinuation: AsyncStream<Void>.Continuation?
  private let nowMilliseconds: @Sendable () -> Int64
  private let onDiscardedTranscriptionAttempt: @Sendable () -> Void
  // MARK: - 整理排版（长文重排）

  /// 重排产物与原文并存，永远可以切回去。这个开关只影响**当前会话的这一次查看**，
  /// 不落盘：用户下次打开这条记录，看到的仍然是原文。
  ///
  /// 刻意不做成持久偏好——重排是「换个样子再看一遍」，不是「以后都这么看」。
  var showsReformattedBody = false
  private(set) var reformatState: TranscriptTidyUIState = .idle
  private(set) var reformatRecord: TaskReformatRecord?
  /// 部分失败时如实告知：长稿切片重排，中间几片失败会以原文回填，
  /// 产出看起来正常但有几段没重排过。
  private(set) var reformatPartialNotice: String?
  private var reformatTaskID: TaskID?
  private var reformatRequestID = UUID()
  @ObservationIgnored private var reformatTask: Task<Void, Never>?

  func reformatState(for taskID: TaskID) -> TranscriptTidyUIState {
    reformatTaskID == taskID ? reformatState : .idle
  }

  /// 读当前条目已有的重排产物。切换条目时调用。
  func loadReformat(taskID: TaskID) {
    // 换条目时这份已经和详情一起在后台读过。再同步读一次，长列表里每点一条都要停一下。
    if preloadedReformatTaskID == taskID {
      reformatRecord = preloadedReformatRecord
    } else {
      reformatRecord = (try? history?.reformatStore?.loadReformat(taskID: taskID)) ?? nil
    }
    showsReformattedBody = false
    reformatPartialNotice = reformatRecord?.isPartial == true
      ? "有几段没能整理排版，那几段保持原文。" : nil
    if reformatTaskID != taskID { reformatState = .idle }
  }

  /// 这篇值不值得重排。判据全在 Core 里，UI 只负责显示结论。
  func reformatEligibility(bodyText: String, platform: String, isTranscript: Bool)
    -> ArticleReformatEligibility {
    let shape = ContentShape.measure(markdown: bodyText)
    let decisions = ReadingFormatRegistry.decisions(for: ReadingFormatContext(
      shape: shape, platform: platform, isTranscript: isTranscript
    ))
    return ArticleReformatEligibility.evaluate(shape: shape, allowsOutline: decisions.allowsOutline)
  }

  func reformatUnavailableReason(taskID: TaskID) -> String? {
    if isReadOnly { return "资料库现在只能看、不能改，整理排版的结果没法保存。重新打开汲作通常就能恢复。" }
    if transcriptTidier == nil { return "需先在设置里配置聊天模型" }
    if reformatState(for: taskID).isActive { return "正在整理排版…" }
    return nil
  }

  /// 开始重排。产物落 `task_reformats`，**原文一个字都不动**。
  ///
  /// 用户改过重排稿之后再次点重排会覆盖他的修改，所以调用方要先确认；
  /// `record.userEdited` 就是给这个判断用的。
  func startArticleReformat(taskID: TaskID, bodyText: String, model: String?) {
    guard let history, let transcriptTidier, !isReadOnly else {
      reformatState = .failed("需先在设置里配置聊天模型。")
      return
    }
    let source = MarkdownNoteFrontmatter.parse(bodyText).body
    guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      reformatState = .failed("没有可整理排版的正文。")
      return
    }
    reformatTask?.cancel()
    let requestID = UUID()
    reformatRequestID = requestID
    reformatTaskID = taskID
    reformatState = .running
    reformatPartialNotice = nil
    reformatTask = Task { [weak self] in
      guard let self else { return }
      do {
        let outcome = try await transcriptTidier.tidy(text: source, model: model, style: .article)
        try Task.checkCancellation()
        guard self.reformatRequestID == requestID else { return }
        let now = self.nowMilliseconds()
        // 保住首次生成时间：重新重排是同一份产物的新版本，不是一份新产物。
        let existing = (try? history.reformatStore?.loadReformat(taskID: taskID)) ?? nil
        let record = TaskReformatRecord(
          taskID: taskID,
          bodyText: outcome.text,
          userEdited: false,
          isPartial: outcome.isPartial,
          provider: "configured_provider",
          model: model,
          promptTokens: outcome.promptTokens,
          completionTokens: outcome.completionTokens,
          totalTokens: outcome.totalTokens,
          createdAtMilliseconds: existing?.createdAtMilliseconds ?? now,
          updatedAtMilliseconds: now
        )
        do {
          try history.reformatStore?.saveReformat(record)
        } catch {
          self.reformatState = .failed("整理排版完成但没能保存，原文没有改动。")
          return
        }
        guard self.reformatRequestID == requestID else { return }
        self.reformatRecord = record
        self.showsReformattedBody = true
        self.reformatState = .completed
        self.reformatPartialNotice = outcome.isPartial
          ? "\(outcome.chunkCount) 段里有 \(outcome.failedChunkCount) 段没能整理排版，那几段保持原文。"
          : nil
        await self.recordTokenUsage(
          taskID: taskID, operation: "article_reformat",
          promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens,
          totalTokens: outcome.totalTokens
        )
      } catch is CancellationError {
        guard self.reformatRequestID == requestID else { return }
        self.reformatState = .cancelled
      } catch {
        guard self.reformatRequestID == requestID else { return }
        let message = (error as? TranscriptTidyError)?.userMessage
          ?? "整理排版没成功，原文没有改动。"
        self.reformatState = .failed(message)
      }
    }
  }

  /// 待确认的重排请求。正文要离开本机，所以和转写校对一样先弹确认。
  private struct PendingReformatContext {
    let taskID: TaskID
    let bodyText: String
    /// 用户在设置里配的「整理模型」，留空则继承总结模型。UI 传入，与转写校对同源。
    let model: String?
  }
  var isReformatConfirmationPresented = false
  private var pendingReformatContext: PendingReformatContext?

  func requestArticleReformat(taskID: TaskID, bodyText: String, model: String?) {
    pendingReformatContext = .init(taskID: taskID, bodyText: bodyText, model: model)
    isReformatConfirmationPresented = true
  }

  func cancelReformatConfirmation() {
    pendingReformatContext = nil
    isReformatConfirmationPresented = false
  }

  func confirmArticleReformat() {
    isReformatConfirmationPresented = false
    guard let context = pendingReformatContext else { return }
    pendingReformatContext = nil
    startArticleReformat(taskID: context.taskID, bodyText: context.bodyText, model: context.model)
  }

  func cancelArticleReformat() {
    reformatTask?.cancel()
    reformatTask = nil
    reformatState = .cancelled
  }

  /// 丢弃重排产物，回到只有原文的状态。
  func discardReformat(taskID: TaskID) {
    try? history?.reformatStore?.deleteReformat(taskID: taskID)
    reformatRecord = nil
    showsReformattedBody = false
    reformatPartialNotice = nil
    reformatState = .idle
  }


  // MARK: - 说话人分离（2026-09-23）

  enum SpeakerDiarizationMode: Equatable { case local, online }
  enum SpeakerDiarizationState: Equatable {
    case idle
    case running(String)
    case failed(String)
  }

  /// 本机与在线两种分离器，由 App 组合根注入；nil 表示这台机器上不可用。
  var localSpeakerDiarizer: LocalSpeakerDiarizer?
  var onlineSpeakerDiarizer: OnlineSpeakerDiarizer?
  private(set) var speakerDiarizationState: SpeakerDiarizationState = .idle
  private(set) var speakerDiarizationTaskID: TaskID?
  private var speakerDiarizationTask: Task<Void, Never>?
  /// 本机录音转写时并行跑的说话人分离，等详情重新载入（拿到新转写稿）后合并。
  /// 「转写」用的是系统听写，本身分不出人；原来要另点一次「区分说话人 · 本机」，
  /// 用户看不到那个入口，就以为装好的分离模型没生效（2026-09-23）。
  private var pendingAutoDiarization: PreparedSpeakerDiarization?

  struct PreparedSpeakerDiarization {
    let taskID: TaskID
    /// 转写时顺手记下的带时间短语；空表示没拿到，合并时退回重新识别。
    let phrases: [SpeakerSegment]
    let segments: Task<[SpeakerSegment], Error>
  }

  func speakerDiarizationState(for taskID: TaskID) -> SpeakerDiarizationState {
    speakerDiarizationTaskID == taskID ? speakerDiarizationState : .idle
  }

  /// 给当前条目的转写稿标上说话人。本机：在已有转写分段上配说话人；
  /// 在线：服务端连文字带说话人一起返回，整篇替换转写稿的文字。
  func diarizeSpeakers(
    detail: HistoryDetailProjection,
    mode: SpeakerDiarizationMode,
    prepared: PreparedSpeakerDiarization? = nil
  ) {
    guard let history, !isReadOnly, let audioURL = localMediaFileURL,
          let transcript = LayeredSourceDocument.transcriptSnapshot(in: VideoTranscriptScope(detail))
    else { return }
    let taskID = detail.task.id
    speakerDiarizationTask?.cancel()
    speakerDiarizationTaskID = taskID
    speakerDiarizationState = .running(
      prepared != nil ? "正在区分说话人…"
        : mode == .local ? "正在本机分辨说话人…（首次使用要下载约 20MB 的模型）"
        : "正在上传录音，由在线服务分辨说话人…"
    )
    let local = localSpeakerDiarizer, online = onlineSpeakerDiarizer
    let body = LayeredSourceDocument.body(of: transcript)
    let locale = CapturedContentLanguage.speechLocaleIdentifier(in: body)
    var paragraphs = transcriptParagraphs(snapshotID: transcript.id)
    if paragraphs.isEmpty { paragraphs = SpeakerTranscript.paragraphs(fromTimestampedBody: body) }
    paragraphs = SpeakerTranscript.strippingSpeakers(paragraphs, knownSpeakers: SpeakerTranscript.speakers(in: body))
    let store = history.transcriptParagraphStore
    speakerDiarizationTask = Task { [weak self] in
      do {
        let labeled: [(paragraph: TranscriptParagraph, speaker: String)]
        switch mode {
        case .local:
          let segments: [SpeakerSegment]
          if let prepared {
            do { segments = try await prepared.segments.value }
            catch let error as SpeakerDiarizationError { throw error }
            catch { throw SpeakerDiarizationError.audioUnreadable }
          } else {
            guard let local else { throw SpeakerDiarizationError.modelUnavailable("") }
            segments = try await local.diarize(audioURL: audioURL)
          }
          // 要短语级的时间：存下来的分段常常一整段对话只有一个时间码，换人落在段落
          // 中间就分不开。转写时已经记下就直接用；没有才重新识别一遍；再不行按分段配。
          var phrases = prepared?.phrases ?? []
          if phrases.isEmpty {
            let workspace = FileManager.default.temporaryDirectory
              .appendingPathComponent("linkdigest-diarize-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            phrases = (try? await AppleSpeechVideoTranscriber().recognizeTimedPhrases(
              fileURL: audioURL, workspaceURL: workspace, localeIdentifier: locale
            )) ?? []
          }
          if !phrases.isEmpty {
            labeled = SpeakerTranscript.paragraphs(
              fromDiarizedSegments: SpeakerTranscript.labelPhrases(phrases, with: segments)
            )
          } else {
            labeled = SpeakerTranscript.assignSpeakers(to: paragraphs, segments: segments)
          }
        case .online:
          guard let online else { throw SpeakerDiarizationError.onlineNotConfigured }
          let segments = try await online.diarize(audioURL: audioURL)
          labeled = SpeakerTranscript.paragraphs(fromDiarizedSegments: segments)
        }
        guard !Task.isCancelled, !labeled.isEmpty else { return }
        let rendered = SpeakerTranscript.render(labeled)
        try history.updateSnapshotBodyText(
          taskID: taskID, snapshotID: transcript.id, bodyText: rendered.body,
          updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
        try store?.saveTranscriptParagraphs(rendered.paragraphs, snapshotID: transcript.id.rawValue)
        guard let self else { return }
        self.speakerDiarizationState = .idle
        self.refreshDetailAfterTranscription(taskID: taskID)
      } catch let error as SpeakerDiarizationError {
        self?.speakerDiarizationState = .failed(error.userMessage)
      } catch {
        self?.speakerDiarizationState = .failed("没能保存说话人结果，请重试。")
      }
    }
  }

  private func startPendingAutoDiarization(detail: HistoryDetailProjection) {
    guard let prepared = pendingAutoDiarization, prepared.taskID == detail.task.id, localMediaFileURL != nil,
          let transcript = LayeredSourceDocument.transcriptSnapshot(in: VideoTranscriptScope(detail))
    else { return }
    pendingAutoDiarization = nil
    // 已经分过（比如手动点过）就不覆盖。
    guard SpeakerTranscript.speakers(in: transcript.bodyText).isEmpty else {
      prepared.segments.cancel()
      return
    }
    diarizeSpeakers(detail: detail, mode: .local, prepared: prepared)
  }

  /// 转写完成后按「设置 → 视频存储」的规则清理已转写视频（规则是「保留」时什么都不删）。
  ///
  /// 转写之后可能紧接着要用视频分辨说话人，所以先等这些后续步骤结束（最多 3 分钟），
  /// 再交给 `TranscribedVideoCleaner`。当前打开的条目如果被清理，阅读页随即换成「视频已清理」。
  func requestTranscribedVideoCleanup() {
    guard let mediaStore, !isReadOnly else { return }
    transcribedVideoCleanupTask?.cancel()
    transcribedVideoCleanupTask = Task { [weak self] in
      for _ in 0..<180 {
        guard let self, !Task.isCancelled else { return }
        let diarizing: Bool
        if case .running = self.speakerDiarizationState { diarizing = true } else { diarizing = false }
        if self.pendingAutoDiarization == nil, !diarizing, !self.transcriptionState.isActive { break }
        try? await Task.sleep(for: .seconds(1))
      }
      guard !Task.isCancelled else { return }
      guard let report = await TranscribedVideoCleaner.shared.run(mediaStore: mediaStore),
            !report.deleted.isEmpty, let self else { return }
      let removed = Set(report.deleted.map(\.relativePath))
      if let media = self.detail?.media, media.fileBookmark == nil, removed.contains(media.relativePath) {
        self.localMediaLease = nil
        self.localMediaFileURL = nil
        self.localMediaResolutionFailure = nil
        self.localMediaCleared = true
      }
    }
  }

  /// 被清理的视频从原链接重新下载回本机：先换一个新的临时播放地址，再走「保存到本地」。
  /// 下载回来的视频比转写晚，「转写完成后清理」不会立刻再删它（见 `transcribedAfterSaving`）。
  func redownloadClearedVideo(
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    fetchDescriptor: @escaping @MainActor () async throws -> MediaDescriptor
  ) {
    // 两种情况都走这里：按设置清理掉的，和保存时就没下载下来的（本机没有视频行）。
    guard localMediaCleared || detail?.media == nil,
          detail?.task.id == taskID, clearedVideoRedownloadState != .running else { return }
    clearedVideoRedownloadState = .running
    if remoteMediaFavoriteState != .saving { remoteMediaFavoriteState = .idle }
    Task { [weak self] in
      let descriptor: MediaDescriptor
      do {
        descriptor = try await fetchDescriptor()
      } catch let error as SessionMediaRefreshError {
        guard let self, self.detail?.task.id == taskID else { return }
        self.clearedVideoRedownloadState = .failed(error.userMessage)
        return
      } catch {
        guard let self, self.detail?.task.id == taskID else { return }
        self.clearedVideoRedownloadState = .failed(SessionMediaRefreshError.networkOrParse.userMessage)
        return
      }
      guard let self, self.detail?.task.id == taskID else { return }
      await self.favoriteCurrentCaptureMedia(descriptor, taskID: taskID, snapshotID: snapshotID)
      guard self.detail?.task.id == taskID else { return }
      switch self.remoteMediaFavoriteState {
      case .saved:
        self.clearedVideoRedownloadState = .idle
      case let .failed(message):
        self.clearedVideoRedownloadState = .failed(message)
      default:
        self.clearedVideoRedownloadState = self.localMediaFileURL != nil
          ? .idle
          : .failed("没能下载回来，请稍后再试，或在浏览器中打开原页面。")
      }
    }
  }

  /// 这条记录的视频文件此刻是不是真的在本机。库里有登记不算数：「转写后清理」会删文件、留登记。
  func hasLocalMediaFile(_ media: MediaAsset?) -> Bool {
    guard let media, let mediaStore, let lease = try? mediaStore.resolve(media) else { return false }
    return FileManager.default.fileExists(atPath: lease.url.path)
  }

  enum AgentVideoRedownloadOutcome: Equatable {
    case alreadyLocal
    /// needsTranscription：下到的视频还没有转写稿（已交给自动转写队列，开关关着时队列不会接）。
    case downloaded(needsTranscription: Bool)
    case failed(String)
  }

  /// 原链接、平台和作者：重新取视频直链要用，和阅读页「重新下载视频」按钮取法一致。
  struct VideoSourceContext: Equatable {
    let platform: String?
    let sourceURL: String
    let author: String?
  }

  nonisolated static func videoSourceContext(for detail: HistoryDetailProjection) -> VideoSourceContext {
    let caption = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)
    let author = MarkdownNoteFrontmatter.parse(caption?.bodyText ?? "").author
    return .init(
      platform: caption?.platform ?? detail.snapshots.last?.platform,
      sourceURL: detail.snapshots.last?.sourceURL ?? detail.task.canonicalURL,
      author: author
    )
  }

  /// Agent 给已保存的记录补下视频（不管当前打开的是哪条）：本机文件真在就跳过；
  /// 不在就从原链接重新取直链、下载、挂回这条记录。下到的视频还没有转写稿时，
  /// 按「自动转写」开关排本机转写；不碰总结等付费步骤。同一个视频重下回来，原转写稿照旧有效。
  func redownloadVideoForAgent(
    taskID: TaskID,
    fetchDescriptor: @escaping @MainActor (VideoSourceContext) async throws -> MediaDescriptor
  ) async -> AgentVideoRedownloadOutcome {
    guard !isReadOnly else { return .failed("资料库现在只能看、不能改；重新打开汲作通常就能恢复。") }
    guard let detail = await loadStoredDetail(taskID: taskID) else { return .failed("记录不存在") }
    if hasLocalMediaFile(detail.media) { return .alreadyLocal }
    if let media = detail.media, ExternalMediaReference.isExternal(media) {
      return .failed("这条是本机导入的文件，原文件找不到了，没有网上链接可以重下；请在汲作里打开这条，用「重新定位」找回原文件。")
    }
    let descriptor: MediaDescriptor
    do {
      descriptor = try await fetchDescriptor(Self.videoSourceContext(for: detail))
    } catch let error as SessionMediaRefreshError {
      return .failed(error.userMessage)
    } catch {
      return .failed(SessionMediaRefreshError.networkOrParse.userMessage)
    }
    guard let media = CurrentCaptureMediaPreview.favoriteMedia(descriptor) else {
      return .failed(CurrentCaptureMediaPreview.favoriteUnavailableMessage(descriptor))
    }
    let snapshotID = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)?.id
      ?? detail.snapshots.last?.id ?? ContentSnapshotID()
    let asset: MediaAsset
    do {
      asset = try await downloadAndAttachMedia(media, taskID: taskID, snapshotID: snapshotID, pageURL: descriptor.pageURL)
    } catch let error as MediaDownloadError {
      return .failed(error.userMessage)
    } catch {
      return .failed("下载回来了但没能挂到这条记录上，请检查视频存储设置后重试。")
    }
    if selectedTaskID == taskID { revealAttachedMedia(asset, taskID: taskID) }
    guard let updated = await loadStoredDetail(taskID: taskID) else { return .downloaded(needsTranscription: false) }
    guard !VideoTranscriptScope(updated).hasCurrentTranscript else { return .downloaded(needsTranscription: false) }
    onNewCapturedVideoNeedsTranscription?(taskID)
    return .downloaded(needsTranscription: true)
  }

  /// 在线分离是否可用（模型库里配了带 diarize 的模型）。
  func isOnlineSpeakerDiarizationConfigured() async -> Bool {
    await onlineSpeakerDiarizer?.configuredProfile() != nil
  }

  /// 说话人改名：正文和分段一起换。
  func renameSpeaker(detail: HistoryDetailProjection, from old: String, to new: String) {
    guard let history, !isReadOnly,
          let transcript = LayeredSourceDocument.transcriptSnapshot(in: VideoTranscriptScope(detail)) else { return }
    let body = transcript.bodyText
    let renamed = SpeakerTranscript.renaming(old, to: new, in: body)
    guard renamed != body else { return }
    do {
      try history.updateSnapshotBodyText(
        taskID: detail.task.id, snapshotID: transcript.id, bodyText: renamed,
        updatedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
      )
      let paragraphs = SpeakerTranscript.renaming(old, to: new, in: transcriptParagraphs(snapshotID: transcript.id))
      try history.transcriptParagraphStore?.saveTranscriptParagraphs(paragraphs, snapshotID: transcript.id.rawValue)
      refreshDetailAfterTranscription(taskID: detail.task.id)
      offerToRememberName(new, taskID: detail.task.id)
    } catch {
      speakerDiarizationTaskID = detail.task.id
      speakerDiarizationState = .failed("没能保存新名字，请重试。")
    }
  }

  func dismissSpeakerDiarizationFailure() {
    if case .failed = speakerDiarizationState { speakerDiarizationState = .idle }
  }

  func transcriptParagraphs(snapshotID: ContentSnapshotID) -> [TranscriptParagraph] {
    guard let store = history?.transcriptParagraphStore else { return [] }
    return (try? store.loadTranscriptParagraphs(snapshotID: snapshotID.rawValue)) ?? []
  }

  /// 打开详情时用。分段已经在后台读完；对得上就不要再在主线程上把整篇分段捞一遍。
  func transcriptParagraphsForOpenedDetail(snapshotID: ContentSnapshotID) -> [TranscriptParagraph] {
    if preloadedTranscriptParagraphSnapshotID == snapshotID {
      return preloadedTranscriptParagraphs
    }
    return transcriptParagraphs(snapshotID: snapshotID)
  }

  private(set) var preloadedTranscriptParagraphs: [TranscriptParagraph] = []
  private(set) var preloadedTranscriptParagraphSnapshotID: ContentSnapshotID?
  private(set) var preloadedReformatRecord: TaskReformatRecord?
  private(set) var preloadedReformatTaskID: TaskID?

  private var history: HistoryApplicationService?
  /// 笔记写作窗口要读写同一个历史库，而不是另开一份连接。
  var historyService: HistoryApplicationService? { history }
  private var hasConfiguredHistory = false
  private var nextCursor: HistoryPageCursor?
  /// 还有没加载的下一页。博主作品页的瀑布流要等数据齐了再分列。
  var hasMoreListPages: Bool { nextCursor != nil }
  private var creatorNextCursor: CreatorPageCursor?
  @ObservationIgnored private var creatorPageTask: Task<Void, Never>?
  @ObservationIgnored private var creatorSearchTask: Task<Void, Never>?
  /// Last creator focused in this session (directory or sidebar). Survives leaving the directory.
  private var sessionDirectoryCreatorID: CreatorID?
  @ObservationIgnored private var configurationGeneration = UUID()
  private var listRequestID = UUID()
  private var detailRequestID = UUID()
  private var deleteRequestID = UUID()
  private var exportRequestID = UUID()
  private var styledExportToken = UUID()
  private(set) var pendingDeletionTaskIDs: Set<TaskID> = []
  private(set) var pendingProtectedDeletionTaskIDs: Set<TaskID> = []
  /// 「这一次删除是不是彻底删除」在**弹确认框的那一刻**就定下来。
  ///
  /// 以前它是在点「确认」时才读 `selectedScope`，而确认框是可以跨作用域停留的：
  /// 在回收站里点了「彻底删除」→ 确认框弹出 → 左侧栏切到「全部」→ 回确认框点确认，
  /// 这一次就走成了「移到回收站」（什么都没删）；反方向更糟——普通列表里点
  /// 「移到回收站」、切到回收站再确认，会把可恢复的删除执行成**不可恢复的彻底删除**。
  /// 要删哪些 id 早就是冻结的（`pendingDeletionTaskIDs`），只有这一个标志没冻结。
  private(set) var pendingDeletionIsPermanent = false
  @ObservationIgnored private var pageTask: Task<Void, Never>?
  @ObservationIgnored private var detailTask: Task<Void, Never>?
  @ObservationIgnored private var imageBackfillTask: Task<Void, Never>?
  private var imageBackfillAttemptedSnapshotIDs: Set<ContentSnapshotID> = []
  @ObservationIgnored private var deleteTask: Task<Void, Never>?
  @ObservationIgnored private var exportTask: Task<Void, Never>?
  @ObservationIgnored private var styledExportTask: Task<Void, Never>?
  @ObservationIgnored private var faviconTask: Task<Void, Never>?
  @ObservationIgnored private var browserDeclaredFaviconTasks: [TaskID: Task<Void, Never>] = [:]
  @ObservationIgnored private var tagsTask: Task<Void, Never>?
  @ObservationIgnored private var navigationCountsTask: Task<Void, Never>?
  @ObservationIgnored private var tagMutationTask: Task<Void, Never>?
  @ObservationIgnored private var searchTask: Task<Void, Never>?
  @ObservationIgnored private var transcriptionTask: Task<Void, Never>?
  @ObservationIgnored private var imageTextRecognitionTask: Task<Void, Never>?
  private var imageTextRecognitionRequestID = UUID()
  private var transcriptionRequestID = UUID()
  private var pendingTranscriptionContext: TranscriptionContext?
  private var pendingRemoteTranscriptionContext: RemoteTranscriptionContext?
  private var pendingOnlineTranscriptionContext: PendingOnlineTranscriptionContext?
  @ObservationIgnored private var transcriptTidyTask: Task<Void, Never>?
  private var transcriptTidyRequestID = UUID()
  private var pendingTranscriptTidyContext: PendingTranscriptTidyContext?
  private var cleanupRetryAttemptID: String?
  private var localMediaLease: SecurityScopedURLLease?
  private var mcpTranscriptionLease: SecurityScopedURLLease?

  init(
    imageCache: GitHubREADMEImageCache? = nil,
    imageResources: (any SafeResourceFetching)? = nil,
    mediaStore: LocalMediaStore? = nil,
    mediaDownloader: VideoMediaDownloader? = nil,
    mediaDownloadOperation: (@Sendable (
      _ media: CaptureMedia,
      _ taskID: TaskID,
      _ snapshotID: ContentSnapshotID,
      _ pageURL: String?
    ) async throws -> MediaAsset)? = nil,
    faviconCache: WebsiteFaviconCache? = nil,
    faviconResources: (any SafeResourceFetching)? = nil,
    videoTranscriber: (any LocalVideoTranscribing)? = nil,
    subtitleReader: (any VideoSubtitleReading)? = nil,
    imageTextRecognizer: (any LocalImageTextRecognizing)? = nil,
    onlineAudioTranscriber: (any OnlineAudioTranscribing)? = nil,
    transcriptTidier: (any TranscriptTidying)? = nil,
    titleLocalizer: (any TitleLocalizing)? = nil,
    draftAgent: ClaudeCLIAgent? = nil,
    mindMapExtractor: (any MindMapExtracting)? = nil,
    transcriptionTempStore: TranscriptionTempStore? = nil,
    transcriptionAudioTrackURL: (@Sendable (String?, String) async -> String?)? = nil,
    livePlaybackTranscribe: (@Sendable (String, AsyncStream<Void>) -> AsyncThrowingStream<LocalVideoTranscriptionEvent, Error>)? = nil,
    startupTranscriptionCleanupFailure: String? = nil,
    onDiscardedTranscriptionAttempt: @escaping @Sendable () -> Void = {},
    nowMilliseconds: @escaping @Sendable () -> Int64 = {
      Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    }
  ) {
    self.imageCache = imageCache
    self.imageResources = imageResources
    self.mediaStore = mediaStore
    self.mediaDownloader = mediaDownloader
    self.mediaDownloadOperation = mediaDownloadOperation
    self.faviconCache = faviconCache
    self.faviconResources = faviconResources
    self.videoTranscriber = videoTranscriber
    self.subtitleReader = subtitleReader
    self.imageTextRecognizer = imageTextRecognizer
    self.onlineAudioTranscriber = onlineAudioTranscriber
    self.transcriptTidier = transcriptTidier
    self.titleLocalizer = titleLocalizer
    self.draftAgent = draftAgent
    self.mindMapExtractor = mindMapExtractor
    self.transcriptionTempStore = transcriptionTempStore
    self.transcriptionAudioTrackURL = transcriptionAudioTrackURL
    self.livePlaybackTranscribe = livePlaybackTranscribe
    transcriptionCleanupFailure = startupTranscriptionCleanupFailure
    self.onDiscardedTranscriptionAttempt = onDiscardedTranscriptionAttempt
    self.nowMilliseconds = nowMilliseconds
  }

  deinit { pageTask?.cancel(); detailTask?.cancel(); imageBackfillTask?.cancel(); deleteTask?.cancel(); exportTask?.cancel(); styledExportTask?.cancel(); faviconTask?.cancel(); browserDeclaredFaviconTasks.values.forEach { $0.cancel() }; tagsTask?.cancel(); navigationCountsTask?.cancel(); tagMutationTask?.cancel(); searchTask?.cancel(); creatorPageTask?.cancel(); creatorSearchTask?.cancel(); transcriptionTask?.cancel(); imageTextRecognitionTask?.cancel(); transcriptTidyTask?.cancel(); batchSummaryTask?.cancel(); batchTranslationTask?.cancel(); autoTitleLocalizationTask?.cancel(); autoPipelineTask?.cancel(); requestedActionTask?.cancel(); formCountsTask?.cancel() }

  var canDelete: Bool { history != nil && !isReadOnly && !selectedTaskIDs.isEmpty && !isDeleting }
  var canExport: Bool { history != nil && selectedTaskID != nil && !isPreparingExport }
  func canDelete(protectedTaskIDs: Set<TaskID>) -> Bool {
    guard canDelete else { return false }
    return !selectedTaskIDs.subtracting(protectedTaskIDs).isEmpty
  }
  func canDelete(protectedTaskID: TaskID?) -> Bool {
    canDelete(protectedTaskIDs: Set(protectedTaskID.map { [$0] } ?? []))
  }
  var canRetryList: Bool { history != nil && blockingErrorCode == nil }
  var canEditTags: Bool { history != nil && !isReadOnly && selectedTaskID != nil && !isDeleting }
  var canTranscribeVideo: Bool {
    history != nil && videoTranscriber != nil && !isReadOnly && detail?.media != nil
      && localMediaFileURL?.isFileURL == true && !transcriptionState.isActive
  }
  var canRecognizeImageText: Bool {
    imageTextRecognizer != nil && !localImageURLs.isEmpty && imageTextRecognitionState != .recognizing
  }

  var selectedTaskCount: Int { selectedTaskIDs.count }
  var pendingDeletionCount: Int { pendingDeletionTaskIDs.count }
  var pendingProtectedDeletionCount: Int { pendingProtectedDeletionTaskIDs.count }
  /// 确认框里的文案跟的是「这次要做什么」，不是「你现在在哪个作用域」。
  var isPermanentDeletion: Bool { pendingDeletionIsPermanent }
  var deletionConfirmationTitle: String {
    if isPermanentDeletion {
      return pendingDeletionCount == 1
        ? "彻底删除这条内容？"
        : "彻底删除选中的 \(pendingDeletionCount) 条？"
    }
    return pendingDeletionCount == 1
      ? "移到回收站？"
      : "把选中的 \(pendingDeletionCount) 条移到回收站？"
  }
  var deletionConfirmationActionTitle: String {
    isPermanentDeletion ? "彻底删除" : "移到回收站"
  }
  var deletionConfirmationMessage: String {
    var message: String
    if isPermanentDeletion {
      message = pendingDeletionCount == 1
        ? "此操作会从本机永久删除，无法撤销。"
        : "此操作会从本机永久删除这些内容，无法撤销。"
    } else {
      message = "移到回收站，\(HistoryTrashPolicy.retentionDays) 天后自动清理。"
    }
    if pendingProtectedDeletionCount > 0 {
      message += " 其中 \(pendingProtectedDeletionCount) 条正在生成，将被跳过。"
    }
    return message
  }

  func transcriptionState(for taskID: TaskID) -> TranscriptionUIState {
    transcriptionTaskID == taskID ? transcriptionState : .idle
  }

  func transcriptionText(for taskID: TaskID) -> String {
    transcriptionTaskID == taskID ? transcriptionText : ""
  }

  /// `transcriptionText` 唯一的写入口。两侧都非空的纯增长拍点只更新
  /// `liveTranscriptionText`（订阅它的是转写流式叶子视图）；首段文字、
  /// 清空和 final 整体替换会改变「空/非空」或全文内容，照常整体通知。
  /// 存储属性本身每次都更新，读取方（如转写后整理）拿到的始终是最新值。
  private func setTranscriptionText(_ value: String) {
    let isPureGrowth = !value.isEmpty && !transcriptionTextStorage.isEmpty
    if isPureGrowth {
      transcriptionTextStorage = value
    } else {
      transcriptionText = value
    }
    liveTranscriptionText.setText(value)
  }

  /// `onlineTranscriptionPreview` 唯一的写入口，规则同 setTranscriptionText：
  /// 有→有的更新只走叶子模型；nil↔非 nil 的边界（首段出现、终态清空）整体通知。
  private func setOnlineTranscriptionPreview(_ value: String?) {
    let isPureGrowth = value != nil && onlineTranscriptionPreviewStorage != nil
    if isPureGrowth {
      onlineTranscriptionPreviewStorage = value
    } else {
      onlineTranscriptionPreview = value
    }
    liveOnlineTranscriptionPreview.setText(value ?? "")
  }

  func imageTextRecognitionState(for taskID: TaskID) -> ImageTextRecognitionUIState {
    imageTextRecognitionTaskID == taskID ? imageTextRecognitionState : .idle
  }

  func recognizedImageText(for taskID: TaskID) -> String {
    imageTextRecognitionTaskID == taskID ? recognizedImageText : ""
  }

  func recognizeImageText() {
    guard let imageTextRecognizer, canRecognizeImageText, let taskID = selectedTaskID else {
      imageTextRecognitionState = .failed(LocalImageTextRecognitionError.noImages.userMessage)
      return
    }
    let urls = localImageURLs
    let requestID = UUID()
    imageTextRecognitionRequestID = requestID
    imageTextRecognitionTask?.cancel()
    imageTextRecognitionTaskID = taskID
    recognizedImageText = ""
    imageTextRecognitionState = .recognizing
    imageTextRecognitionTask = Task { [weak self] in
      do {
        let text = try await imageTextRecognizer.recognizeText(
          in: urls,
          languages: ["zh-Hans", "zh-Hant", "en-US"]
        )
        try Task.checkCancellation()
        guard let self,
              self.imageTextRecognitionRequestID == requestID,
              self.imageTextRecognitionTaskID == taskID else { return }
        self.recognizedImageText = text
        self.imageTextRecognitionState = .completed
      } catch is CancellationError {
        guard let self, self.imageTextRecognitionRequestID == requestID else { return }
        self.imageTextRecognitionState = .cancelled
      } catch let error as LocalImageTextRecognitionError {
        guard let self, self.imageTextRecognitionRequestID == requestID else { return }
        self.imageTextRecognitionState = error == .cancelled ? .cancelled : .failed(error.userMessage)
      } catch {
        guard let self, self.imageTextRecognitionRequestID == requestID else { return }
        self.imageTextRecognitionState = .failed(LocalImageTextRecognitionError.recognitionFailed.userMessage)
      }
    }
  }

  func cancelImageTextRecognition() {
    imageTextRecognitionRequestID = UUID()
    imageTextRecognitionTask?.cancel()
    imageTextRecognitionTask = nil
    imageTextRecognitionState = .cancelled
  }
  /// 过期时间解析在按钮可用性判定里，每次界面重求值都会走到；
  /// `ISO8601DateFormatter` 构造不便宜，缓存成静态。类是 @MainActor 的，
  /// 静态成员同为主线程隔离，只会在主线程使用。
  private static let expiryFractionalFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private static let expiryWholeSecondsFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
  }()

  func canTranscribeCurrentCapture(_ descriptor: MediaDescriptor, taskID: TaskID) -> Bool {
    guard selectedTaskID == taskID,
          detail?.task.id == taskID,
          !transcriptionState.isActive
    else { return false }
    return canTranscribeRemoteDescriptor(descriptor)
  }

  /// 临时转写对这个播放地址本身能不能做：不看当前选中的是哪条、通道忙不忙。
  /// 历史记录刷新地址后、Agent 转写不在打开的那条时，都只用这一半。
  func canTranscribeRemoteDescriptor(_ descriptor: MediaDescriptor) -> Bool {
    guard history != nil,
          videoTranscriber != nil,
          transcriptionTempStore != nil,
          !isReadOnly,
          descriptor.kind == .directFile || descriptor.kind == .hls,
          descriptor.transcriptionCapability != .unavailable,
          descriptor.durationSeconds.map({ $0 <= TranscriptionTempStore.maximumDurationSeconds }) ?? true,
          let rawURL = descriptor.ephemeralPlaybackURL,
          URL(string: rawURL)?.scheme?.lowercased() == "https"
    else { return false }
    guard let expiresAt = descriptor.expiresAt else { return true }
    guard let expiry = Self.expiryFractionalFormatter.date(from: expiresAt)
      ?? Self.expiryWholeSecondsFormatter.date(from: expiresAt) else { return false }
    return expiry > Date()
  }
  func canTranscribeCurrentCaptureOnline(_ descriptor: MediaDescriptor, taskID: TaskID, model: String?) -> Bool {
    guard history != nil,
          onlineAudioTranscriber != nil,
          !isReadOnly,
          selectedTaskID == taskID,
          detail?.task.id == taskID,
          descriptor.kind == .directFile || descriptor.kind == .hls,
          !transcriptionState.isActive,
          model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
          let rawURL = descriptor.ephemeralPlaybackURL,
          URL(string: rawURL)?.scheme?.lowercased() == "https"
    else { return false }
    guard let expiresAt = descriptor.expiresAt else { return true }
    guard let expiry = Self.expiryFractionalFormatter.date(from: expiresAt)
      ?? Self.expiryWholeSecondsFormatter.date(from: expiresAt) else { return false }
    return expiry > Date()
  }
  var hasActiveFilter: Bool {
    !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !selectedTagNormalizedNames.isEmpty
      || !selectedHosts.isEmpty
      || selectedCreatorID != nil
      || selectedScope != .all
      || selectedForm != nil
      || selectedCollectionID != nil
  }
  /// 侧栏里除作用域以外还挂着的筛选（来源、标签、博主、合集）。形式不算：它在列头，和侧栏是「且」的关系，
  /// 只看视频时「全部」仍然是选中的那一行（2026-10-12（Syc 定））。
  var hasCategoryFilter: Bool {
    !selectedHosts.isEmpty || !selectedTagNormalizedNames.isEmpty || selectedCreatorID != nil
      || selectedCollectionID != nil
  }
  /// 除标签以外的筛选（来源、博主、合集）。标签是叠在当前范围上的「且」：只选了标签时
  /// 侧栏的作用域行（全部 / 自有 / 外部…）仍然亮着，不然「在哪个范围里筛」没有着落
  /// （2026-10-12 走查 #5）。
  var hasNonTagCategoryFilter: Bool {
    !selectedHosts.isEmpty || selectedCreatorID != nil || selectedCollectionID != nil
  }
  var selectedCreator: CreatorSummary? { selectedCreatorSnapshot }
  var showsCreatorNeverAddedEmpty: Bool {
    isCreatorDirectoryActive
      && creatorDirectoryRows.isEmpty
      && !isLoadingCreatorPage
      && !creatorDirectoryLoadFailed
      && creatorSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  var showsCreatorNoMatchEmpty: Bool {
    isCreatorDirectoryActive
      && creatorDirectoryRows.isEmpty
      && !isLoadingCreatorPage
      && !creatorDirectoryLoadFailed
      && !creatorSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  var showsCreatorDirectoryFailure: Bool {
    isCreatorDirectoryActive && creatorDirectoryLoadFailed && creatorDirectoryRows.isEmpty
  }
  var isBrowsingCreatorDirectory: Bool {
    isCreatorDirectoryActive && !isReadingCreatorWorkInDirectory
  }
  /// 来源平台卡片图库：有平台筛选且不在博主目录/工作台时，列表不自动勾选首条。
  var isBrowsingPlatformGallery: Bool {
    !selectedHosts.isEmpty && !isCreatorDirectoryActive && !isWorkbenchActive
  }
  /// 来源页现在默认是三栏列表，卡片墙要点工具栏才进。只有真在卡片墙上时才不自动选中首条
  /// （卡片墙里选中 = 打勾批量）；列表模式和「全部」一样接住第一条。原来来源页一律不选，
  /// 进「X」右边是「从左边选一条内容」，进「全部」却直接打开（2026-10-01 走查）。由视图同步。
  var isPlatformCardViewActive = false {
    didSet {
      guard isPlatformCardViewActive != oldValue, isBrowsingPlatformGallery else { return }
      if isPlatformCardViewActive {
        if selectedTaskIDs.count == 1 { selectedTaskIDs = [] }
      } else if selectedTaskIDs.isEmpty, let first = rows.first?.taskID {
        selectedTaskID = first
      }
    }
  }
  private var suppressesAutomaticSelection: Bool {
    isBrowsingCreatorDirectory || (isBrowsingPlatformGallery && isPlatformCardViewActive)
  }
  /// Creator filter with no works — not a failed load and not a search miss.
  var showsCreatorZeroWorks: Bool {
    selectedCreatorID != nil
      && listState == .empty
      && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && selectedHosts.isEmpty
      && selectedTagNormalizedNames.isEmpty
  }
  func faviconImageURL(for row: HistoryRowProjection) -> URL? { faviconImageURLs[row.taskID] }
  func localCoverURL(for taskID: TaskID, matching coverURL: String?) async -> URL? {
    let trimmed = coverURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmed.isEmpty {
      return await imageCache?.localImageURL(taskID: taskID, matchingRemoteURL: trimmed)
    }
    // 网格每张卡上屏都走这里；查库放到仓储 worker，不在主线程同步读。
    guard let history, let mediaStore else { return nil }
    guard let asset = await worker.mediaAsset(history, taskID: taskID) else { return nil }
    // 本机导入的视频引用原文件：从书签找到它，登记后交给封面加载器取首帧。
    if ExternalMediaReference.isExternal(asset) {
      guard let url = try? mediaStore.resolveExternalReference(asset).url,
            LocalFileImportReader.videoExtensions.contains(url.pathExtension.lowercased())
      else { return nil }
      WorkThumbnailLoader.admitReferencedVideo(url)
      return url
    }
    guard asset.fileBookmark == nil else { return nil }
    if let url = mediaStore.containedInternalMediaURL(relativePath: asset.relativePath) { return url }
    // 视频已被清理：交出原路径，`WorkThumbnailLoader.videoPoster` 会改读清理前存下的封面。
    let expected = mediaStore.absoluteURL(relativePath: asset.relativePath)
    return WorkThumbnailLoader.savedPosterFileURL(forVideo: expected) != nil ? expected : nil
  }

  /// Poster source for video rows that never stored `cover_image`. Only this
  /// task's hashed file under Application Support `Media/`.
  func localInternalMediaURL(for taskID: TaskID) -> URL? {
    guard let history, let mediaStore else { return nil }
    guard let asset = try? history.mediaAsset(taskID: taskID), asset.fileBookmark == nil else { return nil }
    return mediaStore.containedInternalMediaURL(relativePath: asset.relativePath)
  }
  /// 侧栏每个平台一个代表图标。原来每次求值都对全部已加载行做平台归一化
  /// （平台数 × 行数次字符串处理，每个按键一遍）；现在按平台缓存首个命中，
  /// 行或图标变化时整表清空重建。
  @ObservationIgnored private var platformFaviconTable: [String: (url: URL, taskID: TaskID)] = [:]
  @ObservationIgnored private var platformFaviconTableStamp: (rows: Int, favicons: Int) = (-1, -1)
  func platformFavicon(forHost host: String) -> (url: URL, taskID: TaskID)? {
    let stamp = (rows.count, faviconImageURLs.count)
    if stamp != platformFaviconTableStamp {
      var table: [String: (url: URL, taskID: TaskID)] = [:]
      for row in rows {
        guard let url = faviconImageURLs[row.taskID] else { continue }
        let canonical = HistoryPlatformRegistry.canonicalHost(for: row.host)
        if table[canonical] == nil { table[canonical] = (url, row.taskID) }
      }
      platformFaviconTable = table
      platformFaviconTableStamp = stamp
    }
    return platformFaviconTable[HistoryPlatformRegistry.canonicalHost(for: host)]
  }

  func beginBootstrapLoading() {
    guard history == nil, blockingErrorCode == nil else { return }
    listState = .loading
    setDetailState(.loading)
  }

  func configure(
    history: HistoryApplicationService?,
    isReadOnly: Bool,
    unavailableCode: StorageErrorCode?,
    readOnlyReason: RepositoryRecoveryReason? = nil,
    readOnlyRecoveryHint: String? = nil
  ) {
    invalidateDistillCache()
    if hasConfiguredHistory,
       history?.storageIdentity == self.history?.storageIdentity,
       self.isReadOnly == isReadOnly,
       blockingErrorCode == unavailableCode,
       historyReadOnlyReason == (isReadOnly ? readOnlyReason : nil),
       historyReadOnlyRecoveryHint == (isReadOnly ? readOnlyRecoveryHint : nil) {
      return
    }
    hasConfiguredHistory = true
    configurationGeneration = UUID()
    pageTask?.cancel(); detailTask?.cancel(); imageBackfillTask?.cancel(); deleteTask?.cancel(); faviconTask?.cancel(); browserDeclaredFaviconTasks.values.forEach { $0.cancel() }; browserDeclaredFaviconTasks = [:]; tagsTask?.cancel(); navigationCountsTask?.cancel(); tagMutationTask?.cancel(); searchTask?.cancel(); creatorPageTask?.cancel(); creatorSearchTask?.cancel(); transcriptionTask?.cancel(); imageTextRecognitionTask?.cancel(); invalidateExportPreparation()
    imageBackfillAttemptedSnapshotIDs = []
    self.history = history; self.isReadOnly = isReadOnly
    rebuildMaterialCards()
    historyReadOnlyReason = isReadOnly ? readOnlyReason : nil
    historyReadOnlyRecoveryHint = isReadOnly ? readOnlyRecoveryHint : nil
    blockingErrorCode = unavailableCode
    navigationStandInDetail = nil
    rows = []; selectedTaskIDs = []; detail = nil; localImageURLs = []; localMediaFileURL = nil; localMediaLease = nil; localMediaResolutionFailure = nil; localMediaOriginalMissing = nil; originalRelocationState = .idle; faviconImageURLs = [:]; nextCursor = nil
    availableTags = []; navigationCounts = .init(); selectedTagNormalizedNames = []; selectedHosts = []; selectedScope = .all; selectedForm = nil; searchText = ""
    formCountsTask?.cancel(); listFormCounts = []; formCountsBaseFilter = nil
    collectionsTask?.cancel(); selectedTaskCollectionsTask?.cancel()
    collections = []; selectedCollectionID = nil; selectedTaskCollectionIDs = []; collectionMembership = [:]; collectionPrompt = nil; collectionFeedback = nil
    selectedCreatorID = nil; selectedCreatorSnapshot = nil; isCreatorDirectoryActive = false; isReadingCreatorWorkInDirectory = false; sessionDirectoryCreatorID = nil; creatorDirectoryRows = []; creatorSearchText = ""; creatorFailure = nil; creatorNextCursor = nil; isLoadingCreatorPage = false; creatorDirectoryLoadFailed = false
    listErrorCode = nil; detailErrorCode = nil; deleteErrorCode = nil; tagErrorCode = nil
    pendingDeletionTaskIDs = []; pendingProtectedDeletionTaskIDs = []; pendingDeletionIsPermanent = false
    isDeleteConfirmationPresented = false; isDeleteFailurePresented = false; isProtectedDeletionAlertPresented = false
    isDeleteOutcomePresented = false; deleteOutcomeTitle = ""; deleteOutcomeMessage = ""
    isLoadingNextPage = false; isDeleting = false
    batchSummaryTask?.cancel(); batchSummaryTask = nil; batchSummaryProgress = nil
    autoTitleLocalizationTask?.cancel(); autoTitleLocalizationTask = nil
    autoTitleLocalizationQueue = []; autoTitleLocalizationQueuedTaskIDs = []
    titleBackfillTaskIDs = []; titleBackfillCandidates = []; titleBackfillState = .idle
    batchTranslationTask?.cancel(); batchTranslationTask = nil; batchTranslationProgress = nil
    autoPipelineTask?.cancel(); autoPipelineTask = nil
    autoPipelineQueue = []; autoPipelineQueuedTaskIDs = []; autoPipelineHandledTaskIDs = []
    pendingBatchSummaryPlan = nil; pendingBatchSummaryModelName = nil; isPreparingBatchSummary = false
    isBatchSummaryConfirmationPresented = false; isBatchSummaryOutcomePresented = false
    batchSummaryOutcomeMessage = ""
    pendingBatchTranslationPlan = nil; pendingBatchTranslationOutputLanguage = nil
    isPreparingBatchTranslation = false
    isBatchTranslationConfirmationPresented = false; isBatchTranslationOutcomePresented = false
    batchTranslationOutcomeMessage = ""
    transcriptionRequestID = UUID()
    transcriptionState = .idle; setTranscriptionText(""); transcriptionTaskID = nil; isTranscriptionModelConfirmationPresented = false; pendingTranscriptionContext = nil
    transcriptionUsesOnlineService = false
    isOnlineTranscriptionConfirmationPresented = false; pendingOnlineTranscriptionContext = nil
    imageTextRecognitionRequestID = UUID(); imageTextRecognitionState = .idle; recognizedImageText = ""; imageTextRecognitionTaskID = nil
    remoteMediaFavoriteState = .idle
    capturedMediaAutoSaveStates = [:]
    capturedMediaAutoSaveFailureMessage = ""
    isCapturedMediaAutoSaveFailurePresented = false
    isWorkbenchActive = false; pieces = []; selectedPieceID = nil
    selectedPiece = nil; pieceMaterials = []; workbenchFailure = nil
    topicCandidates = []; writingMethods = []; distilledCandidates = []
    hitPredictions = []
    guard history != nil else { listState = .failed; setDetailState(.idle); return }
    reload()
    // 侧栏那个「进行中 N」和列表右键的「加入工作台」都要用到这份列表，
    // 所以启动时就取一次，而不是等用户点进工作台。
    reloadPieces()
    runAutoTitleLocalizationQueueIfNeeded()
  }

  /// Drop any in-flight history page so a later completion cannot refill `rows`.
  private func invalidateInFlightListRequest() {
    pageTask?.cancel()
    pageTask = nil
    isLoadingNextPage = false
    listRequestID = UUID()
    nextCursor = nil
    listErrorCode = nil
  }

  private func discardVisibleList(state: HistoryListState) {
    invalidateInFlightListRequest()
    navigationStandInDetail = nil
    rows = []
    listState = state
    selectedTaskIDs = []
    detail = nil
    setDetailState(.idle)
  }

  func reload() {
    reload(preservingCurrentSelection: false)
  }

  /// 排队转写转好一条之后：看着「待转写」就重读列表（转好的那条自然消失），其它列表只刷新侧栏数字。
  func refreshAfterBacklogTranscription() {
    if selectedScope == .untranscribed {
      reload(preservingCurrentSelection: true)
    } else {
      reloadNavigationCounts()
    }
  }

  private func reload(preservingCurrentSelection: Bool, refreshesAggregates: Bool = true) {
    guard let history else { return }
    // Explicit navigation/reloads already use the current query. A queued search
    // must not reload page one later and cancel an in-flight next page.
    searchTask?.cancel()
    searchTask = nil
    let generation = configurationGeneration, requestID = UUID()
    let filter = listFilter
    let preservedSelection = preservingCurrentSelection ? selectedTaskIDs : nil
    listRequestID = requestID; pageTask?.cancel(); isLoadingNextPage = false
    listState = .loading; listErrorCode = nil; nextCursor = nil
    if refreshesAggregates { aggregatesRefreshPending = true }
    PerfProbe.mark("list.request")
    pageTask = Task { [weak self] in
      let result = await Task.detached(priority: .userInitiated) {
        Self.pageResult(history, cursor: nil, filter: filter)
      }.value
      guard !Task.isCancelled else { return }
      self?.receiveInitialPage(
        result,
        generation: generation,
        requestID: requestID,
        preservedSelection: preservedSelection
      )
      // 导航计数和标签清单等这一页到手再读：原来和这一页同时开读，十几条 COUNT
      // 抢同一个库，点一下侧栏要等的那一页被拖慢好几倍（2026-10-01 实测）。
      // 用标记而不是捕获的参数：这次被下一次（比如搜索）取消时，欠下的那次刷新留给下一页补上。
      if let self, self.aggregatesRefreshPending {
        self.aggregatesRefreshPending = false
        self.reloadAvailableTags(reloadsListIfSelectedTagsDisappear: false)
        self.reloadNavigationCounts()
      }
      self?.reloadFormCounts(for: filter, force: refreshesAggregates)
    }
  }
  @ObservationIgnored private var aggregatesRefreshPending = false
  @ObservationIgnored private var formCountsTask: Task<Void, Never>?
  /// 上一次数形式时的筛选（不含形式本身）。只换形式时不用重数：菜单里的数是「这一组里各有几条」。
  @ObservationIgnored private var formCountsBaseFilter: HistoryListFilter?

  /// 列头「显示」菜单的条数。和列表同一套 WHERE（`formCounts(filter:)`），等这一页到手再数，不抢列表那一下。
  private func reloadFormCounts(for filter: HistoryListFilter, force: Bool) {
    guard let history else { return }
    let base = filter.replacingForm(nil)
    guard force || base != formCountsBaseFilter else { return }
    formCountsBaseFilter = base
    let generation = configurationGeneration
    formCountsTask?.cancel()
    formCountsTask = Task { [weak self] in
      let counts = await Task.detached(priority: .utility) {
        try? history.formCounts(filter: base)
      }.value
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      if let counts {
        if counts != self.listFormCounts { self.listFormCounts = counts }
      } else {
        // 数不出来就下次再数；菜单仍有「全部」和当前选中的那一种。
        self.formCountsBaseFilter = nil
      }
    }
  }

  /// 离列表末尾还剩几条时就开始读下一页。原来要等最后一条露出来才读，滑到底
  /// 总要停下来看一圈转圈。
  static let nextPagePrefetchDistance = 12

  func loadNextPageIfNeeded(after row: HistoryRowProjection) {
    guard rows.suffix(Self.nextPagePrefetchDistance).contains(where: { $0.taskID == row.taskID }),
          let cursor = nextCursor, !isLoadingNextPage, let history else { return }
    let generation = configurationGeneration, requestID = listRequestID, filter = listFilter
    isLoadingNextPage = true; listErrorCode = nil
    pageTask = Task { [weak self] in
      let result = await Task.detached(priority: .userInitiated) {
        Self.pageResult(history, cursor: cursor, filter: filter)
      }.value
      guard !Task.isCancelled, let self else { return }
      if self.isListScrolling {
        self.deferNextPage(result, generation: generation, requestID: requestID)
      } else {
        self.receiveNextPage(result, generation: generation, requestID: requestID)
      }
    }
  }

  // MARK: 滑动中不并入下一页

  /// 列表正在滑动。由列表的滚动阶段回调写入；不参与观察，改它不重绘任何视图。
  @ObservationIgnored private var isListScrolling = false
  @ObservationIgnored private var deferredNextPage: (result: PageResult, generation: UUID, requestID: UUID)?
  @ObservationIgnored private var deferredNextPageFlush: Task<Void, Never>?
  /// 滑动一直不停时最多压这么久，免得末尾一直转圈。
  static let deferredNextPageMaximumDelay: Duration = .milliseconds(1_500)

  /// 下一页并进列表时，系统列表要把整张表重新比对一遍、给新行量高度，实测每次
  /// 卡 150ms 左右，而且几乎全是系统列表自己的开销（2026-09-24 采样：汲作代码只占
  /// 约 4ms）。放在滑动中间就是一下明显的顿挫，所以读回来的页先压着，等手停下来
  /// 再并进去。
  func setListScrolling(_ scrolling: Bool) {
    guard isListScrolling != scrolling else { return }
    isListScrolling = scrolling
    if !scrolling { flushDeferredNextPage() }
  }

  private func deferNextPage(_ result: PageResult, generation: UUID, requestID: UUID) {
    deferredNextPage = (result, generation, requestID)
    deferredNextPageFlush?.cancel()
    deferredNextPageFlush = Task { [weak self] in
      try? await Task.sleep(for: Self.deferredNextPageMaximumDelay)
      guard !Task.isCancelled else { return }
      self?.flushDeferredNextPage()
    }
  }

  private func flushDeferredNextPage() {
    deferredNextPageFlush?.cancel()
    deferredNextPageFlush = nil
    guard let pending = deferredNextPage else { return }
    deferredNextPage = nil
    receiveNextPage(pending.result, generation: pending.generation, requestID: pending.requestID)
  }

  /// Initial list failure reloads from scratch. Pagination failure retries only the
  /// next page (same `nextCursor` + last row) so already-loaded rows, selection, and
  /// scroll position stay put.
  func retryList() {
    guard canRetryList else { return }
    if listState == .loaded,
       listErrorCode != nil,
       nextCursor != nil,
       let last = rows.last {
      loadNextPageIfNeeded(after: last)
      return
    }
    reload()
  }
  func retryDetail() { loadDetailForSelection() }
  /// 打开指定的一条。选中要保住：原来重载列表第一页后，按「选中项必须在已加载的
  /// 行里」求交集，目标不在第一页（比如一个月前的记录）就被丢掉、改选第一条——
  /// `linkdigest://digest/<id>` 和 MCP 的 `jizuo_open` 都因此跳错（2026-09-24）。
  /// 详情按选中项直接读，不依赖它在不在列表已加载的那一段里。
  func reveal(taskID: TaskID) {
    selectedTaskID = taskID
    revealScrollTarget = taskID
    reload(preservingCurrentSelection: true)
  }

  func consumeRevealScrollTarget() { revealScrollTarget = nil }

  /// 列表后面还有没读的页（reveal 追目标行时用）。
  var hasMorePages: Bool { nextCursor != nil }

  func revealProfileImportResult(taskID: TaskID, batchID: UUID, itemID: UUID) {
    profileImportReturnTarget = .init(taskID: taskID, batchID: batchID, itemID: itemID)
    reveal(taskID: taskID)
  }

  func returnToProfileImportBatch() {
    guard let target = profileImportReturnTarget else { return }
    if isCreatorDirectoryActive { leaveCreatorWorkReading() }
    else {
      selectedTaskIDs = []
      detail = nil
      setDetailState(.idle)
    }
    profileImportScrollTarget = target.itemID
    profileImportReturnTarget = nil
  }

  func consumeProfileImportScrollTarget() {
    profileImportScrollTarget = nil
  }

  /// A committed profile item refreshes counts and visible rows, but an empty
  /// selection stays empty and an open article remains the open article.
  func handleProfileImportCompletion() {
    reload(preservingCurrentSelection: true)
    refreshSelectedCreator()
    if isCreatorDirectoryActive { reloadCreators() }
  }

  /// 从 `linkdigest://digest/<id>` 跳进来时的定位。
  ///
  /// 比普通 reveal 多做一件事：先把筛选清掉。外部链接指到的那条内容很可能
  /// 正被当前的标签、平台或搜索词滤在列表外，那样点进来会停在一个空列表上，
  /// 看着像链接坏了。
  func revealFromExternalLink(taskID: TaskID) {
    if hasActiveFilter || isCreatorDirectoryActive {
      searchText = ""
      selectedTagNormalizedNames = []
      selectedHosts = []
      selectedScope = .all
      selectedForm = nil
      selectedCollectionID = nil
      clearCreatorMode()
    }
    reveal(taskID: taskID)
  }

  /// 在当前可见列表里前后移动选中项，不用回左栏。offset -1 上一条、+1 下一条。
  /// 设 `selectedTaskID` 会经 didSet 自动加载详情，无需 reload。
  func selectAdjacent(offset: Int) {
    let order = navigationOrder
    guard let index = currentRowIndex(in: order) else { return }
    let target = index + offset
    guard order.indices.contains(target) else { return }
    selectedTaskID = order[target]
  }

  var canSelectPrevious: Bool { adjacentRowExists(offset: -1) }
  var canSelectNext: Bool { adjacentRowExists(offset: 1) }

  /// 卡片墙按点赞、发布时间重排过时，屏幕上的顺序和 rows 不同：
  /// 「下一条」得按看到的顺序走，原来按点赞排完再按 ⌘↓ 会跳来跳去（2026-10-01 走查）。
  /// 由卡片墙写入；离开来源时清掉。
  @ObservationIgnored var galleryDisplayOrder: [TaskID]?

  private var navigationOrder: [TaskID] {
    if isBrowsingPlatformGallery, let galleryDisplayOrder { return galleryDisplayOrder }
    return rows.map(\.taskID)
  }

  private func currentRowIndex(in order: [TaskID]) -> Int? {
    guard let current = selectedTaskID else { return nil }
    return order.firstIndex(of: current)
  }

  private func adjacentRowExists(offset: Int) -> Bool {
    let order = navigationOrder
    guard let index = currentRowIndex(in: order) else { return false }
    return order.indices.contains(index + offset)
  }

  /// 实时流攒够多少字才做语种判断。
  ///
  /// 太早判会拿半个词去比对，太晚判则乱码已经铺满屏幕。判据要求至少 12 个字符
  /// 才肯下结论，这里留出数倍余量。
  static let livePlaybackLanguageProbeCharacters = 60

  /// 给用户看的语言名。错误提示里出现 `zh_CN` 这种标识没有意义。
  static func languageName(forLocaleIdentifier locale: String) -> String {
    switch CapturedContentLanguage.expectedScript(forLocaleIdentifier: locale) {
    case .chinese: return "中文"
    case .latin: return "英文"
    case .japanese: return "日文"
    case .korean: return "韩文"
    case nil: return "所选语言"
    }
  }

  /// 猜错时按顺序试的候选。英文排在中文前面：出问题的方向几乎总是
  /// 「中文配文 + 英文视频」，先试 en_US 能让最常见的一类内容一次命中。
  static let speechLocaleProbeFallbacks = ["en_US", "zh_CN"]

  /// 听写语言的**起点**猜测，跟配文走，不跟设置里的目标语言走。
  ///
  /// 只是猜测：配文语言和视频语言常常是两回事，所以调用方必须再经
  /// `detectLocale` 用音频本身验一遍，不能直接拿它去转写。
  private static func speechLocaleIdentifier(for detail: HistoryDetailProjection) -> String {
    let caption = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)
      .map(LayeredSourceDocument.body(of:))
      ?? detail.snapshots.last.map(LayeredSourceDocument.body(of:))
      ?? ""
    return CapturedContentLanguage.speechLocaleIdentifier(in: caption)
  }

  // MARK: - 时间码跳转

  /// 一次跳转请求。
  ///
  /// 带 `id` 是为了让**重复点击同一个时间码**也能触发：只比秒数的话，第二次
  /// 点击值没变，`onChange` 不会响应，表现成「点了没反应」。
  struct MediaSeekRequest: Equatable {
    let id = UUID()
    let seconds: Double
  }

  /// 阅读区点了时间码；播放器那侧监听它。
  ///
  /// 走 ViewModel 中转而不是直接持有播放器：播放器是播放视图的 `@State`，
  /// 阅读区够不到它，而这个 ViewModel 本来就是两边共享的。
  private(set) var mediaSeekRequest: MediaSeekRequest?

  func requestTranscriptSeek(taskID: TaskID, milliseconds: Int) {
    guard detail?.task.id == taskID else { return }
    requestMediaSeek(toSeconds: Double(max(0, milliseconds)) / 1000)
  }

  func requestMediaSeek(toSeconds seconds: Double) {
    guard seconds.isFinite, seconds >= 0 else { return }
    mediaSeekRequest = MediaSeekRequest(seconds: seconds)
  }

  // MARK: - 画面字幕

  /// 校对进度文案，例如「已校对 3/18 段」。长稿要跑几分钟，没有它界面上
  /// 只有一句「正在整理…」，看不出是在跑还是卡住了。
  private(set) var transcriptTidyProgress: String?
  /// 这次校对大约要多少秒（按段数估），给提示条用。
  private(set) var transcriptTidyEstimatedSeconds: Int?
  /// 按这次实际速度算出来的剩余秒数；第一段落地前为 nil，界面先用开跑前的估计。
  private(set) var transcriptTidyRemainingSeconds: Int?

  /// 校对进行中的「停止」：原来长稿一旦开始就停不下来（2026-10-01 体检）。
  /// 取消后校对器尽快停，已发出的那几段不再等结果；原稿不受影响。
  func cancelTranscriptTidy() {
    guard transcriptTidyState.isActive else { return }
    transcriptTidyTask?.cancel()
    transcriptTidyState = .cancelled
    transcriptTidyProgress = nil
  }

  /// 字幕和听写各自一条状态。共用一条会让「读字幕」把听写按钮也变成进行中，
  /// 而它们本就是两条独立来源，可以先后跑、也可以只跑其中一条。
  private(set) var subtitleState: TranscriptionUIState = .idle
  private(set) var subtitleProgress: String?
  @ObservationIgnored private var subtitleTask: Task<Void, Never>?
  private var subtitleTaskID: TaskID?

  func subtitleState(for taskID: TaskID) -> TranscriptionUIState {
    subtitleTaskID == taskID ? subtitleState : .idle
  }

  /// 这条记录已经读到过画面字幕。
  func hasBurnedInSubtitles(taskID: TaskID) -> Bool {
    guard let detail, detail.task.id == taskID else { return false }
    return LayeredSourceDocument.subtitleSnapshot(in: detail.snapshots) != nil
  }

  func canReadBurnedInSubtitles(taskID: TaskID) -> Bool {
    history != nil
      && subtitleReader != nil
      && !isReadOnly
      && detail?.task.id == taskID
      && localMediaFileURL?.isFileURL == true
      && !subtitleState.isActive
  }

  /// 从画面里读烧录字幕，作为独立的一层落库。
  ///
  /// 手动触发而不是自动：烧录字幕并非总存在，很多视频跑完几十秒只换来一句
  /// 「没读到」。它一旦存在质量却很高（多半是人工翻译的成品），所以值得给
  /// 一个明确的入口，而不是替用户决定每条视频都试一遍。
  ///
  /// 落库走 `acceptCapture` 追加一条快照，**不碰**听写那套 attempt/媒体状态：
  /// 两条来源互不覆盖，读了字幕不该让听写按钮消失，反之亦然。
  func requestBurnedInSubtitles(taskID: TaskID) {
    guard canReadBurnedInSubtitles(taskID: taskID),
          let detail, detail.task.id == taskID,
          let history,
          let reader = subtitleReader,
          let fileURL = localMediaFileURL,
          let latest = detail.snapshots.last else {
      subtitleTaskID = taskID
      subtitleState = .failed("找不到可读取字幕的本机视频。")
      return
    }
    subtitleTask?.cancel()
    subtitleTaskID = taskID
    subtitleProgress = nil
    subtitleState = .transcribing

    let title = latest.title
    let platform = detail.media?.platform ?? latest.platform
    let sourceURL = latest.sourceURL
    // 进度回调在这里定义、而不是写进下面的 Task 闭包里：那样等于在一个已经
    // `[weak self]` 捕获过的闭包里再捕获一次 self，Swift 6 的并发检查会直接拒绝。
    let reportProgress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
      Task { @MainActor in
        guard let self, self.subtitleTaskID == taskID else { return }
        self.subtitleProgress = "已扫描 \(done)/\(total) 帧"
      }
    }
    subtitleTask = Task { [weak self] in
      do {
        let cues = try await reader.readSubtitles(
          fileURL: fileURL,
          languages: ["zh-Hans", "en-US"],
          progress: reportProgress
        )
        try Task.checkCancellation()
        guard let self, self.subtitleTaskID == taskID else { return }
        guard !cues.isEmpty else {
          self.subtitleProgress = nil
          self.subtitleState = .failed("这段视频里没有读到烧录字幕。")
          return
        }
        let text = BurnedInSubtitles.markdown(from: cues)
        let now = self.nowMilliseconds()
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(now) / 1_000))
        let document = CapturedDocument(
          createdAt: stamp,
          origin: .burnedInSubtitles,
          url: sourceURL,
          title: title,
          platform: platform,
          method: "vision_ocr",
          text: text,
          completeness: "complete",
          capturedAt: stamp,
          sourceLabel: "画面字幕"
        )
        do {
          _ = try history.acceptCapture(.init(document: document, receivedAtMilliseconds: now))
        } catch {
          self.subtitleProgress = nil
          // 把**真实**错误带出来。
          //
          // 这里原本无论什么错都报「库里可能已存在同样的字幕」——那是一句猜测，
          // 而真实原因是新来源没登记进落库的 origin 白名单，字幕一条都没存进去。
          // 猜测式的错误文案比没有文案更糟：它把人引向完全错误的方向。
          // 真实错误进日志，界面只说人话（2026-10-01：原来把 \(error) 原样拼进界面）。
          AppLog.error(.storage, "subtitle_save_failed", code: "SUBTITLE_SAVE_FAILED", ["error": String(describing: error)])
          self.subtitleState = .failed("字幕没有保存，请重试。")
          return
        }
        self.subtitleProgress = nil
        self.subtitleState = .completed
        self.refreshDetailAfterTranscription(taskID: taskID)
      } catch is CancellationError {
        guard let self, self.subtitleTaskID == taskID else { return }
        self.subtitleProgress = nil
        self.subtitleState = .cancelled
      } catch {
        guard let self, self.subtitleTaskID == taskID else { return }
        self.subtitleProgress = nil
        self.subtitleState = .failed("读取画面字幕失败，请重试。")
      }
    }
  }

  func cancelBurnedInSubtitles() {
    subtitleTask?.cancel()
    subtitleTask = nil
  }

  enum MCPTranscriptionStart: Equatable {
    /// 当前视频已有转写稿，没有重新转。
    case alreadyTranscribed
    /// 用本机视频文件转。
    case localFile
    /// 本机没有视频：从原链接换最新地址，临时下载转写，转完删掉，不进媒体库。
    case refreshedLink
  }

  /// Agent requests use an explicit record and never replace an active transcription.
  /// 已经转写过的直接返回，除非 `force`；本机没有视频时能刷新地址就临时转写，不要求先下载。
  @discardableResult
  func startMCPTranscription(
    taskID: TaskID,
    force: Bool = false,
    refreshLink: VideoDescriptorFetch? = nil
  ) throws -> MCPTranscriptionStart {
    guard !transcriptionState.isActive else { throw MCPFailure("busy", "已有转写任务正在执行") }
    guard let history else { throw MCPFailure("not_ready", "视频服务尚未就绪") }
    let value = try history.detail(taskID: taskID)
    if !force, VideoTranscriptScope(value).hasCurrentTranscript { return .alreadyTranscribed }
    if let refreshLink, canTranscribeViaRefreshedLink(value) {
      automaticallyTranscribedTaskIDs.remove(value.task.id)
      guard startRefreshedRemoteTranscription(detail: value, fetchDescriptor: refreshLink) else {
        throw MCPFailure("busy", "已有转写任务正在执行")
      }
      return .refreshedLink
    }
    guard let media = value.media else {
      throw MCPFailure("media_required", "这条没有本机视频，原链接所在平台也不能重新获取播放地址（目前支持 X、抖音、B 站）；请先用jizuo_download_videos下载，再转写")
    }
    guard let mediaStore else { throw MCPFailure("not_ready", "视频服务尚未就绪") }
    guard let lease = try? mediaStore.resolve(media) else {
      throw MCPFailure("media_file_missing", ExternalMediaReference.isExternal(media)
        ? "本机导入的原文件找不到了，请在汲作里打开这条，用「重新定位」找回原文件"
        : "本机视频文件不在了（被容量上限或转写后清理删掉，或所在的外置盘没接上），请先用jizuo_download_videos重新下载")
    }
    // Keep the security-scoped lease alive throughout the asynchronous transcription.
    mcpTranscriptionLease = lease
    automaticallyTranscribedTaskIDs.remove(value.task.id)
    guard beginLocalTranscription(detail: value, fileURL: lease.url, origin: .agent) else {
      mcpTranscriptionLease = nil
      throw MCPFailure("transcription_unavailable", "转写未启动，请在汲作检查模型和视频状态")
    }
    return .localFile
  }

  func requestTranscription() {
    transcriptionUsesOnlineService = false
    guard let detail, let fileURL = localMediaFileURL else {
      transcriptionState = .failed("找不到可转写的本机视频。")
      return
    }
    automaticallyTranscribedTaskIDs.remove(detail.task.id)
    beginLocalTranscription(detail: detail, fileURL: fileURL, origin: .manualSingle)
  }

  // MARK: 本机导入后批量转写

  /// 自动转写被别的转写顶掉时的说法；队列按这句识别「被打断」，不当作确定失败。
  static let transcriptionInterruptedMessage = "被另一次转写打断了，可以在条目里重新转写。"

  /// 由「自动转写」队列转写的任务：转完不进自动校对（校对要花钱，批量路径不自动触发）。
  /// 判断留在这一层，不靠界面层的 onChange 去猜。
  private(set) var automaticallyTranscribedTaskIDs: Set<TaskID> = []

  enum ImportedMediaTranscriptionOutcome: Equatable {
    case completed
    /// 之前已经转写过，这次跳过。
    case alreadyTranscribed
    case failed(String)
    case cancelled
  }

  /// 「导入后转写」队列里的一条：和手动点「转写」走同一条本机转写（Apple 听写，免费、不上传）
  /// 状态机，不另造转写器，也不会调用任何在线或付费模型、不自动总结。
  ///
  /// 转写通道同一时刻只有一条：通道忙（用户正在手动转写别的）就等它空出来。
  /// 等「下载听写模型」确认时一直等用户选，不替用户做决定。调用方取消（点「停止」）时，
  /// 只停自己这一条，不碰别人发起的转写。
  ///
  /// 传了 `refreshLink` 时（Agent 批量转写），本机没有视频但原链接能刷新地址的条目走临时转写：
  /// 视频转完即删，不进媒体库。自动转写队列不传，行为不变。
  func transcribeImportedMedia(
    taskID: TaskID,
    automatic: Bool = false,
    refreshLink: VideoDescriptorFetch? = nil
  ) async -> ImportedMediaTranscriptionOutcome {
    // 自动队列转出来的稿子不接着调用付费的「自动校对」；换成手动转写再清掉这个记号。
    if automatic { automaticallyTranscribedTaskIDs.insert(taskID) } else { automaticallyTranscribedTaskIDs.remove(taskID) }
    guard history != nil, videoTranscriber != nil else {
      return .failed("本机转写现在用不了（需要 macOS 26 的本机听写）。")
    }
    guard !isReadOnly else { return .failed("历史记录当前为只读模式，不能保存转写结果。") }
    guard let initialDetail = await loadStoredDetail(taskID: taskID) else { return .failed("找不到这条记录。") }
    // 只看**当前视频**的转写：作者换过视频时，旧视频的稿子不算「已经转写过」。
    if VideoTranscriptScope(initialDetail).hasCurrentTranscript { return .alreadyTranscribed }
    // 通道被别的转写占着：等它结束。
    _ = await waitFor(timeoutSeconds: 24 * 60 * 60) { !self.transcriptionState.isActive }
    if Task.isCancelled { return .cancelled }
    // 等通道期间库里可能变了：新视频落地，或同一条视频已被别的路径（自动管线）
    // 转好。按最新详情再判一次，避免把同一条视频转两遍。
    let detail = await loadStoredDetail(taskID: taskID) ?? initialDetail
    if VideoTranscriptScope(detail).hasCurrentTranscript { return .alreadyTranscribed }
    var lease: SecurityScopedURLLease?
    if let refreshLink, canTranscribeViaRefreshedLink(detail) {
      guard startRefreshedRemoteTranscription(detail: detail, fetchDescriptor: refreshLink) else {
        return .failed(Self.transcriptionInterruptedMessage)
      }
    } else {
      guard let media = detail.media else { return .failed("这条没有可转写的音视频。") }
      guard let mediaStore else { return .failed("本机转写现在用不了（需要 macOS 26 的本机听写）。") }
      do {
        lease = try mediaStore.resolve(media)
      } catch let error as ExternalMediaReferenceError {
        return .failed(error.userMessage)
      } catch {
        return .failed("找不到这条的音视频文件。")
      }
      guard let lease, beginLocalTranscription(detail: detail, fileURL: lease.url, autoDiarize: false) else {
        if case let .failed(message) = transcriptionState { return .failed(message) }
        return .failed("转写没能开始，请在条目里重试。")
      }
    }
    // 转写全程读的是原文件，租约要活到这一条结束。
    defer { withExtendedLifetime(lease) {} }
    _ = await waitFor(timeoutSeconds: 24 * 60 * 60) {
      self.transcriptionTaskID != taskID || !self.transcriptionState.isActive
        || (automatic && self.transcriptionState == .awaitingModelDownload)
    }
    if automatic, transcriptionTaskID == taskID, transcriptionState == .awaitingModelDownload {
      // 自动转写不替用户确认下载，也不能在后台干等 24 小时：收起确认框、留下原因，直接判失败。
      noteAutomaticModelDownloadNeeded()
      return .failed(Self.automaticModelDownloadNeededMessage)
    }
    if Task.isCancelled, transcriptionTaskID == taskID, transcriptionState.isActive {
      if transcriptionState == .awaitingModelDownload {
        cancelModelDownloadConfirmation()
      } else {
        cancelTranscription()
      }
      return .cancelled
    }
    guard transcriptionTaskID == taskID else { return .failed(Self.transcriptionInterruptedMessage) }
    switch transcriptionState {
    case .completed: return .completed
    case let .failed(message): return .failed(message)
    case .cancelled: return .cancelled
    default: return Task.isCancelled ? .cancelled : .failed("转写没有完成，请在条目里重试。")
    }
  }

  /// 浏览器代抓把视频落到本地后调用：只有「确实换过视频、当前视频还没转写」才排本机转写。
  ///
  /// 只排转写（和批量/手动重抓同一个入口），不重跑自动总结、脑图等付费步骤；
  /// 同一视频重下（同快照或同内容哈希）不会被 `videoChanged` 判成换视频。
  func enqueueAutomaticTranscriptionForNewlyCapturedVideo(taskID: TaskID) async {
    guard let detail = await loadStoredDetail(taskID: taskID) else { return }
    let scope = VideoTranscriptScope(detail)
    guard scope.videoChanged, !scope.hasCurrentTranscript else { return }
    onNewCapturedVideoNeedsTranscription?(taskID)
  }

  /// App 接到「浏览器重抓了新视频」后把它接到本机转写队列；由 App 注入。
  @ObservationIgnored var onNewCapturedVideoNeedsTranscription: (@MainActor (TaskID) -> Void)?

  // MARK: 重新定位原文件

  /// 阅读页「重新定位…」选好新位置后调用：核对是同一份内容，再把新书签写回媒体记录
  /// （同一 task + 内容哈希走 UPDATE，转写状态、转写文字都不动），然后重新载入这条。
  func relocateOriginalMedia(to fileURL: URL) {
    guard let history, let mediaStore, !isReadOnly,
          let detail, let media = detail.media, ExternalMediaReference.isExternal(media)
    else { return }
    let taskID = detail.task.id
    originalRelocationState = .verifying
    Task { [weak self, worker] in
      let result: Result<MediaAsset, ExternalMediaReferenceError> = await Task.detached(priority: .userInitiated) {
        do { return .success(try mediaStore.relocatedExternalReference(media, to: fileURL)) }
        catch let error as ExternalMediaReferenceError { return .failure(error) }
        catch { return .failure(.unreadable) }
      }.value
      guard let self else { return }
      switch result {
      case let .success(updated):
        let saved = await worker.attachRelocatedMedia(history, asset: updated)
        guard saved else {
          self.originalRelocationState = .failed("新位置没能保存到资料库，请检查存储后重试。")
          return
        }
        self.originalRelocationState = .idle
        if self.selectedTaskID == taskID { self.loadDetailForSelection() }
      case let .failure(error):
        self.originalRelocationState = .failed(error.userMessage)
      }
    }
  }

  /// 手动按钮和自动队列共用同一条本机转写状态机。输入显式带 detail/fileURL，
  /// 后台处理另一条任务时不需要篡改用户当前选中的详情。
  @discardableResult
  private func beginLocalTranscription(
    detail: HistoryDetailProjection,
    fileURL: URL,
    autoDiarize: Bool = true,
    origin: TranscriptionOrigin = .batchOrQueue
  ) -> Bool {
    transcriptionUsesOnlineService = false
    guard let history, let videoTranscriber else {
      transcriptionState = .failed("找不到可转写的本机视频。")
      return false
    }
    guard !isReadOnly else {
      transcriptionState = .failed("历史记录当前为只读模式，不能保存转写结果。请恢复可写存储后重试。")
      return false
    }
    guard fileURL.isFileURL else {
      transcriptionState = .failed(LocalVideoTranscriptionError.invalidLocalFile.userMessage)
      return false
    }

    transcriptionTask?.cancel()
    let requestID = UUID()
    transcriptionRequestID = requestID
    guard let mediaID = detail.media?.id else {
      transcriptionState = .failed("找不到可转写的本机视频。")
      return false
    }
    transcriptionTaskID = detail.task.id
    setTranscriptionText("")
    transcriptionState = .checkingModel
    transcriptionTask = Task { [weak self, worker] in
      guard self?.transcriptionRequestID == requestID else { return }
      let began = await worker.beginTranscription(
        history,
        taskID: detail.task.id,
        mediaID: mediaID
      )
      guard case let .success(attempt) = began else {
        guard !Task.isCancelled, self?.transcriptionRequestID == requestID else { return }
        self?.transcriptionState = .failed("本机转写的进度没能更新，请稍后重试；一直不行就重新打开汲作。")
        return
      }
      let workspaceURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("linkdigest-transcription-\(UUID().uuidString)", isDirectory: true)
      try? FileManager.default.createDirectory(at: workspaceURL, withIntermediateDirectories: true)
      // 临时目录里会有抽出来的音轨。只有「等用户确认下载模型」这一条路把它交给
      // `pendingTranscriptionContext` 带走（确认后 runTranscription 的 defer 删、取消时
      // cancelModelDownloadConfirmation 删）；其余每条提前退出都在这里删掉。
      var handsOffWorkspace = false
      defer { if !handsOffWorkspace { try? FileManager.default.removeItem(at: workspaceURL) } }
      // 先听开头一小段确认语言。配文猜错时，Apple 的听写不是「差一点」而是
      // 整篇报废，且报废的稿子会一路流到翻译，看起来像是翻译坏了。
      let localeIdentifier = await videoTranscriber.detectLocale(
        fileURL: fileURL,
        workspaceURL: workspaceURL,
        preferred: Self.speechLocaleIdentifier(for: detail),
        fallbacks: Self.speechLocaleProbeFallbacks
      )
      var context = TranscriptionContext(
        taskID: detail.task.id,
        detail: detail,
        fileURL: fileURL,
        workspaceURL: workspaceURL,
        attempt: attempt,
        localeIdentifier: localeIdentifier
      )
      context.autoDiarize = autoDiarize
      context.origin = origin
      guard !Task.isCancelled, self?.transcriptionRequestID == requestID else {
        _ = await worker.updateTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: .none
        )
        self?.onDiscardedTranscriptionAttempt()
        return
      }
      self?.pendingTranscriptionContext = context
      let modelState = await videoTranscriber.modelState(localeIdentifier: context.localeIdentifier)
      guard !Task.isCancelled, self?.transcriptionRequestID == requestID else {
        _ = await worker.updateTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: .none
        )
        self?.onDiscardedTranscriptionAttempt()
        return
      }
      switch modelState {
      case .ready:
        // runTranscription 自己的 defer 负责删。
        handsOffWorkspace = true
        await self?.runTranscription(context: context, history: history, transcriber: videoTranscriber, requestID: requestID)
      case .requiresDownload:
        guard !Task.isCancelled, self?.transcriptionRequestID == requestID else { return }
        handsOffWorkspace = true
        self?.transcriptionState = .awaitingModelDownload
        self?.isTranscriptionModelConfirmationPresented = true
      case let .unavailable(error):
        guard self?.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: .failed
        )
        guard self?.transcriptionRequestID == requestID else { return }
        self?.transcriptionState = .failed(error.userMessage)
      }
    }
    return true
  }

  /// 下载确认里写明是哪种语言：原来一律写「会按视频配文判断中文或英文」，
  /// 用户不知道这次要下的是哪个模型、为什么要下（2026-09-24）。
  var transcriptionModelDownloadMessage: String {
    let locale = pendingTranscriptionContext?.localeIdentifier ?? pendingRemoteTranscriptionContext?.localeIdentifier
    let name = locale.map(Self.speechLanguageDisplayName(forLocaleIdentifier:)) ?? "所需语言"
    return "这段音频听起来是\(name)，需要先下载 Apple 的\(name)离线听写模型（占用一些本机空间）。模型准备好后，音频只在这台 Mac 上处理，不会上传。"
  }

  static func speechLanguageDisplayName(forLocaleIdentifier locale: String) -> String {
    switch CapturedContentLanguage.speechLanguageCode(forLocaleIdentifier: locale) {
    case "zh": "中文"
    case "en": "英文"
    case "ja": "日文"
    case "ko": "韩文"
    default: locale
    }
  }

  func requestRemoteTranscription(_ descriptor: MediaDescriptor, taskID: TaskID) {
    transcriptionUsesOnlineService = false
    guard let detail, detail.task.id == taskID, selectedTaskID == taskID else {
      transcriptionState = .failed("找不到可转写的当前视频。")
      return
    }
    guard !transcriptionState.isActive else { return }
    startRemoteTranscription(descriptor, detail: detail)
  }

  /// 视频不在本机时的转写函数签名：按原链接重新取一个播放地址。
  typealias VideoDescriptorFetch = @MainActor (VideoSourceContext) async throws -> MediaDescriptor

  /// 这条记录本机没有视频，但能从原链接重新取播放地址（X、抖音、B 站）。
  /// 本机导入的音视频不算：原文件丢了要「重新定位」，不能去网上找。
  func canTranscribeViaRefreshedLink(_ detail: HistoryDetailProjection) -> Bool {
    guard !hasLocalMediaFile(detail.media) else { return false }
    if let media = detail.media, ExternalMediaReference.isExternal(media) { return false }
    guard Self.isVideoRecord(detail) else { return false }
    let source = Self.videoSourceContext(for: detail)
    return SessionMediaRefreshService.canRefresh(platform: source.platform, sourceURL: source.sourceURL)
  }

  /// 「刷新地址再转写」按钮能不能点：转写服务在、可写、通道空闲。地址本身的检查要等取回来才做。
  var canStartRefreshedTranscription: Bool {
    history != nil && videoTranscriber != nil && transcriptionTempStore != nil
      && !isReadOnly && !transcriptionState.isActive
  }

  /// 这条原本是视频（不是纯文字推文、抖音图文）。本机有过视频记录的一定是；
  /// 没有的按来源认：抖音除图文帖都是视频，B 站都是，X 看封面是不是视频截帧。
  /// 判据与详情页「视频没下载下来」提示（`isUnsavedXVideo`、`isDouyinImagePostCapture`）一致。
  nonisolated static func isVideoRecord(_ detail: HistoryDetailProjection) -> Bool {
    if detail.media != nil { return true }
    guard let caption = LayeredSourceDocument.captionSnapshot(in: detail.snapshots) else { return false }
    switch caption.platform {
    case "douyin":
      return caption.bodyText.range(
        of: #"!\[[^\]]*\]\(https?://[^)]*douyinpic\.com/"#, options: .regularExpression
      ) == nil
    case "bilibili":
      return true
    case "x":
      return MarkdownNoteFrontmatter.parse(caption.bodyText).coverImage?.contains("video_thumb") == true
    default:
      return false
    }
  }

  /// 历史记录本机没有视频时点「转写」：先从原链接换一个最新播放地址，再走临时转写。
  /// 视频只落在这次转写的临时目录里，转完即删，不进媒体库，也不新增视频记录。
  func requestRefreshedRemoteTranscription(taskID: TaskID, fetchDescriptor: @escaping VideoDescriptorFetch) {
    guard let detail, detail.task.id == taskID, selectedTaskID == taskID else {
      transcriptionState = .failed("找不到可转写的当前视频。")
      return
    }
    startRefreshedRemoteTranscription(detail: detail, fetchDescriptor: fetchDescriptor)
  }

  /// 不看当前选中哪条：Agent 转写的是它指定的记录。通道忙时返回 false，不打断别人的转写。
  @discardableResult
  private func startRefreshedRemoteTranscription(
    detail: HistoryDetailProjection,
    fetchDescriptor: @escaping VideoDescriptorFetch
  ) -> Bool {
    guard !transcriptionState.isActive else { return false }
    transcriptionTask?.cancel()
    let requestID = UUID()
    transcriptionRequestID = requestID
    transcriptionTaskID = detail.task.id
    setTranscriptionText("")
    transcriptionUsesOnlineService = false
    transcriptionState = .preparingMedia
    transcriptionTask = Task { [weak self] in
      let descriptor: MediaDescriptor
      do {
        descriptor = try await fetchDescriptor(Self.videoSourceContext(for: detail))
      } catch {
        guard let self, self.transcriptionRequestID == requestID else { return }
        if error is CancellationError || (error as? SessionMediaRefreshError) == .cancelled || Task.isCancelled {
          self.transcriptionState = .cancelled
        } else {
          self.transcriptionState = .failed(
            (error as? SessionMediaRefreshError)?.userMessage ?? SessionMediaRefreshError.networkOrParse.userMessage
          )
        }
        return
      }
      guard let self, self.transcriptionRequestID == requestID else { return }
      guard !Task.isCancelled else {
        self.transcriptionState = .cancelled
        return
      }
      self.startRemoteTranscription(descriptor, detail: detail)
    }
    return true
  }

  /// 临时转写的主体：下到本次转写的临时目录 → 抽音轨 → 本机听写 → 存稿 → 删临时文件。
  /// 调用方负责确认「这条是谁要转的」；这里只按传入的详情做，不看界面选中了哪条。
  private func startRemoteTranscription(_ descriptor: MediaDescriptor, detail: HistoryDetailProjection) {
    let taskID = detail.task.id
    transcriptionUsesOnlineService = false
    guard let history, let videoTranscriber, let tempStore = transcriptionTempStore else {
      transcriptionState = .failed("找不到可转写的当前视频。")
      return
    }
    guard !isReadOnly else {
      transcriptionState = .failed("历史记录当前为只读模式，不能保存转写结果。请恢复可写存储后重试。")
      return
    }
    guard canTranscribeRemoteDescriptor(descriptor) else {
      if descriptor.kind == .hls {
        transcriptionState = .failed("这种在线视频流暂时不能转写，可以先把视频保存到本机再转写。")
      } else if descriptor.durationSeconds.map({ $0 > TranscriptionTempStore.maximumDurationSeconds }) == true {
        transcriptionState = .failed(LocalVideoTranscriptionError.mediaTooLong.userMessage)
      } else {
        transcriptionState = .failed("当前视频不能安全进行本机转写，请回到浏览器重新发送直连视频。")
      }
      return
    }

    transcriptionTask?.cancel()
    let requestID = UUID()
    transcriptionRequestID = requestID
    transcriptionTaskID = taskID
    setTranscriptionText("")
    transcriptionUsesOnlineService = false
    transcriptionState = .preparingMedia
    transcriptionTask = Task { [weak self, worker] in
      guard let self, self.transcriptionRequestID == requestID else { return }
      let createdAt = self.nowMilliseconds()
      let began = await worker.beginTaskTranscription(
        history,
        taskID: taskID,
        createdAtMilliseconds: createdAt
      )
      guard case let .success(attempt) = began else {
        guard !Task.isCancelled, self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = .failed("无法创建本机转写任务；没有下载媒体，也没有启动语音识别。")
        return
      }
      guard !Task.isCancelled, self.transcriptionRequestID == requestID else {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        return
      }
      do {
        // 和在线转写同一条规则：整段合流的 descriptor 没有独立音轨时，先要一次只含
        // 音轨的地址。本机转写原来直接下整段视频（B 站实测 61.6MB 对音轨约 7MB），
        // 下载占了转写等待的大头。取不到音轨地址时照旧下整段。
        var overrideAudioURL: String?
        if descriptor.companionAudioURL == nil, let resolve = self.transcriptionAudioTrackURL {
          overrideAudioURL = await resolve(descriptor.platform, descriptor.pageURL)
        }
        let temp = try await tempStore.prepare(descriptor: descriptor, overrideAudioURL: overrideAudioURL)
        // Keep the larger download strictly attempt-scoped, then hand the
        // lightweight M4A to Apple's local transcriber. If an unusual
        // container cannot export, the transcriber receives the original
        // video and retains its existing local fallback behavior.
        let transcriptionInputURL: URL
        do {
          transcriptionInputURL = try await AppleSpeechVideoTranscriber.extractAudio(
            from: temp.fileURL,
            workspaceURL: temp.workspaceURL
          )
        } catch {
          transcriptionInputURL = temp.fileURL
        }
        let localeIdentifier = await videoTranscriber.detectLocale(
          fileURL: transcriptionInputURL,
          workspaceURL: temp.workspaceURL,
          preferred: Self.speechLocaleIdentifier(for: detail),
          fallbacks: Self.speechLocaleProbeFallbacks
        )
        let context = RemoteTranscriptionContext(
          taskID: taskID,
          detail: detail,
          descriptor: descriptor,
          fileURL: transcriptionInputURL,
          workspaceURL: temp.workspaceURL,
          attempt: attempt,
          tempAttemptID: temp.attemptID,
          localeIdentifier: localeIdentifier
        )
        guard !Task.isCancelled, self.transcriptionRequestID == requestID else {
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .cancelled,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          self.cleanupRemoteTranscription(context)
          return
        }
        self.pendingRemoteTranscriptionContext = context
        self.transcriptionState = .checkingModel
        let modelState = await videoTranscriber.modelState(localeIdentifier: context.localeIdentifier)
        guard !Task.isCancelled, self.transcriptionRequestID == requestID else {
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .cancelled,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          self.cleanupRemoteTranscription(context)
          return
        }
        switch modelState {
        case .ready:
          await self.runRemoteTranscription(
            context: context, history: history, transcriber: videoTranscriber, requestID: requestID
          )
        case .requiresDownload:
          self.transcriptionState = .awaitingModelDownload
          self.isTranscriptionModelConfirmationPresented = true
        case let .unavailable(error):
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .failed,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          self.transcriptionState = .failed(error.userMessage)
          self.cleanupRemoteTranscription(context)
        }
      } catch let error as TranscriptionTempStoreError {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        if case let .cleanupFailed(attemptID) = error {
          self.cleanupRetryAttemptID = attemptID
          self.transcriptionCleanupFailure = error.userMessage
        }
        self.transcriptionState = .failed(error.userMessage)
      } catch let error as LocalVideoTranscriptionError {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.transcriptionState = .failed(error.userMessage)
      } catch let error as MediaDownloadError {
        let terminal: TaskTranscriptionStatusMutation = error == .cancelled ? .cancelled : .failed
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: terminal,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.transcriptionState = error == .cancelled ? .cancelled : .failed(error.userMessage)
      } catch {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.transcriptionState = .failed(TranscriptionTempStoreError.unavailable.userMessage)
      }
    }
  }

  /// Online fallback for a large direct-file capture. Nothing is sent until
  /// the confirmation alert calls `confirmOnlineTranscription`.
  func requestOnlineTranscription(_ descriptor: MediaDescriptor, taskID: TaskID, model: String?) {
    // 取轨必须与本机转写同一条规则：B 站 DASH 拆轨时 ephemeralPlaybackURL 是
    // **纯画面轨**，直接拿去提取音频得到零分片，最后被吞成「连接中断」——
    // 用户看到的是网络错误，实际根本没到网络那一步。companionAudioURL 才有声音。
    guard let detail, detail.task.id == taskID,
          let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
          canTranscribeCurrentCaptureOnline(descriptor, taskID: taskID, model: model),
          let rawURL = TranscriptionTempStore.preferredTranscriptionSourceURL(descriptor),
          let mediaURL = URL(string: rawURL) else {
      transcriptionState = .failed(OnlineAudioTranscriptionError.modelNotConfigured.userMessage)
      return
    }
    pendingOnlineTranscriptionContext = .init(
      taskID: taskID,
      detail: detail,
      mediaURL: mediaURL,
      platform: descriptor.platform,
      model: model,
      descriptor: descriptor
    )
    presentOrSkipConsent(.onlineTranscription, present: {
      $0.isOnlineTranscriptionConfirmationPresented = true
    }, proceed: { $0.confirmOnlineTranscription() })
  }

  /// 已存任务的本机视频也能走在线转写：音频分片从本地文件提取后上传，
  /// 拿到 Whisper 级准确率和完整标点。与捕获现场共用同意弹窗与保存链路。
  func canTranscribeLocalMediaOnline(taskID: TaskID, model: String?) -> Bool {
    history != nil
      && onlineAudioTranscriber != nil
      && !isReadOnly
      && detail?.task.id == taskID
      && localMediaFileURL?.isFileURL == true
      && !transcriptionState.isActive
      && model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
  }

  func requestOnlineTranscriptionFromLocalMedia(taskID: TaskID, model: String?) {
    guard let detail, detail.task.id == taskID,
          let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
          canTranscribeLocalMediaOnline(taskID: taskID, model: model),
          let fileURL = localMediaFileURL else {
      transcriptionState = .failed(OnlineAudioTranscriptionError.modelNotConfigured.userMessage)
      return
    }
    pendingOnlineTranscriptionContext = .init(
      taskID: taskID,
      detail: detail,
      mediaURL: fileURL,
      platform: detail.media?.platform ?? detail.snapshots.last?.platform ?? "local_video",
      model: model,
      descriptor: nil
    )
    presentOrSkipConsent(.onlineTranscription, present: {
      $0.isOnlineTranscriptionConfirmationPresented = true
    }, proceed: { $0.confirmOnlineTranscription() })
  }

  func cancelOnlineTranscriptionConfirmation() {
    isOnlineTranscriptionConfirmationPresented = false
    pendingOnlineTranscriptionContext = nil
  }

  func transcriptTidyState(for taskID: TaskID) -> TranscriptTidyUIState {
    transcriptTidyTaskID == taskID ? transcriptTidyState : .idle
  }

  func transcriptTidyTokenSummary(for taskID: TaskID) -> String? {
    transcriptTidyTaskID == taskID ? transcriptTidyTokenSummary : nil
  }

  private static func tidyTokenSummary(_ outcome: TranscriptTidyOutcome) -> String? {
    // 部分分片失败必须说出来。长稿切片整理时中间几片撞 429 或超时，那几片会以
    // **原文**回填——不说的话用户看到的是「整理完成 + N tokens」，而实际可能有
    // 大半内容根本没整理过，且这条整理稿已经顶替了阅读区的「原文」。
    let partial = outcome.isPartial
      ? "；\(outcome.chunkCount) 段中有 \(outcome.failedChunkCount) 段未能整理，已保留原文，可重试"
      : ""
    guard let total = outcome.totalTokens else {
      return partial.isEmpty ? nil : String(partial.dropFirst())
    }
    if let prompt = outcome.promptTokens, let completion = outcome.completionTokens {
      return "用量 \(total)（输入 \(prompt) / 输出 \(completion)）\(partial)"
    }
    return "\(total) tokens\(partial)"
  }

  /// 已经落库后的 UI 终态。部分分片失败不能再显示绿色「已保存」——已完成部分
  /// 的确保存了，但失败片只是原文回填；把它藏在 token 摘要里会让人误以为整篇
  /// 都校对成功。
  static func tidyStateAfterSaving(
    _ outcome: TranscriptTidyOutcome,
    style: TidyStyle
  ) -> TranscriptTidyUIState {
    guard outcome.isPartial else { return .completed }
    let verb = style == .note ? "整理" : "校对"
    let reason = outcome.failureReason.map { "（\($0)，已自动重试 \(OpenAICompatibleTranscriptTidier.chunkRetryAttempts) 次）" } ?? ""
    return .failed(
      "\(verb)未完整完成：\(outcome.chunkCount) 段中有 \(outcome.failedChunkCount) 段失败\(reason)；"
        + "已完成部分已保存，失败段保留原文。请重试。"
    )
  }

  /// 全文 token 总和 = Runs（总结/翻译）+ 台账（整理/脑图）的累计花费。
  var taskTokenGrandTotals: TaskTokenTotals? {
    guard let detail else { return nil }
    var prompt = 0, completion = 0, total = 0
    for run in detail.runs {
      prompt += Int(run.run.usageCost.inputTokens ?? 0)
      completion += Int(run.run.usageCost.outputTokens ?? 0)
      total += Int(run.run.usageCost.totalTokens ?? 0)
    }
    if let ledger = ledgerTokenTotals {
      prompt += ledger.promptTokens
      completion += ledger.completionTokens
      total += ledger.totalTokens
    }
    guard prompt > 0 || completion > 0 || total > 0 else { return nil }
    return TaskTokenTotals(promptTokens: prompt, completionTokens: completion, totalTokens: total)
  }

  /// 非 Run 操作（整理/脑图）成功后记一笔台账并刷新合计。
  private func recordTokenUsage(
    taskID: TaskID, operation: String,
    promptTokens: Int?, completionTokens: Int?, totalTokens: Int?
  ) async {
    guard let store = history?.tokenUsageStore,
          promptTokens != nil || completionTokens != nil || totalTokens != nil else { return }
    let usage = TaskTokenUsage(
      taskID: taskID, operation: operation,
      promptTokens: promptTokens, completionTokens: completionTokens, totalTokens: totalTokens,
      createdAtMilliseconds: nowMilliseconds()
    )
    // 台账写失败原来是 `try?`：界面上的用量合计停在旧数字，看起来像这次
    // 整理没花钱。用量是要付账的东西，少算了必须让人知道。
    let outcome = await Task.detached(priority: .utility) { () -> Result<TaskTokenTotals?, Error> in
      do {
        try store.appendTokenUsage(usage)
        return .success(try? store.ledgerTokenTotals(taskID: taskID))
      } catch {
        return .failure(error)
      }
    }.value
    switch outcome {
    case .failure:
      guard selectedTaskID == taskID else { return }
      annotationFailureMessage = "这次的用量没能记进用量记录，处理结果本身已经保存。下面的合计会少算这一次，可以到服务商的账单里核对。"
    case let .success(totals):
      guard selectedTaskID == taskID, let totals else { return }
      ledgerTokenTotals = totals
    }
  }

  // MARK: - 学习批注（摘录 + 笔记）

  func addExcerpt(_ text: String, taskID: TaskID) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isReadOnly,
          let store = history?.annotationStore, selectedTaskID == taskID else { return }
    let excerpt = TaskExcerpt(
      taskID: taskID,
      excerpt: String(trimmed.prefix(4_000)),
      createdAtMilliseconds: nowMilliseconds()
    )
    // 先落库再上屏：摘录是用户思考的载体，不允许只存在于内存。
    Task.detached(priority: .userInitiated) { [weak self] in
      let saved = (try? store.addExcerpt(excerpt)) != nil
      await MainActor.run {
        guard let self else { return }
        guard saved else {
          // 静默失败等于「选中文字、点了添加、什么都没发生」，用户会以为自己没点中。
          self.annotationFailureMessage = "摘录没能保存到本机，请检查存储后重试。"
          return
        }
        guard self.selectedTaskID == taskID else { return }
        self.taskExcerpts.append(excerpt)
      }
    }
  }

  func deleteExcerpt(_ excerpt: TaskExcerpt) {
    guard !isReadOnly, let store = history?.annotationStore else { return }
    // 先落库再从界面移除。
    //
    // 原来是反的：先 removeAll 再 `try?` 删库。删库失败时界面上它已经消失，
    // 下次 reload 又从库里读回来——「删掉的摘录刷新后复活」，而且中间没有任何
    // 提示，用户只会觉得这个功能时灵时不灵。
    Task.detached(priority: .utility) { [weak self] in
      let deleted = (try? store.deleteExcerpt(id: excerpt.id, taskID: excerpt.taskID)) != nil
      await MainActor.run {
        guard let self else { return }
        guard deleted else {
          self.annotationFailureMessage = "摘录没能从本机删除，请检查存储后重试。"
          return
        }
        self.taskExcerpts.removeAll { $0.id == excerpt.id }
      }
    }
  }

  /// 笔记随输防抖保存：停顿 800ms 落库；空内容即删除记录。
  ///
  /// 待落库内容记成显式状态而不是只活在 Task 闭包里，这样切换条目、关窗、退出前
  /// 都能先冲刷。原实现有两处会静默丢数据：切到别的条目时 `receiveDetail` 给
  /// `taskNoteDraft` 赋新值会触发 onChange，进而 `cancel()` 掐掉上一条尚未落库的
  /// 写入；即使没被 cancel，`selectedTaskID == taskID` 那个守卫也已不成立。
  /// 用户看到的是「输入后 800ms 内切走，最后那段编辑消失」，而界面上写着「自动保存」。
  ///
  /// 守卫去掉是对的：写入目标是**某个具体 taskID**，与此刻选中谁无关。
  func scheduleNoteSave(taskID: TaskID) {
    guard !isReadOnly, history?.annotationStore != nil else { return }
    pendingNote = (taskID: taskID, body: taskNoteDraft, timestamp: nowMilliseconds())
    noteSaveTask?.cancel()
    noteSaveTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(800))
      guard !Task.isCancelled else { return }
      await self?.flushPendingNote()
    }
  }

  /// 取走待落库的笔记并停掉防抖计时器。同步，不让出执行权。
  @discardableResult
  private func takePendingNote() -> (taskID: TaskID, body: String, timestamp: Int64)? {
    defer {
      pendingNote = nil
      noteSaveTask?.cancel()
      noteSaveTask = nil
    }
    return pendingNote
  }

  /// 落库，不等待。调用方已经把内容从 pendingNote 里取走，不会再被后续编辑覆盖。
  private func persistNoteDetached(_ pending: (taskID: TaskID, body: String, timestamp: Int64)) {
    guard let store = history?.annotationStore else { return }
    Task.detached(priority: .utility) { [weak self] in
      let saved = Self.saveNote(store: store, pending: pending)
      if !saved { await MainActor.run { self?.reportNoteSaveFailure() } }
    }
  }

  /// 把待落库的笔记立刻写下去。切换条目、关闭详情、退出前必须调用。
  /// 幂等：没有待写内容时什么都不做。
  func flushPendingNote() async {
    guard let pending = takePendingNote(), let store = history?.annotationStore else { return }
    let saved = await Task.detached(priority: .utility) {
      Self.saveNote(store: store, pending: pending)
    }.value
    if !saved { reportNoteSaveFailure() }
  }

  nonisolated private static func saveNote(
    store: any AnnotationStoring,
    pending: (taskID: TaskID, body: String, timestamp: Int64)
  ) -> Bool {
    do {
      try store.saveNote(
        taskID: pending.taskID, body: pending.body, updatedAtMilliseconds: pending.timestamp)
      return true
    } catch {
      return false
    }
  }

  /// 界面上写着「笔记自动保存」，那就不能让写失败无声无息。
  /// 存储降级、磁盘满、DB 损坏都发生在 isReadOnly 守卫之后，用户会毫无察觉地
  /// 丢掉整段笔记。
  private func reportNoteSaveFailure() {
    annotationFailureMessage = "笔记没能保存到本机，请检查存储后重试。内容仍在输入框里，可复制备份。"
  }

  // MARK: - 自动处理管线

  /// 每个任务只自动处理一次；重启 App 后不追溯旧内容。
  private var autoPipelineHandledTaskIDs: Set<TaskID> = []
  private var autoPipelineQueuedTaskIDs: Set<TaskID> = []
  private var autoPipelineQueue: [AutoPipelineRequest] = []
  @ObservationIgnored private var autoPipelineTask: Task<Void, Never>?
  private var autoTitleLocalizationQueuedTaskIDs: Set<TaskID> = []
  private var autoTitleLocalizationQueue: [AutoTitleLocalizationRequest] = []
  @ObservationIgnored private var autoTitleLocalizationTask: Task<Void, Never>?

  /// 设置页「把已有外文标题译成中文」的进度。
  enum TitleBackfillState: Equatable {
    case idle
    case counting
    /// 数完了，等用户确认。0 表示没有需要翻译的。
    case ready(count: Int)
    case running(done: Int, total: Int)
    case finished(localized: Int, total: Int)
    case failed
  }
  private(set) var titleBackfillState: TitleBackfillState = .idle
  @ObservationIgnored private var titleBackfillCandidates: [TaskID] = []
  @ObservationIgnored private var titleBackfillTaskIDs: Set<TaskID> = []
  @ObservationIgnored private var titleBackfillLocalizedCount = 0
  private var requestedActionHandledTaskIDs: Set<TaskID> = []
  @ObservationIgnored private var requestedActionTask: Task<Void, Never>?

  /// 扩展弹窗里的「总结 / 翻译」是一次性的明确意图。先等待新条目详情真正可用，
  /// 再复用 App 内同一条运行链；不让弹窗只改变文案、实际仍旧只是保存。
  func startRequestedAction(
    taskID: TaskID,
    action: @escaping @MainActor (HistoryDetailProjection) async -> Void
  ) {
    guard !requestedActionHandledTaskIDs.contains(taskID) else { return }
    requestedActionHandledTaskIDs.insert(taskID)
    requestedActionTask?.cancel()
    requestedActionTask = Task { [weak self] in
      guard let self else { return }
      guard await self.waitFor(timeoutSeconds: 15, condition: {
        self.selectedTaskID == taskID && self.detailState == .loaded && self.detail?.task.id == taskID
      }), let detail = self.detail else { return }
      await action(detail)
    }
  }

  /// 新捕获入库后后台补中文标题；不写总结产物，也不把条目移出「待总结」。
  func scheduleAutomaticTitleLocalization(
    taskID: TaskID,
    title: String?,
    body: String?,
    outputLanguage: String,
    model: String?
  ) {
    guard !isReadOnly,
          CapturedTitleLocalization.shouldLocalizeIncoming(
            title: title,
            body: body,
            outputLanguage: outputLanguage
          ),
          !autoTitleLocalizationQueuedTaskIDs.contains(taskID) else { return }
    autoTitleLocalizationQueuedTaskIDs.insert(taskID)
    autoTitleLocalizationQueue.append(.init(
      taskID: taskID,
      outputLanguage: outputLanguage,
      model: model
    ))
    runAutoTitleLocalizationQueueIfNeeded()
  }

  /// 数一数库里还有多少条外文标题没译。只读，不出网。
  func countTitleBackfillCandidates(outputLanguage: String) {
    guard let history, !isReadOnly else { titleBackfillState = .failed; return }
    if case .running = titleBackfillState { return }
    titleBackfillState = .counting
    Task { [weak self] in
      let result = await Task.detached(priority: .utility) { () -> [TaskID]? in
        var cursor: HistoryPageCursor?
        var candidates: [TaskID] = []
        repeat {
          guard let page = try? history.historyPage(limit: 200, after: cursor, filter: .none) else { return nil }
          for row in page.rows where Self.isTitleBackfillCandidate(row, outputLanguage: outputLanguage) {
            candidates.append(row.taskID)
          }
          cursor = page.nextCursor
        } while cursor != nil
        return candidates
      }.value
      guard let self else { return }
      guard let result else { self.titleBackfillState = .failed; return }
      self.titleBackfillCandidates = result
      self.titleBackfillState = .ready(count: result.count)
    }
  }

  nonisolated static func isTitleBackfillCandidate(_ row: HistoryRowProjection, outputLanguage: String) -> Bool {
    let url = row.canonicalURL
    // 自己写的笔记、稿件、成品不是抓来的外文内容。
    guard !url.hasPrefix(HistoryPlatformDisplay.noteURLPrefix),
          !url.hasPrefix(HistoryPlatformDisplay.draftURLPrefix),
          !url.hasPrefix(HistoryPlatformDisplay.workURLPrefix)
    else { return false }
    return CapturedTitleLocalization.shouldLocalizeIncoming(
      title: row.title, body: row.sourcePreview, outputLanguage: outputLanguage
    )
  }

  /// 用户确认后开始补翻译。沿用新内容的同一条串行队列：一次只发一个请求。
  func startTitleBackfill(outputLanguage: String, model: String?) {
    guard case .ready = titleBackfillState, !titleBackfillCandidates.isEmpty else { return }
    titleBackfillTaskIDs = Set(titleBackfillCandidates)
    titleBackfillLocalizedCount = 0
    let total = titleBackfillTaskIDs.count
    titleBackfillState = .running(done: 0, total: total)
    for taskID in titleBackfillCandidates where !autoTitleLocalizationQueuedTaskIDs.contains(taskID) {
      autoTitleLocalizationQueuedTaskIDs.insert(taskID)
      autoTitleLocalizationQueue.append(.init(taskID: taskID, outputLanguage: outputLanguage, model: model))
    }
    titleBackfillCandidates = []
    runAutoTitleLocalizationQueueIfNeeded()
  }

  func cancelTitleBackfill() {
    guard case let .running(done, _) = titleBackfillState else { return }
    autoTitleLocalizationQueue.removeAll { titleBackfillTaskIDs.contains($0.taskID) }
    autoTitleLocalizationQueuedTaskIDs.subtract(titleBackfillTaskIDs)
    titleBackfillTaskIDs = []
    // 停下时只报已经处理过的条数；正在翻的那一条会照常写完。
    titleBackfillState = .finished(localized: titleBackfillLocalizedCount, total: done)
  }

  func resetTitleBackfill() {
    if case .running = titleBackfillState { return }
    titleBackfillState = .idle
    titleBackfillCandidates = []
  }

  private func finishTitleBackfillEarly() {
    guard case let .running(done, _) = titleBackfillState else { return }
    titleBackfillTaskIDs = []
    titleBackfillState = .finished(localized: titleBackfillLocalizedCount, total: done)
  }

  private func recordTitleBackfillProgress(taskID: TaskID, localized: Bool) {
    guard titleBackfillTaskIDs.remove(taskID) != nil,
          case let .running(done, total) = titleBackfillState else { return }
    if localized { titleBackfillLocalizedCount += 1 }
    let next = done + 1
    titleBackfillState = titleBackfillTaskIDs.isEmpty
      ? .finished(localized: titleBackfillLocalizedCount, total: total)
      : .running(done: next, total: total)
  }

  private func runAutoTitleLocalizationQueueIfNeeded() {
    guard autoTitleLocalizationTask == nil, !autoTitleLocalizationQueue.isEmpty else { return }
    autoTitleLocalizationTask = Task { [weak self] in
      guard let self else { return }
      var needsListReload = false
      while !Task.isCancelled, !self.autoTitleLocalizationQueue.isEmpty {
        guard self.history != nil, self.titleLocalizer != nil else {
          // 存储或模型被换掉：剩下的排队项作废，补翻译进度不能卡在「翻译中」。
          self.autoTitleLocalizationQueue = []
          self.autoTitleLocalizationQueuedTaskIDs = []
          self.finishTitleBackfillEarly()
          break
        }
        var request = self.autoTitleLocalizationQueue.removeFirst()
        guard let detail = await self.waitForStoredDetail(taskID: request.taskID, timeoutSeconds: 15) else {
          if request.readAttempts < 5 {
            request.readAttempts += 1
            self.autoTitleLocalizationQueue.insert(request, at: 0)
            try? await Task.sleep(for: .seconds(1))
          } else {
            self.autoTitleLocalizationQueuedTaskIDs.remove(request.taskID)
            self.recordTitleBackfillProgress(taskID: request.taskID, localized: false)
          }
          continue
        }
        self.autoTitleLocalizationQueuedTaskIDs.remove(request.taskID)
        let newTitle = await self.localizeAndPersistTitle(
          detail: detail,
          outputLanguage: request.outputLanguage,
          model: request.model
        )
        if let newTitle {
          // 原地换掉列表里那一行的标题。整页重载会把已经翻到的后几页丢掉、滚动位置跳回顶部——
          // 补翻译几百条时列表每隔一会儿就被拽回第一页。
          if let index = self.rows.firstIndex(where: { $0.taskID == request.taskID }) {
            self.rows[index] = self.rows[index].replacingTitle(newTitle)
          } else {
            needsListReload = true
          }
          if self.selectedTaskID == request.taskID {
            self.loadDetailForSelection()
          }
        }
        self.recordTitleBackfillProgress(taskID: request.taskID, localized: newTitle != nil)
      }
      // 只有「翻好的那条还不在列表里」（比如刚抓进来还没出现）才需要重载，
      // 而且只在用户还停在第一页时做，不打断往下翻的人。
      if needsListReload, self.rows.count <= 50 { self.reload(preservingCurrentSelection: true) }
      self.autoTitleLocalizationTask = nil
      if !self.autoTitleLocalizationQueue.isEmpty { self.runAutoTitleLocalizationQueueIfNeeded() }
    }
  }

  /// 新内容到达后按顺序执行勾选步骤：本机转写 → 整理 → 总结 → 脑图。
  /// 勾选即持久授权：整理/脑图跳过逐次确认；总结沿用数据去向 consent
  /// 存储（首次目的地仍确认一次）。用户切走当前条目时静默停止后续步骤。
  func startAutoPipeline(
    taskID: TaskID,
    snapshotID: ContentSnapshotID? = nil,
    expectsMedia: Bool,
    transcribe: Bool,
    tidy: Bool,
    summarize: Bool,
    mindMap: Bool,
    tidyModel: String?,
    summarizeAction: @escaping @MainActor (HistoryDetailProjection) async -> Bool,
    isSummaryBusy: @escaping @MainActor () -> Bool
  ) {
    guard transcribe || tidy || summarize || mindMap else { return }
    // 批量总结会逐条改写 `currentCapture`，那不是「新内容到达」。早退必须发生在
    // 下面「标记已处理」之前——否则批量处理过的条目会被永久排除在自动管线之外，
    // 以后真的重新捕获也不会再自动处理，而且没有任何迹象。
    guard batchSummaryProgress == nil, batchTranslationProgress == nil else { return }
    guard !autoPipelineHandledTaskIDs.contains(taskID),
          !autoPipelineQueuedTaskIDs.contains(taskID) else { return }
    autoPipelineQueuedTaskIDs.insert(taskID)
    autoPipelineQueue.append(.init(
      taskID: taskID,
      snapshotID: snapshotID,
      expectsMedia: expectsMedia,
      transcribe: transcribe,
      tidy: tidy,
      summarize: summarize,
      mindMap: mindMap,
      tidyModel: tidyModel,
      configurationGeneration: configurationGeneration,
      summarizeAction: summarizeAction,
      isSummaryBusy: isSummaryBusy
    ))
    runAutoPipelineQueueIfNeeded()
  }

  private func runAutoPipelineQueueIfNeeded() {
    guard autoPipelineTask == nil, !autoPipelineQueue.isEmpty else { return }
    autoPipelineTask = Task { [weak self] in
      guard let self else { return }
      // 连续抓一批时先让接收端安静下来，避免 AppModel 正在准备首条模型调用时
      // 又被下一条 currentCapture 覆盖。队列仍是权威，不靠这段延迟保证正确性。
      try? await Task.sleep(for: .milliseconds(500))
      while !Task.isCancelled, !self.autoPipelineQueue.isEmpty {
        var request = self.autoPipelineQueue.removeFirst()
        let detailWasReadable = await self.runAutoPipeline(request)
        guard !Task.isCancelled else { return }
        if !detailWasReadable,
           request.configurationGeneration == self.configurationGeneration,
           request.readAttempts < 2 {
          request.readAttempts += 1
          self.autoPipelineQueue.append(request)
          try? await Task.sleep(for: .seconds(1))
        } else {
          self.autoPipelineQueuedTaskIDs.remove(request.taskID)
          self.autoPipelineHandledTaskIDs.insert(request.taskID)
        }
      }
      self.autoPipelineTask = nil
      if !self.autoPipelineQueue.isEmpty { self.runAutoPipelineQueueIfNeeded() }
    }
  }

  /// 返回 false 只表示刚落库的 detail 暂时读不到，队列会有限重试；某个可选步骤
  /// 因模型/媒体未就绪而跳过不应让整条队列永久打转。
  private func runAutoPipeline(_ request: AutoPipelineRequest) async -> Bool {
    guard request.configurationGeneration == configurationGeneration,
          var storedDetail = await waitForStoredDetail(taskID: request.taskID, timeoutSeconds: 15)
    else { return false }

    // 1. 本机转写。只有捕获本身声明了媒体才等待下载落地；纯文本不会白等 30 秒。
    if request.transcribe,
       request.expectsMedia,
       !VideoTranscriptScope(storedDetail).hasCurrentTranscript {
      // 等「这次捕获的视频」落地。只看「有媒体」不够：重抓同一链接时旧视频本来就在，
      // 会把旧视频当成新视频立刻开始转写。
      if !Self.isMediaForCapture(storedDetail.media, snapshotID: request.snapshotID) {
        storedDetail = await waitForStoredDetail(
          taskID: request.taskID,
          timeoutSeconds: 30,
          where: { Self.isMediaForCapture($0.media, snapshotID: request.snapshotID) }
        ) ?? storedDetail
      }
      if !VideoTranscriptScope(storedDetail).hasCurrentTranscript,
         let media = storedDetail.media,
         Self.isMediaForCapture(media, snapshotID: request.snapshotID),
         let mediaStore,
         let lease = try? mediaStore.resolve(media) {
        var channelAvailable = !transcriptionState.isActive
        if !channelAvailable {
          channelAvailable = await waitFor(timeoutSeconds: 1_800) {
            !self.transcriptionState.isActive
          }
        }
        if channelAvailable {
          automaticallyTranscribedTaskIDs.remove(storedDetail.task.id)
        }
        if channelAvailable,
           beginLocalTranscription(detail: storedDetail, fileURL: lease.url) {
          _ = await waitFor(timeoutSeconds: 1_800) {
            switch self.transcriptionState(for: request.taskID) {
            case .completed, .failed, .cancelled, .awaitingModelDownload: true
            default: false
            }
          }
          if transcriptionState(for: request.taskID) == .awaitingModelDownload {
            // 自动工序不能替用户确认下载，也不能把「还没下载模型」写成用户取消。
            noteAutomaticModelDownloadNeeded()
          }
          withExtendedLifetime(lease) {}
          storedDetail = await loadStoredDetail(taskID: request.taskID) ?? storedDetail
        }
      }
    }

    // 2. 整理。使用这条任务自己的持久化 detail，不读取当前 UI 选择。
    if request.tidy, Self.latestTranscriptText(in: storedDetail) != nil {
      var channelAvailable = !transcriptTidyState.isActive
      if !channelAvailable {
        channelAvailable = await waitFor(timeoutSeconds: 600) {
          !self.transcriptTidyState.isActive
        }
      }
      if channelAvailable,
         startTranscriptTidyAuto(detail: storedDetail, model: request.tidyModel) {
        _ = await waitFor(timeoutSeconds: 600) {
          !self.transcriptTidyState(for: request.taskID).isActive
        }
        storedDetail = await loadStoredDetail(taskID: request.taskID) ?? storedDetail
      }
    }

    // 3. 总结。AppModel 的模型通道是全局单例；先等已有运行释放，再等待本次
    // 真正终止并回读产物，脑图才会优先使用总结而不是原文。
    if request.summarize, !batchSummaryIsSummarized(storedDetail) {
      var channelAvailable = !request.isSummaryBusy()
      if !channelAvailable {
        channelAvailable = await waitFor(timeoutSeconds: 1_800) {
          !request.isSummaryBusy()
        }
      }
      if channelAvailable {
        let started = await request.summarizeAction(storedDetail)
        if started {
          _ = await waitFor(timeoutSeconds: 1_800) { !request.isSummaryBusy() }
          storedDetail = await loadStoredDetail(taskID: request.taskID) ?? storedDetail
        }
      }
    }

    // 4. 脑图。存储判据按 taskID 查询，不能用只代表当前详情的 mindMapRecord。
    if request.mindMap {
      var channelAvailable = !mindMapState.isActive
      if !channelAvailable {
        channelAvailable = await waitFor(timeoutSeconds: 600) { !self.mindMapState.isActive }
      }
      let existing = await storedMindMap(taskID: request.taskID)
      if channelAvailable,
         existing == nil,
         startMindMapGenerationAuto(detail: storedDetail, existingRecord: nil) {
        _ = await waitFor(timeoutSeconds: 600) {
          !self.mindMapState(for: request.taskID).isActive
        }
      }
    }
    return true
  }

  @discardableResult
  private func localizeAndPersistTitle(
    detail: HistoryDetailProjection,
    outputLanguage: String,
    model: String?
  ) async -> String? {
    guard let history, let titleLocalizer, !isReadOnly,
          let snapshot = detail.snapshots.last
    else { return nil }
    let originalTitle = snapshot.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !originalTitle.isEmpty,
          CapturedTitleLocalization.needsLocalization(
            title: originalTitle,
            bodyText: snapshot.bodyText,
            outputLanguage: outputLanguage
          )
    else { return nil }
    do {
      let localized = try await titleLocalizer.localize(
        title: originalTitle,
        body: snapshot.bodyText,
        outputLanguage: outputLanguage,
        model: model
      )
      let trimmed = CapturedTitleLocalization.sanitizedModelTitle(localized)
      guard !trimmed.isEmpty, trimmed != originalTitle else { return nil }
      let body = CapturedTitleLocalization.bodyWithPreservedOriginal(
        bodyText: snapshot.bodyText,
        originalTitle: originalTitle
      )
      let now = nowMilliseconds()
      let bodyResult = await worker.updateSnapshotBodyText(
        history,
        taskID: detail.task.id,
        snapshotID: snapshot.id,
        bodyText: body,
        updatedAtMilliseconds: now
      )
      guard case .success = bodyResult else { return nil }
      try history.updateTaskTitle(
        taskID: detail.task.id,
        title: trimmed,
        updatedAtMilliseconds: now
      )
      return trimmed
    } catch {
      return nil
    }
  }

  private func loadStoredDetail(taskID: TaskID) async -> HistoryDetailProjection? {
    guard let history else { return nil }
    return await Task.detached(priority: .utility) {
      try? history.detail(taskID: taskID)
    }.value
  }

  private func waitForStoredDetail(
    taskID: TaskID,
    timeoutSeconds: Double,
    where predicate: (HistoryDetailProjection) -> Bool = { _ in true }
  ) async -> HistoryDetailProjection? {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(timeoutSeconds)
    while !Task.isCancelled {
      if let detail = await loadStoredDetail(taskID: taskID), predicate(detail) { return detail }
      if clock.now >= deadline { return nil }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return nil
  }

  /// 扩展弹窗问「这页存过没有、做到哪了」（2026-09-29 弹窗重构）。只读：做过的工序
  /// 与题跋同一套判断，正在做 / 失败取这台机器上此刻的运行状态。
  func pageStatus(url: String, outputLanguage: String = ModelPreferences.default.outputLanguage) async -> PageStatusPayload {
    guard let history, let canonical = try? CanonicalURL(url) else { return .notFound }
    let taskID = await Task.detached(priority: .utility) {
      try? history.taskID(matchingCanonicalURL: canonical)
    }.value
    guard let taskID, let detail = await loadStoredDetail(taskID: taskID) else { return .notFound }
    let mindMap = await storedMindMap(taskID: taskID)
    var steps: [String: PageStepStatus] = [:]
    for record in ProcessStepRecord.completed(in: detail, mindMap: mindMap) {
      steps[record.step.rawValue] = PageStepStatus(step: record.step.rawValue, state: .done, detail: record.note)
    }
    func overlay(_ step: ProcessStep, running: Bool, failure: String?, detail: String) {
      if running {
        steps[step.rawValue] = PageStepStatus(step: step.rawValue, state: .running, detail: detail)
      } else if let failure, steps[step.rawValue] == nil {
        steps[step.rawValue] = PageStepStatus(step: step.rawValue, state: .failed, detail: failure)
      }
    }
    let transcription = transcriptionState(for: taskID)
    if case let .failed(reason) = transcription {
      overlay(.record, running: false, failure: reason, detail: "")
    } else {
      overlay(.record, running: transcription.isActive, failure: nil, detail: "转写中")
    }
    for (step, state) in [(ProcessStep.proof, transcriptTidyState(for: taskID)), (.mindMap, mindMapState(for: taskID))] {
      if case let .failed(reason) = state {
        overlay(step, running: false, failure: reason, detail: "")
      } else {
        overlay(step, running: state.isActive, failure: nil, detail: "\(step.title)中")
      }
    }
    for (step, kind) in [(ProcessStep.summary, RunKind.summarize), (.translation, .translate)] {
      if let latest = detail.runs.last(where: { $0.run.kind == kind }) {
        switch latest.run.status {
        case .queued, .running:
          overlay(step, running: true, failure: nil, detail: "\(step.title)中")
        case .failed, .interrupted:
          overlay(step, running: false, failure: "上次没做完", detail: "")
        default:
          break
        }
      }
    }
    // 与详情页翻译按钮同一道门禁：原文已是输出语言时，弹窗不该催用户去点翻译。
    if steps[ProcessStep.translation.rawValue] == nil,
       !LayeredSourceDocument.needsTranslation(from: detail.snapshots, outputLanguage: outputLanguage) {
      let note = CapturedContentLanguage.outputLanguage(outputLanguage) == .chinese ? "原文已是中文" : "原文已是输出语言"
      steps[ProcessStep.translation.rawValue] = PageStepStatus(step: ProcessStep.translation.rawValue, state: .notNeeded, detail: note)
    }
    return PageStatusPayload(
      found: true,
      taskID: taskID.rawValue,
      savedAtMilliseconds: detail.task.createdAtMilliseconds,
      steps: ProcessStep.allCases.compactMap { steps[$0.rawValue] }
    )
  }

  private func storedMindMap(taskID: TaskID) async -> TaskMindMapRecord? {
    guard let store = history?.mindMapStore else { return nil }
    return await Task.detached(priority: .utility) {
      try? store.loadMindMap(taskID: taskID)
    }.value
  }

  private func waitFor(
    timeoutSeconds: Double,
    condition: @escaping @MainActor () -> Bool
  ) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(timeoutSeconds)
    while !condition() {
      if Task.isCancelled || clock.now >= deadline { return condition() }
      try? await Task.sleep(for: .milliseconds(200))
    }
    return true
  }

  // MARK: - 批量总结

  /// 批量总结**必须串行**，这不是取舍而是现有架构决定的：`summarize` 走的是全局
  /// 单例 `currentCapture` + `runState`，`canStartRun` 里明写 `!runState.isActive`。
  /// 并发发起只会让第二条起全部被静默丢弃——正是「点了没反应」那类失败。
  private var pendingBatchSummaryPlan: BatchSummaryPlan?
  /// 确认框里要报出「用哪个模型」。模型归 ProviderSettings 管，这里只收一份
  /// 用于显示的名字，不参与任何路由判断。
  private var pendingBatchSummaryModelName: String?
  @ObservationIgnored private var batchSummaryTask: Task<Void, Never>?
  private var isPreparingBatchSummary = false
  private var pendingBatchTranslationPlan: BatchTranslationPlan?
  private var pendingBatchTranslationOutputLanguage: String?
  @ObservationIgnored private var batchTranslationTask: Task<Void, Never>?
  private var isPreparingBatchTranslation = false

  /// 发起之后等它占上通道的上限。超时即认定压根没启动。
  /// 可写只是为了让测试不必每条用例空转 20 秒，产品路径不改这个值。
  static var batchSummaryStartTimeoutSeconds: Double = 20
  /// 单条从占上通道到跑完的上限，覆盖「弹窗等用户确认 + 长稿生成」。
  static var batchSummaryRunTimeoutSeconds: Double = 1_800

  /// 批量总结本身能不能跑——和「选中了几条」无关。
  /// 「待总结」横幅那条入口不依赖选中项，所以这两个条件必须分开。
  var canRunBatchSummary: Bool {
    history != nil && !isReadOnly
      && batchSummaryProgress == nil && batchTranslationProgress == nil
      && !isPreparingBatchSummary && !isPreparingBatchTranslation && !isDeleting
  }

  var canBatchSummarize: Bool {
    canRunBatchSummary && selectedTaskIDs.count > 1
  }

  var isBatchSummarizing: Bool { batchSummaryProgress != nil }

  /// 选中项按列表可见顺序处理，用户才能预期「从上往下」。
  /// 不在当前页的选中项排在后面，顺序稳定即可。
  private func orderedSelectedTaskIDs() -> [TaskID] {
    let visible = rows.map(\.taskID).filter { selectedTaskIDs.contains($0) }
    let remaining = selectedTaskIDs.subtracting(visible).sorted { $0.rawValue < $1.rawValue }
    return visible + remaining
  }

  /// 预检：读每条 detail，分出要发的和跳过的，算出粗估 token 后才弹确认。
  /// 花钱的动作不能先斩后奏。
  func requestBatchSummary(modelName: String? = nil) {
    guard canBatchSummarize else { return }
    pendingBatchSummaryModelName = modelName?.trimmedNonEmpty
    beginBatchSummaryPlan(taskIDs: orderedSelectedTaskIDs())
  }

  /// 「待总结」横幅那条入口：不看当前选中，直接处理传进来的这一批。
  ///
  /// 走的是和多选批量总结完全相同的预检 → 确认 → 串行执行，不另开一条路径——
  /// 另开一条就意味着停止、计数、跳过规则要再写一遍，必然有一处对不上。
  func requestBatchSummary(taskIDs: [TaskID], modelName: String? = nil) {
    guard canRunBatchSummary, !taskIDs.isEmpty else { return }
    pendingBatchSummaryModelName = modelName?.trimmedNonEmpty
    beginBatchSummaryPlan(taskIDs: taskIDs)
  }

  private func beginBatchSummaryPlan(taskIDs: [TaskID]) {
    guard let history, !taskIDs.isEmpty else { return }
    isPreparingBatchSummary = true
    let generation = configurationGeneration
    Task { [weak self] in
      let plan = await Task.detached(priority: .utility) {
        Self.batchSummaryPlan(history, taskIDs: taskIDs)
      }.value
      self?.receiveBatchSummaryPlan(plan, generation: generation)
    }
  }

  private func receiveBatchSummaryPlan(_ plan: BatchSummaryPlan, generation: UUID) {
    guard generation == configurationGeneration else {
      isPreparingBatchSummary = false
      return
    }
    isPreparingBatchSummary = false
    guard !plan.pending.isEmpty else {
      // 一条都不用发也要给出人话原因，不能表现成「点了没反应」。
      batchSummaryOutcomeMessage = Self.batchSummaryEmptyPlanMessage(plan)
      isBatchSummaryOutcomePresented = true
      return
    }
    pendingBatchSummaryPlan = plan
    isBatchSummaryConfirmationPresented = true
  }

  var batchSummaryConfirmationTitle: String {
    let count = pendingBatchSummaryPlan?.pending.count ?? 0
    return "对选中的 \(count) 条生成总结？"
  }

  var batchSummaryConfirmationMessage: String {
    guard let plan = pendingBatchSummaryPlan else { return "" }
    var message = ""
    if let modelName = pendingBatchSummaryModelName {
      // 花钱的动作要先说清花谁的钱。
      let label = ModelNameHintStore.shared.label(baseURL: nil, model: modelName)
      message += "使用模型「\(label.titleWithChannel)」，会消耗该模型的用量。"
    }
    message += "会按列表顺序逐条发送给模型，一次只发一条。"
    message += "预计输入约 \(Self.tokenScaleText(plan.estimatedInputTokens)) tokens"
    message += "（按字数粗估，不含模型返回的部分；实际用量以每条详情里的用量记录为准）。"
    var skipped: [String] = []
    if plan.alreadySummarized > 0 { skipped.append("\(plan.alreadySummarized) 条已有总结") }
    if plan.withoutContent > 0 { skipped.append("\(plan.withoutContent) 条没有正文") }
    if plan.unreadable > 0 { skipped.append("\(plan.unreadable) 条读不出本机记录") }
    if !skipped.isEmpty {
      message += " 另外跳过 " + skipped.joined(separator: "、") + "。"
    }
    message += " 过程中可以随时停止，已完成的条目会保留。"
    return message
  }

  func cancelBatchSummaryRequest() {
    pendingBatchSummaryPlan = nil
    pendingBatchSummaryModelName = nil
    isBatchSummaryConfirmationPresented = false
  }

  func dismissBatchSummaryOutcome() {
    isBatchSummaryOutcomePresented = false
    batchSummaryOutcomeMessage = ""
  }

  /// 停止只对**尚未开始**的条目生效；正在跑的那条交给它自己的取消入口，
  /// 这里不半路掐断一次已经花掉的调用。
  func stopBatchSummary() {
    guard batchSummaryProgress != nil else { return }
    batchSummaryProgress?.isStopping = true
    batchSummaryTask?.cancel()
  }

  /// 串行执行确认过的批量总结。
  ///
  /// - Parameters:
  ///   - summarize: 对单条发起总结。只负责**发起**——`requestRun` 启动后就返回，
  ///     所以下面必须自己等到空闲，否则第二条会撞上 `runState.isActive` 被丢掉。
  ///   - isBusy: 模型侧是否还占着那唯一一条通道（运行中，或数据去向确认弹窗还开着）。
  ///     确认弹窗必须算「忙」，否则首条等确认时会被误判成失败。
  func confirmBatchSummary(
    summarize: @escaping @MainActor (HistoryDetailProjection) async -> Void,
    isBusy: @escaping @MainActor () -> Bool
  ) {
    guard let plan = pendingBatchSummaryPlan, let history, !isReadOnly else {
      cancelBatchSummaryRequest()
      return
    }
    pendingBatchSummaryPlan = nil
    isBatchSummaryConfirmationPresented = false
    let generation = configurationGeneration
    let items = plan.pending
    batchSummaryProgress = BatchSummaryProgress(
      total: items.count,
      currentTitle: items.first?.title ?? ""
    )
    batchSummaryTask?.cancel()
    batchSummaryTask = Task { [weak self] in
      var succeeded = 0
      var failed = 0
      var skipped = 0
      var stoppedEarly = false
      var stoppedWithItemInFlight = false
      var abortReason: String?

      for (index, item) in items.enumerated() {
        guard let self, generation == self.configurationGeneration else { return }
        if Task.isCancelled {
          stoppedEarly = true
          break
        }
        self.batchSummaryProgress = BatchSummaryProgress(
          total: items.count,
          finished: index,
          succeeded: succeeded,
          failed: failed,
          skipped: skipped,
          currentTitle: item.title,
          isStopping: false
        )

        // 预检到轮到它之间可能已被别的路径总结掉，逐条重读而不是复用预检结果。
        let state = await Task.detached(priority: .utility) {
          Self.batchSummaryState(history, taskID: item.taskID)
        }.value
        guard case let .needsSummary(detail) = state else {
          switch state {
          case .unreadable: failed += 1
          case .alreadySummarized, .withoutContent: skipped += 1
          case .needsSummary: break
          }
          continue
        }

        await summarize(detail)

        // 先等它真的占上通道。没占上有两种可能：一是压根没启动（模型未配置、
        // 存储不可写、数据去向确认被取消），二是快到没被 200ms 轮询采到。
        // 只有库里也没落地总结，才认定是前者。
        let started = await self.waitFor(
          timeoutSeconds: Self.batchSummaryStartTimeoutSeconds,
          condition: { isBusy() }
        )
        // 用户按了停止。这一条**已经发出去了**，模型那边可能还在跑、也可能已经
        // 跑完，落库都会照常发生——把它算成失败是在撒谎。
        //
        // 但也不能就地 break：原来两个取消分支都直接跳出，跳过了下面那段按落库
        // 状态计数的逻辑。于是「在某条刚跑完时按停止」会把一条已经落库的总结报成
        // 「未处理」——用户看到「未处理 4 条，已按你的要求停止」，回到列表却发现
        // 历史里多了一条。数字和事实对不上，比少给信息更糟。
        var stopRequested = false
        if Task.isCancelled {
          stoppedEarly = true
          stopRequested = true
          stoppedWithItemInFlight = started
        }
        if !stopRequested, started {
          // 上限覆盖「弹窗等用户确认 + 长稿生成」。到点仍未空闲不再往下发，
          // 否则后续每一条都会撞上占用中的通道被静默丢弃。
          let finished = await self.waitFor(
            timeoutSeconds: Self.batchSummaryRunTimeoutSeconds,
            condition: { !isBusy() }
          )
          if Task.isCancelled {
            stoppedEarly = true
            stopRequested = true
            stoppedWithItemInFlight = !finished
          } else if !finished {
            abortReason = "上一条一直没有结束，剩下的没有发送。"
          }
        }

        // 还在飞的那条结果未定，不计数——由文案说明它仍在进行。其余情况一律以
        // 落库状态为准，哪怕紧接着就要退出。
        if !stoppedWithItemInFlight {
          let after = await Task.detached(priority: .utility) {
            Self.batchSummaryState(history, taskID: item.taskID)
          }.value
          if case .alreadySummarized = after {
            succeeded += 1
          } else if !stopRequested {
            failed += 1
            if !started, abortReason == nil {
              abortReason = "没能开始总结（可能是模型未配置、本机存储不可写，或数据去向确认被取消）。剩下的没有发送。"
            }
          }
          // 被停止且没跑完：既不算成功也不算失败，它就是「未处理」。停止是用户
          // 自己的选择，把它记成失败会让人以为出了错。
        }
        if stopRequested || abortReason != nil { break }
      }

      guard let self, generation == self.configurationGeneration else { return }
      self.finishBatchSummary(
        total: items.count,
        succeeded: succeeded,
        failed: failed,
        skipped: skipped,
        stoppedEarly: stoppedEarly,
        stoppedWithItemInFlight: stoppedWithItemInFlight,
        abortReason: abortReason
      )
    }
  }

  private func finishBatchSummary(
    total: Int,
    succeeded: Int,
    failed: Int,
    skipped: Int,
    stoppedEarly: Bool,
    stoppedWithItemInFlight: Bool,
    abortReason: String?
  ) {
    batchSummaryProgress = nil
    batchSummaryTask = nil
    var parts: [String] = []
    if succeeded > 0 { parts.append("成功 \(succeeded) 条") }
    if failed > 0 { parts.append("失败 \(failed) 条") }
    if skipped > 0 { parts.append("跳过 \(skipped) 条") }
    let inFlight = stoppedWithItemInFlight ? 1 : 0
    let remaining = total - succeeded - failed - skipped - inFlight
    if remaining > 0 { parts.append("未处理 \(remaining) 条") }
    var message = parts.isEmpty ? "没有条目被处理。" : parts.joined(separator: "，") + "。"
    if stoppedEarly {
      message += " 已按你的要求停止，剩下的没有发送。"
      if stoppedWithItemInFlight {
        // 停止只拦住尚未发出的条目。已经发出去的那次调用照样在跑、照样计费、
        // 完成后照样落库——说成「已停止」会让用户以为没花钱。
        message += " 已经发出的那 1 条仍在进行，完成后会自动出现在历史里。"
      }
    } else if let abortReason {
      message += " " + abortReason
    }
    if failed > 0 { message += " 失败的条目没有产生总结，可以单独重试。" }
    batchSummaryOutcomeMessage = message
    isBatchSummaryOutcomePresented = true
    // 列表上的「已总结/未总结」状态点、左栏计数和当前详情都要跟着走，
    // 否则界面还停在旧状态，用户会以为没生效。
    reload()
    loadDetailForSelection()
  }

  private static func batchSummaryEmptyPlanMessage(_ plan: BatchSummaryPlan) -> String {
    var reasons: [String] = []
    if plan.alreadySummarized > 0 { reasons.append("\(plan.alreadySummarized) 条已有总结") }
    if plan.withoutContent > 0 { reasons.append("\(plan.withoutContent) 条没有正文可发送") }
    if plan.unreadable > 0 { reasons.append("\(plan.unreadable) 条读不出本机记录") }
    guard !reasons.isEmpty else { return "选中的条目里没有可以总结的内容。" }
    return "选中的条目都不需要发送：" + reasons.joined(separator: "，") + "。"
  }

  /// 弹窗里的量级文案。上万之后精确到个位没有意义，反而更难读。
  static func tokenScaleText(_ tokens: Int) -> String {
    if tokens < 1_000 { return "\(tokens)" }
    if tokens < 10_000 { return "\((tokens + 50) / 100 * 100)" }
    let wan = Double(tokens) / 10_000
    return String(format: "%.1f 万", wan)
  }

  var batchSummaryProgressText: String {
    guard let progress = batchSummaryProgress else { return "" }
    if progress.isStopping { return "正在停止批量总结…" }
    return "正在总结 \(min(progress.finished + 1, progress.total))/\(progress.total)：\(progress.currentTitle)"
  }

  // MARK: - 批量翻译

  var canBatchTranslate: Bool {
    history != nil && !isReadOnly && selectedTaskIDs.count > 1
      && batchSummaryProgress == nil && batchTranslationProgress == nil
      && !isPreparingBatchSummary && !isPreparingBatchTranslation && !isDeleting
  }

  var isBatchTranslating: Bool { batchTranslationProgress != nil }

  func requestBatchTranslation(outputLanguage: String) {
    guard canBatchTranslate else { return }
    beginBatchTranslationPlan(
      taskIDs: orderedSelectedTaskIDs(),
      outputLanguage: outputLanguage
    )
  }

  private func beginBatchTranslationPlan(taskIDs: [TaskID], outputLanguage: String) {
    guard let history, !taskIDs.isEmpty else { return }
    isPreparingBatchTranslation = true
    pendingBatchTranslationOutputLanguage = outputLanguage
    let generation = configurationGeneration
    Task { [weak self] in
      let plan = await Task.detached(priority: .utility) {
        Self.batchTranslationPlan(history, taskIDs: taskIDs, outputLanguage: outputLanguage)
      }.value
      self?.receiveBatchTranslationPlan(plan, generation: generation)
    }
  }

  private func receiveBatchTranslationPlan(_ plan: BatchTranslationPlan, generation: UUID) {
    guard generation == configurationGeneration else {
      isPreparingBatchTranslation = false
      pendingBatchTranslationOutputLanguage = nil
      return
    }
    isPreparingBatchTranslation = false
    guard !plan.pending.isEmpty else {
      batchTranslationOutcomeMessage = Self.batchTranslationEmptyPlanMessage(plan)
      isBatchTranslationOutcomePresented = true
      pendingBatchTranslationOutputLanguage = nil
      return
    }
    pendingBatchTranslationPlan = plan
    isBatchTranslationConfirmationPresented = true
  }

  var batchTranslationConfirmationTitle: String {
    let count = pendingBatchTranslationPlan?.pending.count ?? 0
    let language = pendingBatchTranslationOutputLanguage ?? "目标语言"
    return "对选中的 \(count) 条翻译为\(language)？"
  }

  var batchTranslationConfirmationMessage: String {
    guard let plan = pendingBatchTranslationPlan else { return "" }
    var message = "会按列表顺序逐条发送给模型，一次只发一条。"
    message += "预计输入约 \(Self.tokenScaleText(plan.estimatedInputTokens)) tokens"
    message += "（按字数粗估，不含模型返回的部分；实际用量以每条详情里的用量记录为准）。"
    var skipped: [String] = []
    if plan.alreadyTranslated > 0 { skipped.append("\(plan.alreadyTranslated) 条已有翻译") }
    if plan.sameLanguage > 0 { skipped.append("\(plan.sameLanguage) 条已是目标语言") }
    if plan.withoutContent > 0 { skipped.append("\(plan.withoutContent) 条没有正文") }
    if plan.unreadable > 0 { skipped.append("\(plan.unreadable) 条读不出本机记录") }
    if !skipped.isEmpty {
      message += " 另外跳过 " + skipped.joined(separator: "、") + "。"
    }
    message += " 过程中可以随时停止，已完成的条目会保留。"
    return message
  }

  func cancelBatchTranslationRequest() {
    pendingBatchTranslationPlan = nil
    pendingBatchTranslationOutputLanguage = nil
    isBatchTranslationConfirmationPresented = false
  }

  func dismissBatchTranslationOutcome() {
    isBatchTranslationOutcomePresented = false
    batchTranslationOutcomeMessage = ""
  }

  func stopBatchTranslation() {
    guard batchTranslationProgress != nil else { return }
    batchTranslationProgress?.isStopping = true
    batchTranslationTask?.cancel()
  }

  func confirmBatchTranslation(
    translate: @escaping @MainActor (HistoryDetailProjection) async -> Void,
    isBusy: @escaping @MainActor () -> Bool
  ) {
    guard let plan = pendingBatchTranslationPlan,
          let outputLanguage = pendingBatchTranslationOutputLanguage,
          let history,
          !isReadOnly else {
      cancelBatchTranslationRequest()
      return
    }
    pendingBatchTranslationPlan = nil
    pendingBatchTranslationOutputLanguage = nil
    isBatchTranslationConfirmationPresented = false
    let generation = configurationGeneration
    let items = plan.pending
    batchTranslationProgress = BatchTranslationProgress(
      total: items.count,
      currentTitle: items.first?.title ?? ""
    )
    batchTranslationTask?.cancel()
    batchTranslationTask = Task { [weak self] in
      var succeeded = 0
      var failed = 0
      var skipped = 0
      var stoppedEarly = false
      var stoppedWithItemInFlight = false
      var abortReason: String?

      for (index, item) in items.enumerated() {
        guard let self, generation == self.configurationGeneration else { return }
        if Task.isCancelled {
          stoppedEarly = true
          break
        }
        self.batchTranslationProgress = BatchTranslationProgress(
          total: items.count,
          finished: index,
          succeeded: succeeded,
          failed: failed,
          skipped: skipped,
          currentTitle: item.title,
          isStopping: false
        )

        let state = await Task.detached(priority: .utility) {
          Self.batchTranslationState(history, taskID: item.taskID, outputLanguage: outputLanguage)
        }.value
        guard case let .needsTranslation(detail) = state else {
          switch state {
          case .unreadable: failed += 1
          case .alreadyTranslated, .withoutContent, .sameLanguage: skipped += 1
          case .needsTranslation: break
          }
          continue
        }

        await translate(detail)

        let started = await self.waitFor(
          timeoutSeconds: Self.batchSummaryStartTimeoutSeconds,
          condition: { isBusy() }
        )
        var stopRequested = false
        if Task.isCancelled {
          stoppedEarly = true
          stopRequested = true
          stoppedWithItemInFlight = started
        }
        if !stopRequested, started {
          let finished = await self.waitFor(
            timeoutSeconds: Self.batchSummaryRunTimeoutSeconds,
            condition: { !isBusy() }
          )
          if Task.isCancelled {
            stoppedEarly = true
            stopRequested = true
            stoppedWithItemInFlight = !finished
          } else if !finished {
            abortReason = "上一条一直没有结束，剩下的没有发送。"
          }
        }

        if !stoppedWithItemInFlight {
          let after = await Task.detached(priority: .utility) {
            Self.batchTranslationState(history, taskID: item.taskID, outputLanguage: outputLanguage)
          }.value
          if case .alreadyTranslated = after {
            succeeded += 1
          } else if !stopRequested {
            failed += 1
            if !started, abortReason == nil {
              abortReason = "没能开始翻译（可能是模型未配置、本机存储不可写，或数据去向确认被取消）。剩下的没有发送。"
            }
          }
        }
        if stopRequested || abortReason != nil { break }
      }

      guard let self, generation == self.configurationGeneration else { return }
      self.finishBatchTranslation(
        total: items.count,
        succeeded: succeeded,
        failed: failed,
        skipped: skipped,
        stoppedEarly: stoppedEarly,
        stoppedWithItemInFlight: stoppedWithItemInFlight,
        abortReason: abortReason
      )
    }
  }

  private func finishBatchTranslation(
    total: Int,
    succeeded: Int,
    failed: Int,
    skipped: Int,
    stoppedEarly: Bool,
    stoppedWithItemInFlight: Bool,
    abortReason: String?
  ) {
    batchTranslationProgress = nil
    batchTranslationTask = nil
    var parts: [String] = []
    if succeeded > 0 { parts.append("成功 \(succeeded) 条") }
    if failed > 0 { parts.append("失败 \(failed) 条") }
    if skipped > 0 { parts.append("跳过 \(skipped) 条") }
    let inFlight = stoppedWithItemInFlight ? 1 : 0
    let remaining = total - succeeded - failed - skipped - inFlight
    if remaining > 0 { parts.append("未处理 \(remaining) 条") }
    var message = parts.isEmpty ? "没有条目被处理。" : parts.joined(separator: "，") + "。"
    if stoppedEarly {
      message += " 已按你的要求停止，剩下的没有发送。"
      if stoppedWithItemInFlight {
        message += " 已经发出的那 1 条仍在进行，完成后会自动出现在历史里。"
      }
    } else if let abortReason {
      message += " " + abortReason
    }
    if failed > 0 { message += " 失败的条目没有产生翻译，可以单独重试。" }
    batchTranslationOutcomeMessage = message
    isBatchTranslationOutcomePresented = true
    reload()
    loadDetailForSelection()
  }

  private static func batchTranslationEmptyPlanMessage(_ plan: BatchTranslationPlan) -> String {
    var reasons: [String] = []
    if plan.alreadyTranslated > 0 { reasons.append("\(plan.alreadyTranslated) 条已有翻译") }
    if plan.sameLanguage > 0 { reasons.append("\(plan.sameLanguage) 条已是目标语言") }
    if plan.withoutContent > 0 { reasons.append("\(plan.withoutContent) 条没有正文可发送") }
    if plan.unreadable > 0 { reasons.append("\(plan.unreadable) 条读不出本机记录") }
    guard !reasons.isEmpty else { return "选中的条目里没有可以翻译的内容。" }
    return "选中的条目都不需要发送：" + reasons.joined(separator: "，") + "。"
  }

  var batchTranslationProgressText: String {
    guard let progress = batchTranslationProgress else { return "" }
    if progress.isStopping { return "正在停止批量翻译…" }
    return "正在翻译 \(min(progress.finished + 1, progress.total))/\(progress.total)：\(progress.currentTitle)"
  }

  // MARK: - 脑图

  /// LLM 抽大纲的输入上限；超过时截前段——脑图是压缩，尾部损失可接受。
  private static let mindMapInputCharacterLimit = 20_000

  func mindMapState(for taskID: TaskID) -> TranscriptTidyUIState {
    mindMapTaskID == taskID ? mindMapState : .idle
  }

  var mindMapTokenSummary: String? {
    guard let record = mindMapRecord, let total = record.totalTokens else { return nil }
    if let prompt = record.promptTokens, let completion = record.completionTokens {
      return "用量 \(total)（输入 \(prompt) / 输出 \(completion)）"
    }
    return "\(total) tokens"
  }

  /// 渲染始终从大纲现算，主题切换与编辑都不花 token。
  func mindMapSVG() -> String? {
    guard let record = mindMapRecord else { return nil }
    return MindMapSVGRenderer.render(
      outline: record.outline,
      theme: MindMapTheme.named(record.themeID)
    )
  }

  /// 优先总结产物（脑图本质是压缩，喂总结质量最好也省 token）；
  /// 没有总结时用最新正文 snapshot（整理稿保存后就是最新正文）。
  private func mindMapSourceText() -> String? {
    guard let detail else { return nil }
    return Self.mindMapSourceText(in: detail)
  }

  private static func mindMapSourceText(in detail: HistoryDetailProjection) -> String? {
    let summary = detail.runs
      .filter { $0.run.kind == .summarize && $0.run.status == .completed }
      .compactMap { $0.artifact?.bodyText.trimmingCharacters(in: .whitespacesAndNewlines) }
      .last { !$0.isEmpty }
    let source = summary
      ?? LayeredSourceDocument.modelInput(from: VideoTranscriptScope(detail))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !source.isEmpty else { return nil }
    return String(source.prefix(Self.mindMapInputCharacterLimit))
  }

  /// 原文少于这么多字时不画脑图。一两句话的推文画出来只有一个中心加两三片叶子，
  /// 比原文还难读，还白花一次模型调用（2026-10-03 发布前走查）。
  nonisolated static let mindMapMinimumSourceCharacters = 200
  nonisolated static let mindMapTooShortReason = "原文只有几句话，用不上脑图"

  /// 只看原文，不看总结：总结再长也是从这几句话里扩出来的。
  static func isTooShortForMindMap(_ detail: HistoryDetailProjection) -> Bool {
    LayeredSourceDocument.modelInput(from: VideoTranscriptScope(detail))
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .count < mindMapMinimumSourceCharacters
  }

  /// 「生成脑图」为什么现在不能点。可用时返回 nil。
  ///
  /// 判断和理由必须是同一份：按钮的 disabled 由本方法推导，不能再各写一套门禁。
  func mindMapUnavailableReason(taskID: TaskID) -> String? {
    guard let detail, detail.task.id == taskID else { return "请先选中这条记录" }
    if isReadOnly { return "这份历史当前只能浏览" }
    if history?.mindMapStore == nil { return "本地脑图存储还没准备好" }
    if mindMapExtractor == nil { return "需先在设置里配置聊天模型" }
    if mindMapState(for: taskID).isActive { return "正在生成脑图…" }
    if mindMapSourceText() == nil { return "还没有可用来生成脑图的文字" }
    // 和总结、翻译同一道闸：只有占位说明时，脑图只会画出「还没有转写」几个字（2026-10-01 自查）。
    if let body = detail.snapshots.last?.bodyText, LocalImportDocument.isUntranscribedPlaceholder(body) {
      return "待转写：先点「转写」，有了文字稿再生成脑图"
    }
    if Self.isTooShortForMindMap(detail) { return Self.mindMapTooShortReason }
    return nil
  }

  func canGenerateMindMap(taskID: TaskID) -> Bool {
    mindMapUnavailableReason(taskID: taskID) == nil
  }

  func requestMindMapGeneration(taskID: TaskID) {
    guard canGenerateMindMap(taskID: taskID) else { return }
    presentOrSkipConsent(.mindMap, present: {
      $0.isMindMapConfirmationPresented = true
    }, proceed: { $0.confirmMindMapGeneration() })
  }

  /// 能力授权记录落在哪。测试里换成独立 suite——授权是持久的，用默认域会让
  /// 前一条用例的「同意」漏进后一条，确认框该弹的时候不弹。
  var capabilityConsentDefaults: UserDefaults = .standard

  func cancelMindMapConfirmation() { isMindMapConfirmationPresented = false }

  /// 第一次弹确认框，之后直接走。
  ///
  /// 三处能力（在线转写、转写整理、脑图）此前每跑一次都弹一次同样的框。留一次
  /// 说明是必要的，重复到第十次就只剩肌肉记忆——用户学会的是「看到框就点确认」，
  /// 那时它已经不是知情同意了。授权记录见 `CapabilityConsent`，撤销在设置里。
  ///
  /// `proceed` 走的就是「确认」按钮那条路径，不另开一条分支：确认框跳过之后，
  /// 后面的流程必须和点了确认完全一样，否则跳过就成了另一种执行。
  private func presentOrSkipConsent(
    _ capability: CapabilityConsent,
    present: (HistoryViewModel) -> Void,
    proceed: (HistoryViewModel) -> Void
  ) {
    if CapabilityConsent.isGranted(capability, defaults: capabilityConsentDefaults) {
      proceed(self)
    } else {
      present(self)
    }
  }

  /// 生成脑图的开始时间：状态行显示「已等 N 秒」（原来最长三分钟只有一句「生成中…」）。
  private(set) var mindMapStartedAt: Date?
  @ObservationIgnored private var mindMapGenerationTask: Task<Void, Never>?

  /// 脑图生成的「停止」（2026-10-01 体检：原来点了就只能等）。
  func cancelMindMapGeneration() {
    guard mindMapState.isActive else { return }
    mindMapGenerationTask?.cancel()
    mindMapGenerationTask = nil
    mindMapState = .cancelled
    mindMapStartedAt = nil
  }

  func confirmMindMapGeneration() {
    CapabilityConsent.grant(.mindMap, defaults: capabilityConsentDefaults)
    isMindMapConfirmationPresented = false
    guard let detail, let taskID = selectedTaskID, detail.task.id == taskID,
          let text = mindMapSourceText() else {
      mindMapState = .failed(MindMapOutlineError.emptyInput.userMessage)
      return
    }
    beginMindMapGeneration(
      taskID: taskID,
      text: text,
      existingRecord: mindMapRecord
    )
  }

  /// 自动队列按任务自己的 detail 生成；不读取或替换当前 UI 的 mindMapRecord。
  @discardableResult
  private func startMindMapGenerationAuto(
    detail: HistoryDetailProjection,
    existingRecord: TaskMindMapRecord?
  ) -> Bool {
    guard history?.mindMapStore != nil, mindMapExtractor != nil, !isReadOnly,
          !mindMapState.isActive,
          !Self.isTooShortForMindMap(detail),
          let text = Self.mindMapSourceText(in: detail) else { return false }
    CapabilityConsent.grant(.mindMap, defaults: capabilityConsentDefaults)
    beginMindMapGeneration(
      taskID: detail.task.id,
      text: text,
      existingRecord: existingRecord
    )
    return true
  }

  private func beginMindMapGeneration(
    taskID: TaskID,
    text: String,
    existingRecord: TaskMindMapRecord?
  ) {
    guard let history, let mindMapExtractor, let store = history.mindMapStore else {
      mindMapState = .failed(MindMapOutlineError.emptyInput.userMessage)
      return
    }
    mindMapTaskID = taskID
    mindMapState = .running
    // 新生成的脑图默认跟随 App 主题（深色界面里大片浅色底很突兀）；
    // 已保存过的记录保留原有风格，用户在卡片上的手动切换不受影响。
    let existingThemeID = existingRecord?.themeID
      ?? (AppearanceTheme.currentPrefersDarkGeneratedArtwork()
        ? MindMapTheme.darkCode.id
        : MindMapTheme.minimalLight.id)
    let createdAt = existingRecord?.createdAtMilliseconds ?? nowMilliseconds()
    mindMapStartedAt = Date()
    mindMapGenerationTask = Task { [weak self] in
      guard let self else { return }
      do {
        let frequentList = self.frequentTagStore?.allowedNames ?? []
        let existingTagNames = frequentList.isEmpty
          ? await Task.detached(priority: .userInitiated) {
            HistoryTagVocabulary.topNames(from: (try? history.navigationCounts().tags) ?? [])
          }.value
          : frequentList
        let outcome = try await mindMapExtractor.extractOutline(
          text: text, model: nil, existingTags: existingTagNames
        )
        try Task.checkCancellation()
        // 这里**不能**用 `selectedTaskID == taskID` 提前 return。
        //
        // 生成要几十秒，期间用户很可能切走。原来在保存之前就 return：token 已经
        // 花掉、大纲被丢弃、mindMapState 永远停在 .running、mindMapTaskID 仍指向
        // 这一条。回来后 receiveDetail 的 `if mindMapTaskID != taskID` 不成立，
        // 状态不会重置；canGenerateMindMap 因 .isActive 为 false，而 mindMapRecord
        // 为 nil，于是脑图区两个分支都不满足——**整块 UI 消失**，本次进程内再也
        // 无法为这条生成脑图。
        //
        // 正确做法与旁边的整理路径一致：结果照存（它属于 taskID，与此刻选中谁无关），
        // 只在更新 UI 前判断是否仍停留在这一条。
        let record = TaskMindMapRecord(
          taskID: taskID,
          outline: outcome.outline,
          themeID: existingThemeID,
          userEdited: false,
          provider: "configured_provider",
          model: nil,
          promptTokens: outcome.promptTokens,
          completionTokens: outcome.completionTokens,
          totalTokens: outcome.totalTokens,
          createdAtMilliseconds: createdAt,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        try await Task.detached(priority: .userInitiated) { try store.saveMindMap(record) }.value
        // 已落库。即使用户切走了，也必须把 .running 收掉——否则回到这条时状态
        // 仍是「生成中」，而 UI 会因此既不显示结果也不显示入口。
        if self.mindMapTaskID == taskID { self.mindMapState = .completed }
        // 记账与打标签都属于「这条记录的事实」，与此刻选中谁无关，必须排在选中态
        // 守卫**之前**。原来排在后面：切走条目时 token 照花、脑图照存，台账却少记
        // 这一笔——而「全文 token 总和」只累加 runs 和台账，不读 mindMapRecord 上的
        // token 列，于是那笔开销永久消失。标签同理，会漏掉本该加上的主题标签。
        await self.recordTokenUsage(
          taskID: taskID, operation: "mind_map",
          promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens,
          totalTokens: outcome.totalTokens
        )
        // 只写模型给出的跨文章主题标签；分支标题是章节结构，永不进标签系统。
        // 和总结的自动标签同一条规矩：已有的照库里的写法用，新标签最多一个。
        let proposedTags = outcome.outline.tags ?? []
        let frequentStore = self.frequentTagStore
        let tagged = await Task.detached(priority: .utility) { () -> Bool in
          guard !proposedTags.isEmpty else { return false }
          let topicTags: [String]
          if !frequentList.isEmpty, let frequentStore {
            // 常用标签表非空：只写表里的，表外的进「建议加入」。
            let split = FrequentTagPolicy.filter(
              proposedTags.compactMap(HistoryTag.init(rawValue:)), allowed: frequentStore.allowedNames
            )
            frequentStore.recordSuggestions(split.rejected)
            topicTags = split.accepted.map(\.name)
          } else {
            topicTags = HistoryTagVocabulary.limitingNewTagNames(proposedTags, existing: existingTagNames)
          }
          // 模型不得写系统标记和「真人口播」，不论常用表空不空。
          let safeTags = FrequentTagPolicy.strippingModelForbidden(names: topicTags)
          guard !safeTags.isEmpty else { return false }
          return (try? history.addTags(safeTags, to: taskID)) != nil
        }.value
        guard self.selectedTaskID == taskID else { return }
        self.mindMapRecord = record
        guard self.selectedTaskID == taskID else { return }
        if tagged {
          self.loadDetailForSelection()
          self.reloadAvailableTags()
          self.reloadNavigationCounts()
        }
      } catch {
        // 失败同样不能提前 return：切走后状态若停在 .running，回来时脑图区会
        // 整块消失（既没有结果可显示，入口又因 .isActive 被禁用）。
        guard self.mindMapTaskID == taskID else { return }
        if let failure = error as? TranscriptTidyError {
          self.mindMapState = .failed(failure.userMessage)
        } else if let failure = error as? MindMapOutlineError {
          self.mindMapState = .failed(failure.userMessage)
        } else {
          self.mindMapState = .failed(MindMapOutlineError.invalidJSON.userMessage)
        }
      }
    }
  }

  /// 用户改错别字后的保存：纯本地，不再经过模型。
  func updateMindMapOutline(taskID: TaskID, outline: MindMapOutline) {
    guard let store = history?.mindMapStore, let existing = mindMapRecord,
          existing.taskID == taskID, !isReadOnly else { return }
    let clamped = outline.clamped()
    guard !clamped.title.isEmpty, !clamped.branches.isEmpty else { return }
    let record = TaskMindMapRecord(
      taskID: taskID,
      outline: clamped,
      themeID: existing.themeID,
      userEdited: true,
      provider: existing.provider,
      model: existing.model,
      promptTokens: existing.promptTokens,
      completionTokens: existing.completionTokens,
      totalTokens: existing.totalTokens,
      createdAtMilliseconds: existing.createdAtMilliseconds,
      updatedAtMilliseconds: nowMilliseconds()
    )
    mindMapRecord = record
    persistMindMap(record, store: store, failureMessage: "脑图修改没能保存到本机，请检查存储后重试。重新打开这条记录会回到上一次保存的版本。")
  }

  func updateMindMapTheme(taskID: TaskID, themeID: String) {
    // `!isReadOnly` 和改大纲那条是同一道闸，漏在这里的后果更隐蔽：换配色只是拨一下
    // Picker，界面立刻变了，底下却在往一份只读资料库写。
    guard let store = history?.mindMapStore, let existing = mindMapRecord,
          existing.taskID == taskID, existing.themeID != themeID, !isReadOnly else { return }
    let record = TaskMindMapRecord(
      taskID: taskID,
      outline: existing.outline,
      themeID: MindMapTheme.named(themeID).id,
      userEdited: existing.userEdited,
      provider: existing.provider,
      model: existing.model,
      promptTokens: existing.promptTokens,
      completionTokens: existing.completionTokens,
      totalTokens: existing.totalTokens,
      createdAtMilliseconds: existing.createdAtMilliseconds,
      updatedAtMilliseconds: nowMilliseconds()
    )
    mindMapRecord = record
    persistMindMap(record, store: store, failureMessage: "脑图配色没能保存到本机，请检查存储后重试。重新打开这条记录会回到上一次保存的版本。")
  }

  /// 脑图的本地保存：先上屏、后落库，所以**必须**有失败出口。
  ///
  /// 原来两处都是 `Task.detached { try? store.saveMindMap(record) }`——改完大纲或换完
  /// 配色，界面立刻变了，写库失败却完全无声。下次打开这条记录编辑就没了，中间没有任何
  /// 提示，表现和「删掉的摘录刷新后复活」是同一类：先上屏后落库而落库没有出口。
  ///
  /// 这里不改成「先落库再上屏」：脑图编辑是连续操作（改一个字就存一次），同步等写库会
  /// 让编辑器卡顿。异步保存 + 明确的失败提示是这条路径更合适的取舍。
  private func persistMindMap(
    _ record: TaskMindMapRecord,
    store: any MindMapStoring,
    failureMessage: String
  ) {
    // 链式排队：连续两次保存（改大纲、紧接着换配色）各自 detached 时
    // 先后不定，旧记录后落库会把新编辑盖掉。上屏顺序在主线程上本来
    // 就是对的，落库只要按同样顺序执行，最后一版就一定是最新的。
    mindMapSaveTask = Task.detached(priority: .userInitiated) { [weak self, previous = mindMapSaveTask] in
      await previous?.value
      do {
        try store.saveMindMap(record)
      } catch {
        await MainActor.run { self?.annotationFailureMessage = failureMessage }
      }
    }
  }

  /// 脑图 + 原文合并导出的自包含 HTML（SVG 内联，无外部依赖）。
  func mindMapCombinedExportHTML() -> String? {
    guard let svg = mindMapSVG(), let detail else { return nil }
    let title = detail.snapshots.last?.title ?? mindMapRecord?.outline.title ?? ProductDisplay.name
    let body = detail.snapshots.last?.bodyText ?? ""
    let paragraphs = body
      .components(separatedBy: "\n\n")
      .map { "<p>\(Self.htmlEscaped($0))</p>" }
      .joined(separator: "\n")
    return """
    <!DOCTYPE html>
    <html lang="zh"><head><meta charset="utf-8"><title>\(Self.htmlEscaped(title))</title>
    <style>
    body { max-width: 860px; margin: 40px auto; padding: 0 24px; font-family: 'PingFang SC', -apple-system, sans-serif; line-height: 1.8; color: #222; }
    .map { margin: 24px 0 40px; } .map svg { max-width: 100%; height: auto; }
    p { margin: 0 0 1em; }
    </style></head><body>
    <h1>\(Self.htmlEscaped(title))</h1>
    <div class="map">\(svg)</div>
    \(paragraphs)
    </body></html>
    """
  }

  private static func htmlEscaped(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }

  /// The latest persisted transcript snapshot. Tidy re-reads it from the
  /// detail projection instead of the streaming buffer so a tidy after
  /// relaunch works on exactly what history shows.
  private static func latestTranscriptText(in detail: HistoryDetailProjection) -> String? {
    let text = VideoTranscriptScope(detail).currentTranscriptSnapshot()?
      .bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    return text?.isEmpty == false ? text : nil
  }

  /// 这份媒体是不是「这次捕获」落下的。`snapshotID` 为空表示调用方没有捕获快照（旧路径）。
  private static func isMediaForCapture(_ media: MediaAsset?, snapshotID: ContentSnapshotID?) -> Bool {
    guard let media else { return false }
    guard let snapshotID else { return true }
    return media.snapshotID == snapshotID
  }

  /// 听写还原要带着标题和配文，模型才能把口误还原成课上更可能说的词。
  private static func transcriptTidyContext(
    for detail: HistoryDetailProjection,
    transcript: String
  ) -> TranscriptTidyContext {
    let captionSnapshot = LayeredSourceDocument.captionSnapshot(in: detail.snapshots)
    let title = captionSnapshot?.title ?? detail.snapshots.last?.title
    let caption = captionSnapshot.map(LayeredSourceDocument.body(of:))
    return TranscriptTidyContext(title: title, caption: caption, transcript: transcript)
  }

  /// 刚完成的转写优先用流式缓冲：detail 快照要等一次异步刷新才包含新稿，
  /// 「转写后自动整理」不能因为这个窗口而空转。
  private func tidySourceText(taskID: TaskID, style: TidyStyle) -> String? {
    if style == .subtitles {
      guard let detail, detail.task.id == taskID,
            let snapshot = LayeredSourceDocument.subtitleSnapshot(in: detail.snapshots) else {
        return nil
      }
      let body = LayeredSourceDocument.body(of: snapshot)
      return body.isEmpty ? nil : body
    }
    if transcriptionTaskID == taskID, transcriptionState == .completed {
      let text = transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { return text }
    }
    guard let detail, detail.task.id == taskID else { return nil }
    return Self.machineTranscriptText(in: detail) ?? Self.latestTranscriptText(in: detail)
  }

  /// 重新校对的底稿：最近一份**机器听写稿**，而不是上次的校对稿。
  ///
  /// 拿校对稿再校对，上一次的错（某段没校成、某段被错配覆盖）会一路带下去：2026-09-28
  /// 一次错配把开头 4 分钟换成了结尾的内容，再点「校对转写稿」也补不回来。
  private static func machineTranscriptText(in detail: HistoryDetailProjection) -> String? {
    let text = VideoTranscriptScope(detail).currentTranscriptSnapshots().last(where: {
      $0.captureMethod != "openai_compatible_chat_tidy"
    })?.bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    return text?.isEmpty == false ? text : nil
  }

  /// 「整理排版」为什么现在不能点。可用时返回 nil。
  func noteTidyUnavailableReason(taskID: TaskID) -> String? {
    guard let detail, detail.task.id == taskID, history != nil else { return "请先选中这条笔记" }
    if isReadOnly { return "这份历史当前只能浏览" }
    if transcriptTidier == nil { return "需先在设置里配置聊天模型" }
    if transcriptTidyState(for: taskID).isActive { return "正在整理…" }
    guard let snapshot = detail.snapshots.last,
          !MarkdownNoteFrontmatter.parse(snapshot.bodyText).body
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "先写点东西，才有内容可整理"
    }
    return nil
  }

  func canTidyNote(taskID: TaskID) -> Bool { noteTidyUnavailableReason(taskID: taskID) == nil }

  /// 整理一条笔记的排版。
  ///
  /// 不走转写那条路径：那一条会 `beginTaskTranscription` 并把结果写成一份
  /// **转写快照**，笔记因此会凭空多出一条「本机转写」来源。笔记的整理就是把
  /// 自己的正文换成整理后的版本，改的是同一份 snapshot。
  func requestNoteTidy(taskID: TaskID, model: String?) {
    guard let history, let transcriptTidier, let detail, detail.task.id == taskID,
          canTidyNote(taskID: taskID), let snapshot = detail.snapshots.last else { return }
    let original = snapshot.bodyText
    let body = MarkdownNoteFrontmatter.parse(original).body
    let requestID = UUID()
    transcriptTidyRequestID = requestID
    transcriptTidyTaskID = taskID
    transcriptTidyState = .running
    transcriptTidyTokenSummary = nil
    transcriptTidyTask?.cancel()
    transcriptTidyTask = Task { [weak self] in
      do {
        let outcome = try await transcriptTidier.tidy(
          text: body,
          model: model?.trimmingCharacters(in: .whitespacesAndNewlines),
          style: .note
        )
        guard let self, self.transcriptTidyRequestID == requestID else { return }
        let tidied = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tidied.isEmpty else {
          self.transcriptTidyState = .failed("模型没有返回内容；原文没有改动。")
          return
        }
        // frontmatter 原样保留：整理的是正文，不是元数据。
        let newText: String = if !body.isEmpty, let range = original.range(of: body) {
          original.replacingCharacters(in: range, with: tidied)
        } else {
          tidied
        }
        // 写库在 worker 串行队列上；await 回来后要再验 requestID，
        // 这段时间里可能已经发起了新一轮整理。
        let saved = await self.worker.updateSnapshotBodyText(
          history,
          taskID: taskID,
          snapshotID: snapshot.id,
          bodyText: newText,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptTidyRequestID == requestID else { return }
        guard case .success = saved else {
          self.transcriptTidyState = .failed("整理完成但没能保存；原文没有改动。")
          return
        }
        self.transcriptTidyState = Self.tidyStateAfterSaving(outcome, style: .note)
        self.transcriptTidyTokenSummary = Self.tidyTokenSummary(outcome)
        // 笔记整理也花 token：写进现有用量台账，重启后合计不丢（不改表结构）。
        await self.recordTokenUsage(
          taskID: taskID, operation: "note_tidy",
          promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens,
          totalTokens: outcome.totalTokens
        )
        self.refreshDetailAfterTranscription(taskID: taskID)
      } catch {
        guard let self, self.transcriptTidyRequestID == requestID else { return }
        let message = (error as? TranscriptTidyError)?.userMessage
          ?? "整理失败，请稍后重试。原文没有改动。"
        self.transcriptTidyState = .failed(message)
      }
    }
  }

  func canTidyTranscript(taskID: TaskID) -> Bool {
    transcriptTidyUnavailableReason(taskID: taskID) == nil
  }

  /// 每一条「发给聊天模型」的入口共用的前置闸。
  ///
  /// 抽出来不是为了少写几行：`requestTranscriptTidy` 之后会写库、并把正文发到外部
  /// 模型。新增的整理入口漏掉只读或模型这两条，症状不是按钮该灰没灰，而是在一份
  /// 只读资料库上真的写、真的把正文发出去——「校对字幕」上线时正是这么漏的。
  /// 共用一份，新入口就不可能各写各的。
  private func tidyGateUnavailableReason(taskID: TaskID) -> String? {
    guard let detail, detail.task.id == taskID, history != nil else { return "请先选中这条记录" }
    if isReadOnly { return "这份历史当前只能浏览" }
    if transcriptTidier == nil { return "需先在设置里配置聊天模型" }
    return nil
  }

  /// 「整理文稿」为什么现在不能点。可用时返回 nil。
  ///
  /// 这个按钮同时受五个条件约束，任何一条不满足都会让它变灰。而灰按钮在 SwiftUI 里
  /// 颜色很淡、和旁边的说明文字混在一起，用户扫一眼根本注意不到它的存在——实际发生过
  /// 「一直没看到这个功能」的反馈，功能其实一直都在。
  ///
  /// 所以判断和理由必须写在一起：`canTidyTranscript` 直接由本方法推导，两者不可能各改
  /// 各的而说法不一致。顺序按「用户最可能撞上」排，先报最需要先解决的那个。
  func transcriptTidyUnavailableReason(taskID: TaskID) -> String? {
    if let reason = tidyGateUnavailableReason(taskID: taskID) { return reason }
    if transcriptionState(for: taskID).isActive { return "转写进行中，完成后即可整理" }
    if transcriptTidyState(for: taskID).isActive { return "正在整理…" }
    guard let text = tidySourceText(taskID: taskID, style: .transcript) else { return "需先完成转写，才有文稿可整理" }
    // 没人说话、听写只出了一个词（「you」「我」）：没有可校对的内容，不把这个词发给模型。
    if LocalTranscriptQuality.isNoSpeechArtifact(text) { return "没有识别到说话声，没有可校对的内容" }
    return nil
  }

  func canTidySubtitles(taskID: TaskID) -> Bool {
    subtitleTidyUnavailableReason(taskID: taskID) == nil
  }

  /// 「校对字幕」为什么现在不能点。可用时返回 nil。
  ///
  /// 前半段和听写共用闸门，后半段刻意不同：**不**看「听写进行中」。画面字幕和听写
  /// 是两条独立来源，本就可以先后跑、也可以只跑其中一条，拿听写的状态挡字幕等于把
  /// 那份独立性又绑了回去。真正冲突的是共用的整理状态机，所以查的是它。
  func subtitleTidyUnavailableReason(taskID: TaskID) -> String? {
    if let reason = tidyGateUnavailableReason(taskID: taskID) { return reason }
    if subtitleState(for: taskID).isActive { return "正在读取画面字幕…" }
    if transcriptTidyState(for: taskID).isActive { return "正在校对…" }
    if tidySourceText(taskID: taskID, style: .subtitles) == nil { return "需先读取画面字幕，才有字幕可校对" }
    return nil
  }

  func requestTranscriptTidy(taskID: TaskID, model: String?, style: TidyStyle = .transcript) {
    // 已经在跑就当没点。走下面的失败分支会把 running 踩成 failed，等于用一次
    // 无效点击杀掉界面上那条正在跑的进度。
    guard !transcriptTidyState.isActive else { return }
    // 拦截理由要照实说。这里原本无论被什么条件拦下都报「没有文稿」，于是只读、
    // 没配模型这些真实原因全被同一句话盖住，把人引向完全无关的方向。
    let blockedReason = style == .subtitles
      ? subtitleTidyUnavailableReason(taskID: taskID)
      : transcriptTidyUnavailableReason(taskID: taskID)
    guard let detail, detail.task.id == taskID, blockedReason == nil,
          let text = tidySourceText(taskID: taskID, style: style) else {
      transcriptTidyTaskID = taskID
      transcriptTidyState = .failed(blockedReason ?? TranscriptTidyError.emptyTranscript.userMessage)
      return
    }
    pendingTranscriptTidyContext = .init(
      taskID: taskID,
      detail: detail,
      text: text,
      platform: detail.media?.platform ?? detail.snapshots.last?.platform ?? "local_video",
      model: model?.trimmingCharacters(in: .whitespacesAndNewlines),
      tidyContext: tidyContextWithKnownNames(for: detail, transcript: text, style: style),
      style: style,
      targetSnapshotID: style == .subtitles
        ? LayeredSourceDocument.subtitleSnapshot(in: detail.snapshots)?.id
        : nil
    )
    presentOrSkipConsent(.transcriptTidy, present: {
      $0.isTranscriptTidyConfirmationPresented = true
    }, proceed: { $0.confirmTranscriptTidy() })
  }

  /// 手动转写完成后的自动整理仍然作用于当前详情；保留这条 UI 入口，并与
  /// 后台队列的显式 detail 重载汇入同一执行状态机。
  func startTranscriptTidyAuto(taskID: TaskID, model: String?) {
    requestTranscriptTidy(taskID: taskID, model: model)
    if isTranscriptTidyConfirmationPresented {
      isTranscriptTidyConfirmationPresented = false
      confirmTranscriptTidy()
    }
  }

  /// 一次转写（本机或在线、手动点的或后来补的）刚刚完成：设置里开着「自动校对」就接着校对。
  ///
  /// 2026-08-18 曾把这一步删掉，只留新内容自动流程里的校对。结果保存时没下载到视频、
  /// 之后手动补转写的条目永远停在未校对的听写原稿上——「一个麦当就是一个额头」这类
  /// 错字原样进了总结和翻译（2026-10-03 实测：自动校对开着，这条却一次没校对）。
  ///
  /// 还在自动流程里的条目不管：那边转写完会自己校对，这里再来一次就是重复调用模型。
  /// 从库里重读这条，不用当前详情：转写完成那一刻详情未必已刷新，用户也可能切走了。
  func continueWithTidyAfterTranscription(taskID: TaskID, autoTidyEnabled: Bool, model: String?) {
    // 自动队列转的稿子：用掉这个记号就算数，不校对（不调用付费模型）。
    let wasAutomaticQueue = automaticallyTranscribedTaskIDs.remove(taskID) != nil
    guard autoTidyEnabled, !wasAutomaticQueue, !autoPipelineQueuedTaskIDs.contains(taskID) else { return }
    Task { [weak self] in
      guard let self, let stored = await self.loadStoredDetail(taskID: taskID) else { return }
      self.startTranscriptTidyAuto(detail: stored, model: model)
    }
  }

  /// 自动队列版本：设置里的开关已经是持久授权，因此直接构造这条任务自己的
  /// context；不要求它仍然是列表当前项。
  @discardableResult
  private func startTranscriptTidyAuto(
    detail: HistoryDetailProjection,
    model: String?
  ) -> Bool {
    guard history != nil, transcriptTidier != nil, !isReadOnly,
          !transcriptTidyState.isActive,
          let text = Self.latestTranscriptText(in: detail) else { return false }
    // 自动队列只校对听写稿：画面字幕是手动触发的，不该在后台悄悄改它。
    let context = PendingTranscriptTidyContext(
      taskID: detail.task.id,
      detail: detail,
      text: text,
      platform: detail.media?.platform ?? detail.snapshots.last?.platform ?? "local_video",
      model: model?.trimmingCharacters(in: .whitespacesAndNewlines),
      tidyContext: tidyContextWithKnownNames(for: detail, transcript: text, style: .transcript),
      style: .transcript,
      targetSnapshotID: nil
    )
    CapabilityConsent.grant(.transcriptTidy, defaults: capabilityConsentDefaults)
    beginTranscriptTidy(context)
    return true
  }

  // MARK: - 校对存疑与常用名字（第二批「录音校对变轻松」）

  /// 听写校对带上名字表；字幕校对不带（名字表是给听写里的人名、术语用的）。
  private func tidyContextWithKnownNames(
    for detail: HistoryDetailProjection, transcript: String, style: TidyStyle
  ) -> TranscriptTidyContext {
    var context = Self.transcriptTidyContext(for: detail, transcript: transcript)
    if style == .transcript, let store = knownNameStore {
      context.knownNames = Array(store.names.prefix(KnownNamePolicy.maximumNames))
    }
    return context
  }

  /// 校对成功保存后：记下存疑清单和「改了几处」。没有存疑也要清掉上一次的旧清单。
  private func recordProofreadResult(
    taskID: TaskID, original: String, outcome: TranscriptTidyOutcome, style: TidyStyle
  ) async {
    guard style == .transcript, let store = transcriptDoubtStore else { return }
    let revised = outcome.text
    let doubts = outcome.doubts
    let history = self.history
    await Task.detached(priority: .utility) {
      let changeCount = TranscriptDoubtParser.changeCount(original: original, revised: revised)
      store.replace(taskID: taskID.rawValue, doubts: doubts, changeCount: changeCount) {
        // 只有存疑清单超过上限时才会走到这里：查一下哪些记录已经不在库里，优先淘汰它们。
        history.flatMap { try? $0.existingTaskIDs(in: store.taskIDs) }
      }
    }.value
    proofreadRevision += 1
  }

  func doubtEntry(taskID: TaskID) -> TranscriptDoubtEntry? {
    _ = proofreadRevision
    return transcriptDoubtStore?.entry(taskID: taskID.rawValue)
  }

  /// 校对稿（不是机器原稿）那条快照。存疑的采纳只改它，原稿永远不动。
  private func tidiedSnapshot(in detail: HistoryDetailProjection) -> ContentSnapshot? {
    VideoTranscriptScope(detail).currentTranscriptSnapshots().last {
      $0.captureMethod == ProcessStepRecord.tidyCaptureMethod
    }
  }

  /// 采纳一处：把校对稿里的原文片段换成建议。片段已经找不到（用户手改过）就只提示，不乱改。
  @discardableResult
  func adoptDoubt(taskID: TaskID, doubtID: String) -> Bool {
    adoptDoubts(taskID: taskID, doubtIDs: [doubtID])
  }

  @discardableResult
  func adoptDoubts(taskID: TaskID, doubtIDs: [String]) -> Bool {
    guard let history, !isReadOnly, let detail, detail.task.id == taskID,
          let store = transcriptDoubtStore, let entry = store.entry(taskID: taskID.rawValue) else { return false }
    // 以库里此刻最新的校对稿为底，不用界面上缓存的 `detail`：连点两次「采纳」时，
    // 第二次的 `detail` 还是第一次采纳之前的稿子，直接在它上面改会把第一次的改动盖掉。
    guard let latest = try? history.detail(taskID: taskID), let snapshot = tidiedSnapshot(in: latest) else { return false }
    var body = snapshot.bodyText
    var adopted: [String] = []
    var missing = 0
    for id in doubtIDs {
      guard let doubt = entry.doubts.first(where: { $0.id == id }), doubt.status == .pending else { continue }
      if let next = TranscriptDoubtParser.applying(doubt, to: body) {
        body = next
        adopted.append(id)
      } else {
        missing += 1
      }
    }
    if !adopted.isEmpty {
      do {
        try history.updateSnapshotBodyText(
          taskID: taskID, snapshotID: snapshot.id, bodyText: body,
          updatedAtMilliseconds: nowMilliseconds()
        )
      } catch {
        proofreadHint = .init(taskID: taskID, text: "没能保存采纳结果，请重试。")
        return false
      }
      store.setStatus(taskID: taskID.rawValue, doubtIDs: adopted, status: .adopted)
      doubtSaveTaskID = taskID
    }
    proofreadHint = missing > 0
      ? .init(taskID: taskID, text: "有 \(missing) 处在稿子里已经找不到、或出现了不止一处（可能被你改过），没有动它。")
      : nil
    proofreadRevision += 1
    refreshDetailAfterTranscription(taskID: taskID)
    // 详情没有重读（这条已不是当前选中）：不会有「刷新完成」来解除，直接解除。
    if selectedTaskID != taskID { doubtSaveTaskID = nil }
    return !adopted.isEmpty
  }

  func keepDoubt(taskID: TaskID, doubtID: String) {
    transcriptDoubtStore?.setStatus(taskID: taskID.rawValue, doubtID: doubtID, status: .kept)
    proofreadHint = nil
    proofreadRevision += 1
  }

  func adoptAllDoubts(taskID: TaskID) {
    guard let entry = transcriptDoubtStore?.entry(taskID: taskID.rawValue) else { return }
    adoptDoubts(taskID: taskID, doubtIDs: entry.pending.map(\.id))
  }

  func keepAllDoubts(taskID: TaskID) {
    guard let store = transcriptDoubtStore, let entry = store.entry(taskID: taskID.rawValue) else { return }
    store.setStatus(taskID: taskID.rawValue, doubtIDs: entry.pending.map(\.id), status: .kept)
    proofreadHint = nil
    proofreadRevision += 1
  }

  // 名字表

  var knownNameList: [KnownName] {
    _ = proofreadRevision
    return knownNameStore?.load().names ?? []
  }

  @discardableResult
  func addKnownName(_ raw: String, source: KnownName.Source) -> KnownNameStore.AddResult {
    guard let store = knownNameStore else { return .writeFailed }
    let result = store.add(raw, source: source)
    proofreadRevision += 1
    return result
  }

  func isKnownName(_ raw: String) -> Bool { knownNameStore?.contains(raw) ?? false }

  func removeKnownName(_ raw: String) {
    _ = knownNameStore?.remove(raw)
    proofreadRevision += 1
  }

  /// 改名后只在名字不在表里时轻轻问一句；不改改名本身的逻辑。提示记着是哪一条记录改的名。
  private func offerToRememberName(_ name: String, taskID: TaskID) {
    guard let store = knownNameStore, KnownNamePolicy.cleaned(name) != nil, !store.contains(name) else { return }
    nameSuggestion = .init(taskID: taskID, text: name)
  }

  func rememberOfferedName() {
    guard let suggestion = nameSuggestion else { return }
    switch addKnownName(suggestion.text, source: .speakerRename) {
    case .added, .alreadyListed:
      nameSuggestion = nil
    case .writeFailed:
      nameSuggestion = nil
      proofreadHint = .init(taskID: suggestion.taskID, text: KnownNameMessage.writeFailed)
    case .full:
      nameSuggestion = nil
      proofreadHint = .init(taskID: suggestion.taskID, text: KnownNameMessage.full)
    case .invalid:
      nameSuggestion = nil
    }
  }

  func dismissNameSuggestion() { nameSuggestion = nil }

  /// 采纳后「记入名字表」：失败要说出来，而不是点了没反应。
  func rememberAdoptedName(_ name: String, taskID: TaskID) {
    switch addKnownName(name, source: .adoptedDoubt) {
    case .writeFailed: proofreadHint = .init(taskID: taskID, text: KnownNameMessage.writeFailed)
    case .full: proofreadHint = .init(taskID: taskID, text: KnownNameMessage.full)
    case .added, .alreadyListed, .invalid: break
    }
  }

  // 清理存疑清单里已删记录的原文片段

  /// 删除资料后：按 taskID 把对应存疑项删掉。
  func removeDoubts(taskIDs: [TaskID]) {
    guard let store = transcriptDoubtStore, !taskIDs.isEmpty else { return }
    taskIDs.forEach { store.remove(taskID: $0.rawValue) }
    proofreadRevision += 1
  }

  /// 清空回收站后、App 启动时：只保留库里还在的记录的存疑项。查不到库时什么都不删。
  func pruneProofreadDoubtsInBackground() {
    guard let store = transcriptDoubtStore, let history else { return }
    Task.detached(priority: .background) { _ = store.prune(using: history) }
  }

  /// 确认框里要不要写「会多发一份名字表」：当前待发的校对会带几个名字。
  var pendingTidyKnownNameCount: Int { pendingTranscriptTidyContext?.tidyContext.knownNames.count ?? 0 }

  func cancelTranscriptTidyConfirmation() {
    isTranscriptTidyConfirmationPresented = false
    pendingTranscriptTidyContext = nil
  }

  func confirmTranscriptTidy() {
    CapabilityConsent.grant(.transcriptTidy, defaults: capabilityConsentDefaults)
    isTranscriptTidyConfirmationPresented = false
    guard let context = pendingTranscriptTidyContext,
          selectedTaskID == context.taskID else {
      pendingTranscriptTidyContext = nil
      transcriptTidyState = .failed(TranscriptTidyError.emptyTranscript.userMessage)
      return
    }
    pendingTranscriptTidyContext = nil
    beginTranscriptTidy(context)
  }

  private func beginTranscriptTidy(_ context: PendingTranscriptTidyContext) {
    // 最后一道闸，不是重复检查：这里有三个调用方，其中 `confirmTranscriptTidy` 是
    // 从确认框回来的——弹框期间资料库可能已经换成只读的了，入口处那次检查就过期了。
    // 再往下就是写库和把正文发出去，没有第二次机会。
    guard !isReadOnly else {
      transcriptTidyTaskID = context.taskID
      transcriptTidyState = .failed("这份历史当前只能浏览")
      return
    }
    guard let history, let transcriptTidier else {
      transcriptTidyState = .failed(TranscriptTidyError.emptyTranscript.userMessage)
      return
    }
    transcriptTidyTask?.cancel()
    let requestID = UUID()
    transcriptTidyRequestID = requestID
    transcriptTidyTaskID = context.taskID
    transcriptTidyState = .running
    transcriptTidyTokenSummary = nil
    // 按真正会切出的段数估时（原来写死「通常 1–5 分钟」，十万字长稿实际要二三十分钟）。
    transcriptTidyEstimatedSeconds = OpenAICompatibleTranscriptTidier.estimatedSeconds(forText: context.text, style: context.style)
    transcriptTidyRemainingSeconds = nil
    transcriptTidyTask = Task { [weak self, worker] in
      guard let self, self.transcriptTidyRequestID == requestID else { return }
      let began = await worker.beginTaskTranscription(
        history,
        taskID: context.taskID,
        createdAtMilliseconds: self.nowMilliseconds()
      )
      guard case let .success(attempt) = began else {
        guard self.transcriptTidyRequestID == requestID else { return }
        self.transcriptTidyState = .failed("无法创建整理任务；文字没有发送。")
        return
      }
      let running = await worker.updateTaskTranscriptionStatus(
        history,
        taskID: context.taskID,
        attempt: attempt,
        status: .running,
        updatedAtMilliseconds: self.nowMilliseconds()
      )
      guard self.transcriptTidyRequestID == requestID, case .applied = running else {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: context.taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        return
      }
      let tidyStarted = Date()
      do {
        // 进度只数成功的段；失败段补跑时单独说「正在补跑」，不再停在「N/N」等十几分钟（2026-10-01）。
        let reportTidyPhase: @Sendable (TranscriptTidyPhase) -> Void = { [weak self] phase in
          Task { @MainActor in
            guard let self, self.transcriptTidyRequestID == requestID else { return }
            switch phase {
            case let .tidying(succeeded, total):
              // 只有一片时不报——「已校对 1/1 段」没有信息量。
              self.transcriptTidyProgress = total > 1 ? "已校对 \(succeeded)/\(total) 段" : nil
              // 剩余时间按这一次的实际速度重算（2026-10-04）：开跑前的估计按每波 50 秒，
              // 关不掉思考的线路一段要 60–100 秒，原来一直写「全部约 11 分钟」、实际跑了 40 多分钟。
              if succeeded > 0, succeeded < total {
                let elapsed = Date().timeIntervalSince(tidyStarted)
                self.transcriptTidyRemainingSeconds = Int(elapsed / Double(succeeded) * Double(total - succeeded))
              }
            case let .retrying(attempt, failed, _):
              self.transcriptTidyProgress = "正在补跑第 \(attempt) 段（共 \(failed) 段没成功）"
            }
          }
        }
        let outcome = try await transcriptTidier.tidy(
          text: context.text,
          model: context.model,
          style: context.style,
          context: context.tidyContext,
          phase: reportTidyPhase
        )
        try Task.checkCancellation()
        guard self.transcriptTidyRequestID == requestID else { return }
        // 字幕校对**原地写回自己那一层**。
        //
        // 听写校对走的是「追加一条新的转写快照」，那条路对字幕是错的：结果会
        // 变成一份凭空多出来的听写稿，而真正的画面字幕层原封不动还是错的。
        if context.style == .subtitles, let snapshotID = context.targetSnapshotID {
          let updated = await worker.updateSnapshotBodyText(
            history,
            taskID: context.taskID,
            snapshotID: snapshotID,
            bodyText: outcome.text,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: context.taskID, attempt: attempt,
            status: .cancelled, updatedAtMilliseconds: self.nowMilliseconds()
          )
          guard self.transcriptTidyRequestID == requestID else { return }
          switch updated {
          case .success:
            self.transcriptTidyState = Self.tidyStateAfterSaving(outcome, style: context.style)
            self.transcriptTidyTokenSummary = Self.tidyTokenSummary(outcome)
            await self.recordTokenUsage(
              taskID: context.taskID, operation: "subtitle_tidy",
              promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens,
              totalTokens: outcome.totalTokens
            )
            self.refreshDetailAfterTranscription(taskID: context.taskID)
          case .failure:
            self.transcriptTidyState = .failed("校对结果没能保存到资料库，请重试。原来的字幕没有受影响。")
          }
          return
        }
        let persisted = await worker.saveTidiedTranscript(
          history,
          taskID: context.taskID,
          attempt: attempt,
          detail: context.detail,
          text: outcome.text,
          platform: context.platform,
          model: context.model ?? "configured_model",
          receivedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptTidyRequestID == requestID else { return }
        switch persisted {
        case .applied:
          self.transcriptTidyState = Self.tidyStateAfterSaving(outcome, style: context.style)
          self.transcriptTidyTokenSummary = Self.tidyTokenSummary(outcome)
          await self.recordProofreadResult(taskID: context.taskID, original: context.text, outcome: outcome, style: context.style)
          await self.recordTokenUsage(
            taskID: context.taskID, operation: "transcript_tidy",
            promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens,
            totalTokens: outcome.totalTokens
          )
          self.refreshDetailAfterTranscription(taskID: context.taskID)
        case .replay, .stale:
          self.transcriptTidyState = .failed("这次整理已被更新的请求替代，请重试。")
        case .failure:
          self.transcriptTidyState = .failed("校对结果没能保存到资料库，请重试。原来的转写稿没有受影响。")
        }
      } catch {
        let cancelled = error is CancellationError || (error as? TranscriptTidyError) == .cancelled
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: context.taskID, attempt: attempt,
          status: cancelled ? .cancelled : .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptTidyRequestID == requestID else { return }
        if cancelled {
          self.transcriptTidyState = .cancelled
        } else if let failure = error as? TranscriptTidyError {
          self.transcriptTidyState = .failed(failure.userMessage)
        } else {
          self.transcriptTidyState = .failed(TranscriptTidyError.responseRejected.userMessage)
        }
      }
    }
  }

  func confirmOnlineTranscription() {
    CapabilityConsent.grant(.onlineTranscription, defaults: capabilityConsentDefaults)
    isOnlineTranscriptionConfirmationPresented = false
    // 入口处查过一次，但那是弹框弹出之前的事。确认之后就要上传音频并写库，
    // 期间资料库若已换成只读，前一次检查就是过期的。
    guard !isReadOnly else {
      pendingOnlineTranscriptionContext = nil
      transcriptionState = .failed("这份历史当前只能浏览")
      return
    }
    guard let history, let onlineAudioTranscriber, let context = pendingOnlineTranscriptionContext,
          selectedTaskID == context.taskID else {
      pendingOnlineTranscriptionContext = nil
      transcriptionState = .failed(OnlineAudioTranscriptionError.mediaURLInvalid.userMessage)
      return
    }
    let mediaURL = context.mediaURL
    pendingOnlineTranscriptionContext = nil
    transcriptionTask?.cancel()
    let requestID = UUID()
    transcriptionRequestID = requestID
    transcriptionTaskID = context.taskID
    setTranscriptionText("")
    transcriptionUsesOnlineService = true
    transcriptionState = .preparingMedia
    onlineTranscriptionPhase = "正在创建转写任务记录…"
    onlineTranscriptionTimings = nil
    setOnlineTranscriptionPreview(nil)
    onlineUploadStartInstant = nil
    onlineChunkTotal = nil
    // 单调时钟：耗时测量不能用注入的 nowMilliseconds（测试里是可控假时钟，
    // 且系统时间可能回拨）。
    let clock = ContinuousClock()
    let startedAt = clock.now
    transcriptionTask = Task { [weak self, worker] in
      guard let self, self.transcriptionRequestID == requestID else { return }
      let began = await worker.beginTaskTranscription(
        history,
        taskID: context.taskID,
        createdAtMilliseconds: self.nowMilliseconds()
      )
      guard case let .success(attempt) = began else {
        guard self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = .failed("无法创建在线转写任务；媒体没有发送。")
        return
      }
      let running = await worker.updateTaskTranscriptionStatus(
        history,
        taskID: context.taskID,
        attempt: attempt,
        status: .running,
        updatedAtMilliseconds: self.nowMilliseconds()
      )
      guard self.transcriptionRequestID == requestID else {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: context.taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        return
      }
      guard case .applied = running else {
        // 曾在这里静默 return：数据库拒绝置 running（stale/冲突）时 UI 没有
        // 任何终态，永远停在「正在在线转写…」。任何退出都必须给出可见状态。
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: context.taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.onlineTranscriptionPhase = nil
        self.transcriptionState = .failed("转写任务状态冲突（可能有未结束的旧任务），请再试一次。")
        return
      }
      self.transcriptionState = .transcribing
      // 远程流必须先落地：AVAssetExportSession 对远程流式 asset 一律
      // -11838 瞬时失败（实测），分片导出只能吃本地文件。TranscriptionTempStore
      // 会按拆轨规则只下音频轨（B 站 13 分钟约 7.6MB），attempt 结束即清理。
      var tempAttemptID: String?
      defer {
        if let tempAttemptID, let store = self.transcriptionTempStore {
          try? store.cleanup(attemptID: tempAttemptID)
        }
      }
      var downloadFinishedAt: ContinuousClock.Instant?
      var downloadedBytes: Int?
      let audioSourceURL: URL
      if mediaURL.isFileURL {
        audioSourceURL = mediaURL
      } else if let descriptor = context.descriptor, let store = self.transcriptionTempStore {
        do {
          // 整段 progressive 的 descriptor 没有 companionAudioURL，直接下它等于
          // 为了声音拉整段视频（实测 61.6MB）。这里补一次只取音轨的 playurl。
          var overrideAudioURL: String?
          if descriptor.companionAudioURL == nil, let resolve = self.transcriptionAudioTrackURL {
            self.onlineTranscriptionPhase = "正在获取音频轨地址…"
            overrideAudioURL = await resolve(descriptor.platform, descriptor.pageURL)
          }
          self.onlineTranscriptionPhase = "正在下载音频轨到本机…"
          let temp = try await store.prepare(
            descriptor: descriptor,
            overrideAudioURL: overrideAudioURL
          )
          tempAttemptID = temp.attemptID
          audioSourceURL = temp.fileURL
          downloadFinishedAt = clock.now
          downloadedBytes = (try? FileManager.default
            .attributesOfItem(atPath: temp.fileURL.path)[.size] as? Int) ?? nil
          self.onlineTranscriptionPhase = "音轨已就绪，正在分片上传转写…"
        } catch {
          guard self.transcriptionRequestID == requestID else { return }
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: context.taskID, attempt: attempt, status: .failed,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          let ns = error as NSError
          self.transcriptionState = .failed(
            OnlineAudioTranscriptionError
              .audioExtractionFailed(detail: "下载音轨失败 \(ns.domain) \(ns.code)")
              .userMessage
          )
          return
        }
      } else {
        audioSourceURL = mediaURL
      }
      do {
        let onProgress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
          // 时刻要在闭包同步段取，跨过 MainActor hop 再取会把调度延迟算进来。
          let mark = clock.now
          Task { @MainActor in
            guard let self, self.transcriptionRequestID == requestID else { return }
            if done == 0, self.onlineUploadStartInstant == nil {
              self.onlineUploadStartInstant = mark
              self.onlineChunkTotal = total
            }
            self.onlineTranscriptionPhase = done == 0
              ? "正在转写 \(total) 个音频分片…"
              : "已完成 \(done)/\(total) 片…"
          }
        }
        let onPartial: @Sendable (String) -> Void = { [weak self] prefix in
          Task { @MainActor in
            guard let self, self.transcriptionRequestID == requestID else { return }
            self.setOnlineTranscriptionPreview(prefix)
          }
        }
        let text: String
        if let streaming = onlineAudioTranscriber as? any StreamingOnlineAudioTranscribing {
          // 流式通道下，等待感由「第一句话多久出现」决定，而不是总耗时。
          text = try await streaming.transcribe(
            remoteMediaURL: audioSourceURL,
            model: context.model,
            language: nil,
            progress: onProgress,
            partialTranscript: onPartial
          )
        } else {
          text = try await onlineAudioTranscriber.transcribe(
            remoteMediaURL: audioSourceURL,
            model: context.model,
            language: nil,
            progress: onProgress
          )
        }
        let finishedAt = clock.now
        try Task.checkCancellation()
        guard self.transcriptionRequestID == requestID else { return }
        self.recordOnlineTranscriptionTimings(
          startedAt: startedAt,
          downloadFinishedAt: downloadFinishedAt,
          finishedAt: finishedAt,
          downloadedBytes: downloadedBytes,
          succeeded: true
        )
        self.setTranscriptionText(text)
        let completedAt = self.nowMilliseconds()
        let persisted = await worker.saveOnlineTaskTranscription(
          history,
          taskID: context.taskID,
          attempt: attempt,
          detail: context.detail,
          text: text,
          platform: context.platform,
          provider: "configured_provider",
          model: context.model,
          receivedAtMilliseconds: completedAt
        )
        guard self.transcriptionRequestID == requestID else { return }
        switch persisted {
        case .applied:
          self.transcriptionState = .completed
          self.refreshDetailAfterTranscription(taskID: context.taskID)
          self.markRowTranscribed(taskID: context.taskID)
          self.requestTranscribedVideoCleanup()
        case .replay, .stale:
          self.transcriptionState = .failed("这次在线转写已被更新的请求替代，请重试。")
        case .failure:
          self.transcriptionState = .failed("转写稿没能保存到资料库，请重试。")
        }
      } catch {
        let failedAt = clock.now
        let cancelled = error is CancellationError || (error as? OnlineAudioTranscriptionError) == .cancelled
        _ = await worker.updateTaskTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: attempt,
          status: cancelled ? .cancelled : .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptionRequestID == requestID else { return }
        // 失败也要留下分段耗时：卡住时最需要知道的就是走到哪一段才断的。
        self.recordOnlineTranscriptionTimings(
          startedAt: startedAt,
          downloadFinishedAt: downloadFinishedAt,
          finishedAt: failedAt,
          downloadedBytes: downloadedBytes,
          succeeded: false
        )
        if cancelled {
          self.transcriptionState = .cancelled
        } else if let online = error as? OnlineAudioTranscriptionError {
          self.transcriptionState = .failed(online.userMessage)
        } else {
          self.transcriptionState = .failed(OnlineAudioTranscriptionError.networkInterrupted.userMessage)
        }
      }
    }
  }

  /// 顺利跑完时不显示分段耗时的阈值。
  ///
  /// 常驻显示是当初为了定位「三四十秒」加的，现在正常是 5s 上下，天天挂着
  /// 只是噪音；但整段撤掉又会让日后的退化悄无声息。折中成「快就闭嘴，
  /// 慢就自己冒出来」——刚好在需要它的时候在。
  private static let onlineTranscriptionTimingsVisibleAbove: Double = 10
  /// 把在线转写拆成「下载音轨 / 本机切片 / 上传等 ASR」三段写成一行诊断。
  /// 分界点：`downloadFinishedAt` 是临时文件落盘，`onlineUploadStartInstant`
  /// 是首次 `progress(0, total)`（全部分片导出完成、第一片上传之前）。
  /// 任何一段缺失就省掉那一段，绝不用估算值冒充实测。
  private func recordOnlineTranscriptionTimings(
    startedAt: ContinuousClock.Instant,
    downloadFinishedAt: ContinuousClock.Instant?,
    finishedAt: ContinuousClock.Instant,
    downloadedBytes: Int?,
    succeeded: Bool
  ) {
    let total = Self.seconds(startedAt.duration(to: finishedAt))
    // 失败一律显示：卡住时最需要知道的就是走到哪一段才断的。
    guard !succeeded || total > Self.onlineTranscriptionTimingsVisibleAbove else {
      onlineTranscriptionTimings = nil
      return
    }
    var parts: [String] = []
    let chunkStart = downloadFinishedAt ?? startedAt
    if let downloadFinishedAt {
      var label = String(format: "下载 %.1fs", Self.seconds(startedAt.duration(to: downloadFinishedAt)))
      if let downloadedBytes {
        label += String(format: "/%.1fMB", Double(downloadedBytes) / 1_048_576)
      }
      parts.append(label)
    }
    if let uploadStart = onlineUploadStartInstant {
      parts.append(String(format: "切片 %.1fs", Self.seconds(chunkStart.duration(to: uploadStart))))
      var label = String(format: "转写 %.1fs", Self.seconds(uploadStart.duration(to: finishedAt)))
      if let total = onlineChunkTotal { label += " · \(total) 片" }
      parts.append(label)
    } else {
      // 没走到上传就断了：切片段和上传段无法区分，合并报出来而不是硬拆。
      parts.append(String(format: "本机准备 %.1fs（未开始上传）", Self.seconds(chunkStart.duration(to: finishedAt))))
    }
    parts.append(String(format: "合计 %.1fs", total))
    onlineTranscriptionTimings = parts.joined(separator: " · ")
  }

  private static func seconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
  }

  /// 取走待处理的在线转写上下文，取走即清空。
  ///
  /// 这个上下文原来只在**成功**路径被置 nil，取消模型下载、下载失败都不清。
  /// 于是：对 A 发起在线转写 → 提示下载模型 → 取消（临时文件已删，但 context 还在）
  /// → 换到 B 点转写 → 确认下载 → 优先取到 A 那份陈旧 context，去转写一个已被删除
  /// 的临时文件，并把状态写到 **A 的 taskID** 上，而界面显示的是 B。
  /// 「取走即消费」让它不可能活过一次使用。
  private func takePendingRemoteTranscriptionContext() -> RemoteTranscriptionContext? {
    defer { pendingRemoteTranscriptionContext = nil }
    return pendingRemoteTranscriptionContext
  }

  /// This is the only UI path allowed to call model installation.
  func confirmModelDownloadAndTranscribe() {
    isTranscriptionModelConfirmationPresented = false
    // 同 `confirmOnlineTranscription`：确认框之后才下载模型、转写并落库。
    guard !isReadOnly else {
      pendingTranscriptionContext = nil
      transcriptionState = .failed("这份历史当前只能浏览")
      return
    }
    if let context = takePendingRemoteTranscriptionContext() {
      confirmRemoteModelDownloadAndTranscribe(context)
      return
    }
    guard let history, let videoTranscriber, let context = pendingTranscriptionContext else { return }
    let requestID = transcriptionRequestID
    transcriptionTask?.cancel()
    transcriptionState = .preparingModel
    transcriptionTask = Task { [weak self, worker] in
      // 下载失败或被取消时 runTranscription 不会跑到，临时目录在这里兜底删（删两次无害）。
      defer { try? FileManager.default.removeItem(at: context.workspaceURL) }
      do {
        try await videoTranscriber.downloadModel(localeIdentifier: context.localeIdentifier)
        try Task.checkCancellation()
        await self?.runTranscription(context: context, history: history, transcriber: videoTranscriber, requestID: requestID)
      } catch is CancellationError {
        guard self?.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .none)
        guard self?.transcriptionRequestID == requestID else { return }
        self?.transcriptionState = .cancelled
      } catch let error as LocalVideoTranscriptionError {
        let status: TranscriptionStatusMutation = error == .cancelled ? .none : .failed
        guard self?.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: status)
        guard self?.transcriptionRequestID == requestID else { return }
        self?.transcriptionState = error == .cancelled ? .cancelled : .failed(error.userMessage)
      } catch {
        guard self?.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .failed)
        guard self?.transcriptionRequestID == requestID else { return }
        self?.transcriptionState = .failed(LocalVideoTranscriptionError.modelDownloadFailed.userMessage)
      }
    }
  }

  /// 自动工序走到下载确认时停下来：用户没点停止，不能显示「已取消」。
  /// 收起确认框，留下原因；「重试转写」会再次打开下载。
  static let automaticModelDownloadNeededMessage = "需要先下载本机转写模型，这次没有开始转写。点「重试转写」下载并转写。"

  func noteAutomaticModelDownloadNeeded() {
    isTranscriptionModelConfirmationPresented = false
    if let context = takePendingRemoteTranscriptionContext(), let history {
      let requestID = transcriptionRequestID
      transcriptionTask = Task { [weak self, worker] in
        guard let self, self.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTaskTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = .failed(Self.automaticModelDownloadNeededMessage)
        self.cleanupRemoteTranscription(context)
      }
      return
    }
    guard let history, let context = pendingTranscriptionContext else {
      if case .awaitingModelDownload = transcriptionState {
        transcriptionState = .failed(Self.automaticModelDownloadNeededMessage)
      }
      return
    }
    pendingTranscriptionContext = nil
    try? FileManager.default.removeItem(at: context.workspaceURL)
    let requestID = transcriptionRequestID
    transcriptionTask = Task { [weak self, worker] in
      guard self?.transcriptionRequestID == requestID else { return }
      _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .none)
      guard self?.transcriptionRequestID == requestID else { return }
      self?.transcriptionState = .failed(Self.automaticModelDownloadNeededMessage)
    }
  }

  func cancelModelDownloadConfirmation() {
    isTranscriptionModelConfirmationPresented = false
    if let context = takePendingRemoteTranscriptionContext(), let history {
      let requestID = transcriptionRequestID
      transcriptionTask = Task { [weak self, worker] in
        guard let self, self.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTaskTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = .cancelled
        self.cleanupRemoteTranscription(context)
      }
      return
    }
    guard let history, let context = pendingTranscriptionContext else {
      transcriptionState = .idle
      return
    }
    // 不下载就不转写：等确认期间留着的临时目录（探测语言时抽过音轨）现在删掉。
    pendingTranscriptionContext = nil
    try? FileManager.default.removeItem(at: context.workspaceURL)
    let requestID = transcriptionRequestID
    transcriptionTask = Task { [weak self, worker] in
      guard self?.transcriptionRequestID == requestID else { return }
      _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .none)
      guard self?.transcriptionRequestID == requestID else { return }
      self?.transcriptionState = .cancelled
    }
  }

  func cancelTranscription() {
    isTranscriptionModelConfirmationPresented = false
    transcriptionTask?.cancel()
  }

  func retryTranscription() { requestTranscription() }

  func retryRemoteTranscription(_ descriptor: MediaDescriptor, taskID: TaskID) {
    requestRemoteTranscription(descriptor, taskID: taskID)
  }

  func retryTranscriptionCleanup() {
    guard let store = transcriptionTempStore else { return }
    do {
      if let attemptID = cleanupRetryAttemptID, attemptID != "startup" {
        try store.cleanup(attemptID: attemptID)
      } else {
        try store.cleanupAll()
      }
      cleanupRetryAttemptID = nil
      transcriptionCleanupFailure = nil
    } catch let error as TranscriptionTempStoreError {
      transcriptionCleanupFailure = error.userMessage
    } catch {
      transcriptionCleanupFailure = TranscriptionTempStoreError.unavailable.userMessage
    }
  }

  var canFavoriteCurrentCaptureMedia: Bool {
    history != nil && !isReadOnly && detail != nil && localMediaFileURL == nil
      && remoteMediaFavoriteState != .saving && remoteMediaFavoriteState != .saved
  }

  func favoriteCurrentCaptureMedia(
    _ descriptor: MediaDescriptor,
    taskID: TaskID,
    snapshotID: ContentSnapshotID
  ) async {
    guard selectedTaskID == taskID, detail?.task.id == taskID else { return }
    guard canFavoriteCurrentCaptureMedia else { return }
    guard let media = CurrentCaptureMediaPreview.favoriteMedia(descriptor) else {
      remoteMediaFavoriteState = .failed(
        CurrentCaptureMediaPreview.favoriteUnavailableMessage(descriptor)
      )
      return
    }

    remoteMediaFavoriteState = .saving
    do {
      let asset = try await downloadAndAttachMedia(
        media,
        taskID: taskID,
        snapshotID: snapshotID,
        pageURL: descriptor.pageURL
      )
      revealAttachedMedia(asset, taskID: taskID)
      guard selectedTaskID == taskID else { return }
      remoteMediaFavoriteState = .saved
    } catch let error as MediaDownloadError {
      guard selectedTaskID == taskID else { return }
      remoteMediaFavoriteState = .failed(error.userMessage)
    } catch {
      guard selectedTaskID == taskID else { return }
      remoteMediaFavoriteState = .failed("保存失败：资料库里这条没有关联视频，请检查视频存储设置后重试。")
    }
  }

  private func confirmRemoteModelDownloadAndTranscribe(_ context: RemoteTranscriptionContext) {
    guard let history, let videoTranscriber else { return }
    let requestID = transcriptionRequestID
    transcriptionTask?.cancel()
    transcriptionState = .preparingModel
    transcriptionTask = Task { [weak self, worker] in
      guard let self else { return }
      do {
        try await videoTranscriber.downloadModel(localeIdentifier: context.localeIdentifier)
        try Task.checkCancellation()
        await self.runRemoteTranscription(
          context: context,
          history: history,
          transcriber: videoTranscriber,
          requestID: requestID
        )
      } catch {
        guard self.transcriptionRequestID == requestID else { return }
        let cancelled = error is CancellationError || (error as? LocalVideoTranscriptionError) == .cancelled
        _ = await worker.updateTaskTranscriptionStatus(
          history,
          taskID: context.taskID,
          attempt: context.attempt,
          status: cancelled ? .cancelled : .failed,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        guard self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = cancelled
          ? .cancelled
          : .failed((error as? LocalVideoTranscriptionError)?.userMessage
            ?? LocalVideoTranscriptionError.modelDownloadFailed.userMessage)
        self.cleanupRemoteTranscription(context)
      }
    }
  }

  private func runRemoteTranscription(
    context: RemoteTranscriptionContext,
    history: HistoryApplicationService,
    transcriber: any LocalVideoTranscribing,
    requestID: UUID
  ) async {
    guard transcriptionRequestID == requestID else { return }
    let running = await worker.updateTaskTranscriptionStatus(
      history,
      taskID: context.taskID,
      attempt: context.attempt,
      status: .running,
      updatedAtMilliseconds: nowMilliseconds()
    )
    guard transcriptionRequestID == requestID else {
      _ = await worker.updateTaskTranscriptionStatus(
        history,
        taskID: context.taskID,
        attempt: context.attempt,
        status: .cancelled,
        updatedAtMilliseconds: nowMilliseconds()
      )
      cleanupRemoteTranscription(context)
      return
    }
    guard case .applied = running else {
      transcriptionState = .failed("本机转写的进度没能更新，请稍后重试；一直不行就重新打开汲作。")
      cleanupRemoteTranscription(context)
      return
    }

    do {
      var finalText = ""
      for try await event in transcriber.transcribe(fileURL: context.fileURL, workspaceURL: context.workspaceURL, localeIdentifier: context.localeIdentifier) {
        try Task.checkCancellation()
        guard transcriptionRequestID == requestID else { return }
        switch event {
        case .extractingAudio: transcriptionState = .extractingAudio
        case .transcribing: transcriptionState = .transcribing
        case let .partial(text): setTranscriptionText(text)
        case let .final(text): finalText = text; setTranscriptionText(text)
        case .finalParagraphs, .finalPhrases: break
        }
      }
      try Task.checkCancellation()
      let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw LocalVideoTranscriptionError.emptyTranscript }
      guard transcriptionRequestID == requestID else { return }
      let completedAt = nowMilliseconds()
      let persisted = await worker.saveTaskTranscription(
        history,
        taskID: context.taskID,
        attempt: context.attempt,
        detail: context.detail,
        text: trimmed,
        platform: context.descriptor.platform,
        localeIdentifier: context.localeIdentifier,
        receivedAtMilliseconds: completedAt
      )
      guard transcriptionRequestID == requestID else { return }
      switch persisted {
      case .applied:
        transcriptionState = .completed
        pendingRemoteTranscriptionContext = nil
        refreshDetailAfterTranscription(taskID: context.taskID)
        markRowTranscribed(taskID: context.taskID)
        requestTranscribedVideoCleanup()
      case .replay, .stale:
        onDiscardedTranscriptionAttempt()
        transcriptionState = .failed("这次转写已被更新的请求替代，请重试。")
      case .failure:
        throw RepositoryFailure.unavailable
      }
      cleanupRemoteTranscription(context)
    } catch {
      guard transcriptionRequestID == requestID else {
        cleanupRemoteTranscription(context)
        return
      }
      let cancelled = error is CancellationError || (error as? LocalVideoTranscriptionError) == .cancelled
      _ = await worker.updateTaskTranscriptionStatus(
        history,
        taskID: context.taskID,
        attempt: context.attempt,
        status: cancelled ? .cancelled : .failed,
        updatedAtMilliseconds: nowMilliseconds()
      )
      guard transcriptionRequestID == requestID else {
        cleanupRemoteTranscription(context)
        return
      }
      if cancelled {
        transcriptionState = .cancelled
      } else if let local = error as? LocalVideoTranscriptionError {
        transcriptionState = .failed(local.userMessage)
      } else {
        transcriptionState = .failed("转写稿没能保存到资料库，请重试。")
      }
      cleanupRemoteTranscription(context)
    }
  }

  private func cleanupRemoteTranscription(_ context: RemoteTranscriptionContext) {
    guard let store = transcriptionTempStore else { return }
    do {
      try store.cleanup(attemptID: context.tempAttemptID)
      if cleanupRetryAttemptID == context.tempAttemptID {
        cleanupRetryAttemptID = nil
        transcriptionCleanupFailure = nil
      }
    } catch let error as TranscriptionTempStoreError {
      cleanupRetryAttemptID = context.tempAttemptID
      transcriptionCleanupFailure = error.userMessage
    } catch {
      cleanupRetryAttemptID = context.tempAttemptID
      transcriptionCleanupFailure = TranscriptionTempStoreError.unavailable.userMessage
    }
  }

  private func runTranscription(
    context: TranscriptionContext,
    history: HistoryApplicationService,
    transcriber: any LocalVideoTranscribing,
    requestID: UUID
  ) async {
    // 用 defer 而不是把清理写在函数末尾。
    //
    // `AppleSpeechVideoTranscriber` 的契约明写「caller owns workspaceURL and removes
    // it on every terminal outcome」，但原来清理只在最后一行，本函数有六处提前
    // return 会绕过它。最容易触发的是 requestID 变了（用户发起第二次转写，或
    // configure() 换了 requestID）——此时目录里已经躺着抽取出来的音频，之后无人
    // 删除，累积到重启。defer 由语言保证每条退出路径都走到。
    defer { try? FileManager.default.removeItem(at: context.workspaceURL) }
    guard transcriptionRequestID == requestID else { return }
    let running = await worker.updateTranscriptionStatus(
      history,
      taskID: context.taskID,
      attempt: context.attempt,
      status: .running
    )
    guard transcriptionRequestID == requestID else {
      _ = await worker.updateTranscriptionStatus(
        history,
        taskID: context.taskID,
        attempt: context.attempt,
        status: .none
      )
      onDiscardedTranscriptionAttempt()
      return
    }
    guard case .applied = running else {
      transcriptionState = .failed("本机转写的进度没能更新，请稍后重试；一直不行就重新打开汲作。")
      return
    }
    // 本机导入的录音 / 视频（会议、对话多在这里）：转写和说话人分离同时开跑。
    // 分离模型在神经网络引擎上跑，转写一结束两边结果直接合并，不再「转完一遍、
    // 再为取时间重新识别一遍」（2026-09-23）。抓来的网络视频照旧手动分。
    var speakerSegmentsTask: Task<[SpeakerSegment], Error>?
    if context.autoDiarize,
       let local = localSpeakerDiarizer,
       let platform = context.detail.snapshots.last?.platform,
       LocalImportSource(rawValue: platform) != nil {
      let audioURL = context.fileURL
      speakerSegmentsTask = Task.detached(priority: .userInitiated) { try await local.diarize(audioURL: audioURL) }
    }
    var handedOffSpeakerSegments = false
    defer { if !handedOffSpeakerSegments { speakerSegmentsTask?.cancel() } }
    do {
      var finalText = ""
      var finalPhrases: [SpeakerSegment] = []
      for try await event in transcriber.transcribe(fileURL: context.fileURL, workspaceURL: context.workspaceURL, localeIdentifier: context.localeIdentifier) {
        try Task.checkCancellation()
        guard transcriptionRequestID == requestID else { return }
        switch event {
        case .extractingAudio: transcriptionState = .extractingAudio
        case .transcribing: transcriptionState = .transcribing
        case let .partial(text): setTranscriptionText(text)
        case let .final(text): finalText = text; setTranscriptionText(text)
        case .finalParagraphs: break
        case let .finalPhrases(phrases): finalPhrases = phrases
        }
      }
      try Task.checkCancellation()
      let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { throw LocalVideoTranscriptionError.emptyTranscript }
      guard transcriptionRequestID == requestID else { return }
      let completedAtMilliseconds = nowMilliseconds()
      let persisted = await worker.saveTranscription(
        history,
        taskID: context.taskID,
        attempt: context.attempt,
        detail: context.detail,
        text: trimmed,
        localeIdentifier: context.localeIdentifier,
        receivedAtMilliseconds: completedAtMilliseconds
      )
      guard transcriptionRequestID == requestID else { return }
      switch persisted {
      case .applied:
        break
      case .replay, .stale:
        onDiscardedTranscriptionAttempt()
        transcriptionState = .failed("这次转写已被更新的请求替代，请重试。")
        return
      case .failure:
        throw RepositoryFailure.unavailable
      }
      transcriptionState = .completed
      pendingTranscriptionContext = nil
      if let speakerSegmentsTask {
        // 转写稿要等详情重新载入才拿得到快照 ID，合并放到那时做。
        pendingAutoDiarization = PreparedSpeakerDiarization(
          taskID: context.taskID, phrases: finalPhrases, segments: speakerSegmentsTask
        )
        handedOffSpeakerSegments = true
      }
      refreshDetailAfterTranscription(taskID: context.taskID)
      markRowTranscribed(taskID: context.taskID)
      requestTranscribedVideoCleanup()
      if context.origin == .manualSingle {
        materialCards?.transcriptionCompleted(taskID: context.taskID, origin: context.origin)
      }
    } catch is CancellationError {
      guard transcriptionRequestID == requestID else { return }
      _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .none)
      guard transcriptionRequestID == requestID else { return }
      transcriptionState = .cancelled
    } catch let error as LocalVideoTranscriptionError {
      let status: TranscriptionStatusMutation = error == .cancelled ? .none : .failed
      guard transcriptionRequestID == requestID else { return }
      _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: status)
      guard transcriptionRequestID == requestID else { return }
      transcriptionState = error == .cancelled ? .cancelled : .failed(error.userMessage)
    } catch {
      guard transcriptionRequestID == requestID else { return }
      _ = await worker.updateTranscriptionStatus(history, taskID: context.taskID, attempt: context.attempt, status: .failed)
      guard transcriptionRequestID == requestID else { return }
      transcriptionState = .failed("转写稿没能保存到资料库，请重试。")
    }
  }

  /// Refreshes only durable metadata changed outside a direct History UI
  /// action (for example a successful automatic-tag side request). It does
  /// not rerun the paged list query or alter any Run/UI error state.
  func historyMetadataChanged(taskID: TaskID) {
    // Global chips are independent of the selected detail. In particular, a
    // background task's automatic tags must never take ownership of, cancel,
    // or otherwise disturb the detail currently being viewed.
    reloadAvailableTags(reloadsListIfSelectedTagsDisappear: false)
    reloadNavigationCounts()
    guard selectedTaskID == taskID, let history else { return }

    // Metadata and ordinary selection reads share one identity and one task.
    // A late ordinary read therefore cannot overwrite this fresher metadata.
    let generation = configurationGeneration, requestID = UUID()
    detailRequestID = requestID
    detailTask?.cancel()
    let imageCache = self.imageCache
    detailTask = Task { [weak self] in
      let payload = await Task.detached(priority: .utility) {
        Self.detailPayload(history, taskID: taskID, imageCache: imageCache)
      }.value
      guard !Task.isCancelled else { return }
      // This request replaced the ordinary detail request, so it must also
      // complete that request's visible state machine on both success/failure.
      self?.receiveDetail(
        payload.0, sideload: payload.1,
        taskID: taskID, generation: generation, requestID: requestID
      )
    }
  }
  func toggleTag(_ tag: HistoryTag, additive: Bool) {
    let key = tag.normalizedName
    if additive {
      if selectedTagNormalizedNames.contains(key) { selectedTagNormalizedNames.remove(key) }
      else { selectedTagNormalizedNames.insert(key) }
    } else if selectedTagNormalizedNames == [key] {
      selectedTagNormalizedNames = []
    } else {
      selectedTagNormalizedNames = [key]
    }
    // 在工作台里点标签：原来标签亮了、右边不变（2026-10-01 体检）。和其它筛选一样先离开工作台。
    isWorkbenchActive = false
    selectedHosts = []
    // 在博主作品页上点标签：整个博主上下文一起撤掉。原来只清了 selectedCreatorID，
    // selectedCreatorSnapshot 还留着，中栏顶上就残留「亲爱的安先生」的页头、
    // 「更新资料 / 挑选作品」和筛选条里的博主名，看着像博主条件还在筛（2026-10-13）。
    clearCreatorMode()
    selectedScope = .all
    selectedCollectionID = nil
    reload()
  }

  func clearTagSelection() {
    guard !selectedTagNormalizedNames.isEmpty else { return }
    selectedTagNormalizedNames = []
    reload()
  }

  /// 切筛选 / 切作用域 / 切博主之前，先把正在跑的批处理收掉。
  ///
  /// 批处理跑的是「刚选中的那一批」，而筛选一切换，那批就已经不在视线里了。
  /// 以前它会继续逐条跑完，并且每条都把结果塞进全局 `currentCapture`——
  /// 自动管线专门为此加了「批处理进行中不许抢」的闸门，手动批量这条路没有，
  /// 于是右侧正在读的那条会被后台正在跑的那条顶替。
  private func stopRunningBatchJobsForNavigation() {
    if batchSummaryProgress != nil { stopBatchSummary() }
    if batchTranslationProgress != nil { stopBatchTranslation() }
  }

  func selectScope(_ scope: HistoryListScope) {
    // 重复点当前已经亮着、也没挂着别的筛选的那一行：什么都不换，正在读的那条
    // 不该被撤掉（2026-10-13 审查）。行上还挂着标签 / 来源 / 合集时仍照常清。
    if scope == selectedScope, selectedHosts.isEmpty, selectedTagNormalizedNames.isEmpty,
       selectedCollectionID == nil, !isCreatorDirectoryActive, !isWorkbenchActive {
      return
    }
    // 点任何一个筛选项都意味着「回到看资料」，工作台该让位。
    isWorkbenchActive = false
    stopRunningBatchJobsForNavigation()
    clearCreatorMode()
    let leavingPlatformGallery = !selectedHosts.isEmpty
    if leavingPlatformGallery {
      abandonPlatformGalleryReadingStash()
    }
    selectedScope = scope
    selectedCollectionID = nil
    selectedHosts = []
    selectedTagNormalizedNames = []
    if leavingPlatformGallery {
      discardVisibleList(state: .loading)
    } else {
      clearRowsForNavigation(dropsSelection: true)
    }
    reload()
  }

  /// 切侧栏时先把旧列表撤下：新一页一两百毫秒才到，这期间标题已经是「待校对」,
  /// 下面却还是「笔记」那几条，看着像筛错了（2026-10-01 走查）。
  /// `dropsSelection`：换范围（侧栏入口、合集）时选中的那条和详情也一起撤——
  /// 旧选中多半不在新的范围里，留着会出现「右边还挂着上一页那条、列表里却没有
  /// 高亮行」的错位（2026-10-12 走查 #9）。新列表到手后自动接住第一条。
  /// 换形式、清搜索这些不换范围的路径传默认 false：正在读的那条留在屏上，
  /// 新列表到了它会接住同一条；10-04 修过的「切换时连换四个样子」的闪烁也不再回来。
  private func clearRowsForNavigation(dropsSelection: Bool = false) {
    rows = []
    nextCursor = nil
    listState = .loading
    if dropsSelection {
      if let detail { navigationStandInDetail = detail }
      isDroppingSelectionForNavigation = true
      selectedTaskIDs = []
      isDroppingSelectionForNavigation = false
      detail = nil
      setDetailState(.idle)
    }
  }

  /// 列头「显示」菜单：只看视频、录音……nil 回到全部形式。只换形式，侧栏选的东西不动。
  func selectForm(_ form: ContentForm?) {
    guard form != selectedForm else { return }
    stopRunningBatchJobsForNavigation()
    selectedForm = form
    clearRowsForNavigation()
    reload()
  }

  func clearFormSelection() { selectForm(nil) }

  /// 去「自有 → 笔记」：新建笔记、今天的笔记、点 [[链接]] 都落在这里。形式一并放开，
  /// 否则列头正只看视频时，刚建的笔记不在列表里，看着像没建上。
  func showNotes() {
    let formChanged = selectedForm != nil
    selectedForm = nil
    if selectedScope == .notes, !hasCategoryFilter, !isCreatorDirectoryActive, !isWorkbenchActive {
      if formChanged { reload() }
      return
    }
    selectScope(.notes)
  }

  /// 侧栏「自有 / 外部」下的一行：那一边 + 那个来源（2026-10-12（Syc 定））。
  func selectOwnershipSource(_ row: OwnershipSourceRow) {
    if row.isNotesScope {
      selectScope(.notes)
    } else {
      applyPlatformHosts(
        Set(row.hosts.map { HistoryPlatformRegistry.canonicalHost(for: $0) }.filter { !$0.isEmpty }),
        scope: row.scope
      )
    }
  }

  /// 这一行是不是当前选中的。只亮这一行，上面的「自有 / 外部」不跟着亮。
  func isOwnershipSourceSelected(_ row: OwnershipSourceRow) -> Bool {
    // 标签筛选叠在来源上时这一行仍然亮：标签不换地方，只缩小范围（2026-10-12 走查 #5）。
    guard !isCreatorDirectoryActive, !isWorkbenchActive, selectedCollectionID == nil,
          selectedCreatorID == nil else { return false }
    if row.isNotesScope { return selectedScope == .notes && selectedHosts.isEmpty }
    return selectedScope == row.scope && !selectedHosts.isEmpty && selectedHosts == Set(row.hosts)
  }

  /// `scope` 默认「全部」；侧栏「自有」下的本地文件传 `.own`，只看归自有的那部分。
  func selectHost(_ host: String, scope: HistoryListScope = .all) {
    let normalized = HistoryPlatformRegistry.canonicalHost(for: host)
    guard !normalized.isEmpty else { return }
    applyPlatformHosts([normalized], scope: scope)
  }

  /// 侧边栏「其他/待分类」聚合：一次筛选全部非知名平台的杂项来源。
  /// 再次点击同一组合保持筛选（幂等）；显式清除走筛选条或「全部」。
  /// `scope` 传当前那一边：筛选条上摘掉一个来源时不能把「外部」也一起丢了。
  func selectHosts(_ hosts: [String], scope: HistoryListScope = .all) {
    let normalized = Set(
      hosts.map { HistoryPlatformRegistry.canonicalHost(for: $0) }.filter { !$0.isEmpty }
    )
    guard !normalized.isEmpty else { return }
    applyPlatformHosts(normalized, scope: scope)
  }

  /// 显式清除来源平台筛选（筛选条 × / 清除），不走再次点击同项。
  func clearHostSelection() {
    guard !selectedHosts.isEmpty else { return }
    stopRunningBatchJobsForNavigation()
    abandonPlatformGalleryReadingStash()
    selectedHosts = []
    discardVisibleList(state: .loading)
    reload()
  }

  private func applyPlatformHosts(_ hosts: Set<String>, scope: HistoryListScope = .all) {
    stopRunningBatchJobsForNavigation()
    // Idempotent only when already browsing the same platform gallery surface.
    // Same host while workbench/creator/non-all scope is active must still enter gallery.
    let alreadyInSameGallery =
      hosts == selectedHosts
      && !isWorkbenchActive
      && !isCreatorDirectoryActive
      && selectedScope == scope
      && selectedCollectionID == nil
    if alreadyInSameGallery { return }

    abandonPlatformGalleryReadingStash()
    isWorkbenchActive = false
    clearCreatorMode()
    galleryDisplayOrder = nil
    let previousHosts = selectedHosts
    let hostsChanged = previousHosts != hosts
    selectedHosts = hosts
    selectedScope = scope
    selectedCollectionID = nil
    selectedTagNormalizedNames = []
    // 跨平台不遗留上个平台的搜索词，避免隐形查询。
    if hostsChanged, !searchText.isEmpty {
      searchText = ""
    }
    // 切换或从工作台回到图库时立刻清空旧 rows/详情。上一条照样留作看不见的替身，见 `navigationStandInDetail`。
    let previousDetail = detail
    discardVisibleList(state: .loading)
    if let previousDetail { navigationStandInDetail = previousDetail }
    reload()
  }

  func enterCreatorDirectory() {
    isWorkbenchActive = false
    isCreatorDirectoryActive = true
    isReadingCreatorWorkInDirectory = false
    selectedHosts = []
    selectedTagNormalizedNames = []
    selectedScope = .all
    selectedCollectionID = nil
    searchText = ""
    discardVisibleList(state: .loading)
    if let remembered = sessionDirectoryCreatorID {
      selectedCreatorID = remembered
      if selectedCreatorSnapshot?.id != remembered {
        selectedCreatorSnapshot = nil
      }
      refreshSelectedCreator()
    } else {
      selectedCreatorID = nil
      selectedCreatorSnapshot = nil
    }
    reloadCreators()
  }

  /// Sidebar / filter chip: leave the directory and filter the middle list.
  /// Tapping the same creator again clears the filter, matching existing chips.
  func selectCreator(_ id: CreatorID) {
    isWorkbenchActive = false
    isCreatorDirectoryActive = false
    isReadingCreatorWorkInDirectory = false
    searchText = ""
    if selectedCreatorID == id {
      selectedCreatorID = nil
      selectedCreatorSnapshot = nil
    } else {
      selectedCreatorID = id
      sessionDirectoryCreatorID = id
      selectedCreatorSnapshot = navigationCounts.pinnedCreators.first(where: { $0.id == id })
        ?? creatorDirectoryRows.first(where: { $0.id == id })
      refreshSelectedCreator()
    }
    selectedHosts = []
    selectedTagNormalizedNames = []
    selectedScope = .all
    selectedCollectionID = nil
    reload()
  }

  /// Directory row: keep the catalog in the middle column and load this creator's works on the right.
  func focusCreatorInDirectory(_ id: CreatorID) {
    isWorkbenchActive = false
    isCreatorDirectoryActive = true
    if selectedCreatorID == id, isReadingCreatorWorkInDirectory {
      leaveCreatorWorkReading()
      return
    }
    let switching = selectedCreatorID != id
    selectedCreatorID = id
    sessionDirectoryCreatorID = id
    selectedCreatorSnapshot = creatorDirectoryRows.first(where: { $0.id == id })
      ?? navigationCounts.pinnedCreators.first(where: { $0.id == id })
      ?? selectedCreatorSnapshot
    searchText = ""
    selectedHosts = []
    selectedTagNormalizedNames = []
    selectedScope = .all
    selectedCollectionID = nil
    isReadingCreatorWorkInDirectory = false
    if switching {
      discardVisibleList(state: .loading)
    }
    refreshSelectedCreator()
    reload()
  }

  func leaveCreatorWorkReading() {
    guard isCreatorDirectoryActive else { return }
    isReadingCreatorWorkInDirectory = false
    selectedTaskIDs = []
    detail = nil
    setDetailState(.idle)
  }

  func handleCreatorAssociationChanged() {
    reloadNavigationCounts()
    refreshSelectedCreator()
    if isCreatorDirectoryActive { reloadCreators() }
    if selectedCreatorID != nil { reload() }
  }

  func setCreatorPinned(_ id: CreatorID, pinned: Bool) {
    guard let history else { return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let result = await worker.setCreatorPinned(history, creatorID: id, pinned: pinned)
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        self.creatorFailure = nil
        self.reloadNavigationCounts()
        self.refreshSelectedCreator()
        if self.isCreatorDirectoryActive { self.reloadCreators() }
      case .pinLimit:
        self.creatorFailure = "最多置顶 5 位博主，请先取消一位再置顶。"
      case .failure:
        self.creatorFailure = "无法更新置顶，请稍后重试。"
      }
    }
  }

  func dismissCreatorFailure() { creatorFailure = nil }

  /// 删除博主：只删博主和它与作品的关联，作品本身留在资料库。
  func deleteCreator(_ id: CreatorID) {
    guard let history else { return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let deleted = await worker.deleteCreator(history, creatorID: id)
      guard let self, generation == self.configurationGeneration else { return }
      if deleted {
        self.creatorFailure = nil
        if self.selectedCreatorID == id {
          self.selectedCreatorID = nil
          self.selectedCreatorSnapshot = nil
          self.isReadingCreatorWorkInDirectory = false
        }
        self.reloadNavigationCounts()
        if self.isCreatorDirectoryActive { self.reloadCreators() }
      } else {
        self.creatorFailure = "无法删除博主，请稍后重试。"
      }
    }
  }

  private func clearCreatorMode(clearsRows: Bool = true) {
    // 从博主页回到普通列表：列表整表重建、从最上面开始。原来沿用博主作品那段的
    // 滚动位置，详情已自动接住第一条，列表却停在一个月前（2026-10-01 走查）。
    // 选中项也清掉：博主页里正在读的那条也在「全部」里，列表会先滚去它那里（实测停在 9 月 8 日），
    // 再被自动选中的第一条换掉，位置却留在原处。清掉后新列表自己接住第一条。
    if isCreatorDirectoryActive {
      searchScrollToTopToken += 1
      selectedTaskIDs = []
      // 博主作品还留在 rows 里：新列表落地前那一秒，「全部」下面只剩这位博主的两三条，
      // 阅读区还落到「还没有保存页面」（2026-10-01 自查）。先清空并标成载入中，
      // 列表和阅读区都按「正在换列表」显示。
      if clearsRows {
        rows = []
        listState = .loading
      }
    }
    selectedCreatorID = nil
    selectedCreatorSnapshot = nil
    isCreatorDirectoryActive = false
    isReadingCreatorWorkInDirectory = false
    creatorNextCursor = nil
  }

  func addTag(_ rawName: String) {
    guard
      let history,
      let taskID = selectedTaskID,
      canEditTags,
      let normalized = HistoryTagNormalizer.normalized(rawName),
      !Self.isReservedTagName(normalized.normalizedName)
    else { return }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result = await worker.addTag(history, rawName: rawName, taskID: taskID)
      guard !Task.isCancelled else { return }
      self?.receiveTagMutation(result, taskID: taskID, generation: generation)
    }
  }

  /// 「自有」「外部」「已使用」「已归档」是系统标记：界面上不当标签显示，也不让手动当标签贴——
  /// 贴上了看不见、摘不掉。归属走「改为自有 / 外部」，已使用只由 MCP 写。
  static func isReservedTagName(_ normalizedName: String) -> Bool {
    MaterialCatalog.systemTagNormalizedNames.contains(normalizedName)
  }

  /// 受保护的名字（系统标记 + 素材类型 + 「真人口播」）：不能合并、改名、删除，标签管理里不列。
  static func isProtectedTagName(_ normalizedName: String) -> Bool {
    MaterialCatalog.protectedTagNormalizedNames.contains(normalizedName)
  }

  /// 行内加标签：右键菜单要能给任意一行贴标签，而不是先打开它再贴。
  ///
  /// 写入走和 `addTag(_:)` 完全相同的 worker 调用；差别只在成功之后——
  /// 目标不是当前选中那条时没有详情要刷新，只需要把标签库和侧栏计数更新掉。
  func addTag(_ rawName: String, to taskID: TaskID) {
    guard
      let history, !isReadOnly, !isDeleting,
      let normalized = HistoryTagNormalizer.normalized(rawName),
      !Self.isReservedTagName(normalized.normalizedName)
    else { return }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result = await worker.addTag(history, rawName: rawName, taskID: taskID)
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        if self.selectedTaskID == taskID { self.loadDetailForSelection() }
        self.reloadAvailableTags()
        self.reloadNavigationCounts()
      case let .failure(code):
        self.tagErrorCode = code
      }
    }
  }

  /// 素材类型与「已使用」的开关：有就摘掉，没有就贴上。
  ///
  /// 和行内加标签走同一条 worker 通道；成功后整表重载而不是只刷计数——在「未使用」
  /// 里把一条标成已使用，它应当立刻从列表里消失。
  func toggleMaterialTag(_ rawName: String, on taskID: TaskID, isOn: Bool) {
    guard
      let history, !isReadOnly, !isDeleting,
      let tag = HistoryTagNormalizer.normalized(rawName)
    else { return }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result = isOn
        ? await worker.addTag(history, rawName: rawName, taskID: taskID)
        : await worker.removeTag(history, normalizedName: tag.normalizedName, taskID: taskID)
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        self.reloadAvailableTags()
        self.reload()
      case let .failure(code):
        self.tagErrorCode = code
      }
    }
  }

  /// 把一条内容改成「自有」或「外部」。和默认规则一致时两个保留标签都摘掉，
  /// 否则贴目标、摘另一个（`ContentOwnership.tagChanges`）。成功后整表重载：
  /// 在「自有」里改成外部，它应当立刻从列表里消失。
  func setOwnership(_ target: ContentOwnership, taskID: TaskID, canonicalURL: String, host: String) {
    guard let history, !isReadOnly, !isDeleting else { return }
    let changes = ContentOwnership.tagChanges(to: target, canonicalURL: canonicalURL, host: host)
    let removals = changes.remove.compactMap { HistoryTagNormalizer.normalized($0)?.normalizedName }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      var failure: StorageErrorCode?
      for name in removals {
        if case let .failure(code) = await worker.removeTag(history, normalizedName: name, taskID: taskID) { failure = code }
      }
      for name in changes.add where failure == nil {
        if case let .failure(code) = await worker.addTag(history, rawName: name, taskID: taskID) { failure = code }
      }
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      if let failure { self.tagErrorCode = failure }
      self.reloadAvailableTags()
      self.reloadKeepingNeighbor(of: taskID)
      if self.selectedTaskID == taskID { self.loadDetailForSelection() }
    }
  }

  func removeTag(_ tag: HistoryTag) {
    guard let history, let taskID = selectedTaskID, canEditTags else { return }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result = await worker.removeTag(history, normalizedName: tag.normalizedName, taskID: taskID)
      guard !Task.isCancelled else { return }
      self?.receiveTagMutation(result, taskID: taskID, generation: generation)
    }
  }

  var isSelectedFavorite: Bool { detail?.isFavorite ?? false }
  var canToggleFavorite: Bool { history != nil && !isReadOnly && selectedTaskID != nil && !isDeleting }

  /// 收藏／取消收藏当前选中条目。复用标签变更那条 Task 通道：两者都是对选中条目的
  /// 轻量标注写入，且互斥进行没问题。
  func toggleFavorite() {
    guard let history, let taskID = selectedTaskID, canToggleFavorite else { return }
    let target = !isSelectedFavorite
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result = await worker.setFavorite(history, isFavorite: target, taskID: taskID)
      guard !Task.isCancelled else { return }
      self?.receiveFavoriteMutation(result, taskID: taskID, isFavorite: target, generation: generation)
    }
  }

  /// 行内收藏：列表行悬停时露出的那颗星。
  ///
  /// 和详情页的 `toggleFavorite()` 走同一个 worker 写入，区别只在目标不必是
  /// 当前选中那条——为了点一下星标而先把整条详情载进来，代价和风险都不值。
  func toggleFavorite(taskID: TaskID) {
    guard let history, !isReadOnly, !isDeleting else { return }
    let target = !(rows.first(where: { $0.taskID == taskID })?.isFavorite == true)
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let result = await worker.setFavorite(history, isFavorite: target, taskID: taskID)
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        self.applyFavoriteLocally(taskID: taskID, isFavorite: target)
        self.reloadNavigationCounts()
        // 只有正在看「收藏」时行才会进出列表，其它筛选下重载只是平白闪一下。
        if self.selectedScope == .favorite { self.reload() }
      case let .failure(code):
        self.tagErrorCode = code
      }
    }
  }

  /// 就地翻转一行的收藏位，不回读数据库——否则点一次星标要整表重载。
  private func applyFavoriteLocally(taskID: TaskID, isFavorite: Bool) {
    if let d = detail, d.task.id == taskID, selectedTaskID == taskID {
      detail = HistoryDetailProjection(
        task: d.task, snapshots: d.snapshots, runs: d.runs,
        tags: d.tags, media: d.media, hadMediaDescriptor: d.hadMediaDescriptor,
        isFavorite: isFavorite)
    }
    guard let index = rows.firstIndex(where: { $0.taskID == taskID }) else { return }
    let old = rows[index]
    rows[index] = HistoryRowProjection(
      taskID: old.taskID, title: old.title, canonicalURL: old.canonicalURL, host: old.host,
      sourceLabel: old.sourceLabel, latestRunKind: old.latestRunKind,
      latestRunStatus: old.latestRunStatus, latestModel: old.latestModel,
      updatedAtMilliseconds: old.updatedAtMilliseconds,
      createdAtMilliseconds: old.createdAtMilliseconds,
      latestRunAtMilliseconds: old.latestRunAtMilliseconds, usageCost: old.usageCost,
      artifactPreview: old.artifactPreview, sourcePreview: old.sourcePreview,
      author: old.author, published: old.published, hasTranscript: old.hasTranscript,
      hasMedia: old.hasMedia, transcriptionFailed: old.transcriptionFailed, hasSummary: old.hasSummary, hasMindMap: old.hasMindMap,
      isFavorite: isFavorite, coverURL: old.coverURL, likes: old.likes,
      comments: old.comments, shares: old.shares, collects: old.collects, views: old.views,
      tagNames: old.tagNames)
  }

  private func receiveFavoriteMutation(
    _ result: TagMutationResult, taskID: TaskID, isFavorite: Bool, generation: UUID
  ) {
    guard generation == configurationGeneration, selectedTaskID == taskID else { return }
    switch result {
    case .success:
      // 就地翻转详情里的收藏位，工具栏星标立刻更新——不重载整条详情，避免
      // 「正在载入详情」闪屏（翻一个 bool 没必要把快照、运行、媒体全拉一遍）。
      // 详情和列表行一起翻：原来只改详情，行上的星和右键菜单还是旧状态（2026-10-01 体检）。
      applyFavoriteLocally(taskID: taskID, isFavorite: isFavorite)
      // 侧栏「收藏」计数刷新。
      reloadNavigationCounts()
      // 只有正在看「收藏」筛选时，列表才需要整表重载（行要进/出列表）；
      // 其它筛选下列表不受影响，重载只会平白闪一下。
      if selectedScope == .favorite { reloadKeepingNeighbor(of: taskID) }
    case let .failure(code):
      tagErrorCode = code
    }
  }

  /// 这一条马上要离开当前列表（取消收藏、改归属）：重载后接住它的相邻那条，
  /// 而不是跳回列表第一条（2026-10-01 体检）。
  func reloadKeepingNeighbor(of taskID: TaskID) {
    if let index = rows.firstIndex(where: { $0.taskID == taskID }) {
      let neighbor = rows.indices.contains(index + 1) ? rows[index + 1].taskID
        : (index > 0 ? rows[index - 1].taskID : nil)
      fallbackSelectionTaskID = neighbor
    }
    reload()
  }

  func suggestedTags(matching input: String, excluding assigned: [HistoryTag]) -> [HistoryTag] {
    let needle = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let assignedNames = Set(assigned.map(\.normalizedName))
    // 按用过的次数排：常用的在前；同样次数时名字以输入开头的在前，再按名字。
    let usage = Dictionary(navigationCounts.tags.map { ($0.tag.normalizedName, $0.count) }, uniquingKeysWith: max)
    return availableTags.filter {
      !assignedNames.contains($0.normalizedName)
        && !Self.isReservedTagName($0.normalizedName)
        && (needle.isEmpty || $0.name.lowercased().contains(needle))
    }
    .sorted { lhs, rhs in
      let left = usage[lhs.normalizedName] ?? 0, right = usage[rhs.normalizedName] ?? 0
      if left != right { return left > right }
      if !needle.isEmpty {
        let lp = lhs.name.lowercased().hasPrefix(needle), rp = rhs.name.lowercased().hasPrefix(needle)
        if lp != rp { return lp }
      }
      return lhs.name < rhs.name
    }
  }

  // MARK: - 标签管理（2026-09-24）

  /// 标签管理里列出的标签：带条数，系统标记不列（它们不是「讲什么」）。
  var manageableTags: [HistoryNavigationTag] {
    navigationCounts.tags.filter { !Self.isProtectedTagName($0.tag.normalizedName) }
  }

  func renameTag(_ tag: HistoryTag, to rawName: String) {
    guard let target = HistoryTagNormalizer.normalized(rawName) else {
      tagManagementMessage = "标签名需要 1–\(HistoryTagNormalizer.maximumCharacterCount) 个字，且不能只有符号。"
      return
    }
    guard !Self.isProtectedTagName(target.normalizedName) else {
      tagManagementMessage = "「\(target.name)」是系统保留的名字，换一个吧。"
      return
    }
    let mergesIntoExisting = target.normalizedName != tag.normalizedName
      && navigationCounts.tags.contains { $0.tag.normalizedName == target.normalizedName }
    runTagManagement(
      affected: [tag.normalizedName],
      success: mergesIntoExisting ? "「\(tag.name)」已并入「\(target.name)」" : "已改名为「\(target.name)」",
      operation: .rename(tag.normalizedName, target.name)
    )
  }

  func mergeTags(_ tags: [HistoryTag], into rawTarget: String) {
    guard tags.count >= 2 || (tags.count == 1 && tags[0].normalizedName != HistoryTagNormalizer.normalized(rawTarget)?.normalizedName) else {
      tagManagementMessage = "至少选两个标签再合并。"
      return
    }
    guard let target = HistoryTagNormalizer.normalized(rawTarget), !Self.isProtectedTagName(target.normalizedName) else {
      tagManagementMessage = "合并后的名字不可用，换一个吧。"
      return
    }
    let names = tags.map(\.normalizedName)
    runTagManagement(affected: names, success: "已把 \(tags.count) 个标签合并为「\(target.name)」", operation: .merge(names, target.name))
  }

  func deleteTagEverywhere(_ tag: HistoryTag) {
    runTagManagement(affected: [tag.normalizedName], success: "已删除标签「\(tag.name)」，资料都还在", operation: .delete(tag.normalizedName))
  }

  func clearTagManagementMessage() { tagManagementMessage = nil }

  /// 启动时挂上「AI 整理标签」。合并只走 `HistoryApplicationService.mergeTags`；
  /// 备份由调用方提供，失败即不执行（见 `TagTidyController`）。
  func installTagTidy(
    tidier: any TagTidying,
    gate: ModelCallGate,
    store: FrequentTagStore,
    backup: @escaping @Sendable () async throws -> Void
  ) {
    frequentTagStore = store
    frequentTagsModel = FrequentTagsModel(store: store)
    tagTidy = TagTidyController(
      tidier: tidier, gate: gate, store: store,
      tags: { [weak self] in self?.manageableTags ?? [] },
      isReadOnly: { [weak self] in self?.isReadOnly ?? true },
      backup: backup,
      merge: { [weak self] sources, target in
        guard let history = await self?.history else { throw RepositoryFailure.unavailable }
        _ = try await Task.detached { try history.mergeTags(sources, into: target) }.value
      },
      didApply: { [weak self] in
        guard let self else { return }
        self.frequentTagsModel?.reload()
        self.selectedTagNormalizedNames = []
        self.reloadAvailableTags()
        self.reloadNavigationCounts()
        self.reload()
      }
    )
  }

  private enum TagManagementOperation: Sendable {
    case rename(String, String)
    case merge([String], String)
    case delete(String)
  }

  private func runTagManagement(affected: [String], success: String, operation: TagManagementOperation) {
    guard let history, !isReadOnly, !isDeleting else {
      tagManagementMessage = "当前是只读状态，不能修改标签。"
      return
    }
    let generation = configurationGeneration
    tagMutationTask?.cancel(); tagErrorCode = nil
    tagMutationTask = Task { [weak self, worker] in
      let result: TagMutationResult
      switch operation {
      case let .rename(source, target): result = await worker.renameTag(history, normalizedName: source, to: target)
      case let .merge(sources, target): result = await worker.mergeTags(history, sources: sources, into: target)
      case let .delete(name): result = await worker.deleteTagEverywhere(history, normalizedName: name)
      }
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        self.tagManagementMessage = success
        // 被改名 / 合并 / 删除的标签不再存在，正在按它筛选就会停在空列表上。
        let gone = Set(affected)
        if !self.selectedTagNormalizedNames.isDisjoint(with: gone) {
          self.selectedTagNormalizedNames.subtract(gone)
        }
        self.reloadAvailableTags()
        self.reloadNavigationCounts()
        self.reload()
        if self.selectedTaskID != nil { self.loadDetailForSelection() }
      case let .failure(code):
        self.tagErrorCode = code
        self.tagManagementMessage = "没有改成功，请稍后再试。"
      }
    }
  }
  func requestExport(_ format: HistoryExportFormat) {
    guard let history, let taskID = selectedTaskID, !isPreparingExport else { return }
    let generation = configurationGeneration, requestID = UUID()
    exportRequestID = requestID
    isPreparingExport = true; exportFile = nil
    isExportPanelPresented = false; isExportPreparationFailurePresented = false; isExportSaveFailurePresented = false
    exportTask = Task { [weak self, worker] in
      let result = await worker.export(history, taskID: taskID, format: format)
      guard !Task.isCancelled else { return }
      self?.receiveExport(result, taskID: taskID, generation: generation, requestID: requestID)
    }
  }

  /// 拷贝全文与富格式导出共用：与 .md 导出同源的完整 Markdown 及文件名。
  /// 同步读仓库（导出投影很小）；失败返回 nil 由调用方走既有导出失败提示。
  /// 导出/拷贝全文用的**干净正文**——与 App 阅读区一致：只含标题、最小
  /// frontmatter（作者/发布/来源）与正文，不含 Core 档案的运行记录、导出
  /// 版本、UTC 捕获时间等内部元数据。优先原文 snapshot（非转写），回退最新。
  func composeExportMarkdown(
    selection: ExportContentSelection? = nil
  ) -> (baseFilename: String, markdown: String)? {
    guard let detail else { return nil }
    // 正文取最新快照（含转写与整理稿），frontmatter 取最新的**来源**快照。
    //
    // 原来正文也排除转写稿，理由写的是「优先原文 snapshot」。但视频条目的「原文」
    // 就是几十字的 caption——抓一条视频、转写、整理，然后导出 Markdown/纯文本/
    // PDF/Word 或「拷贝全文」，拿到的全是那几十字，几千字转写稿一个字都不在。
    // 而阅读区显示的是 snapshots.last（转写稿）、总结喂给模型的也是 snapshots.last，
    // 「编辑转写」的说明更是明写「保存后总结、翻译与导出都使用校对后的文本」。
    // 四条导出路径与 UI 承诺、阅读区、总结输入全都对不上，只有 .json 完整导出
    // 能拿到转写内容。
    //
    // 作者/发布时间这类 frontmatter 仍应来自来源快照——转写稿没有这些字段，
    // 这正是阅读区 latestSourceSnapshot 已有的区分。
    guard let snapshot = detail.snapshots.last else { return nil }
    // 同上：派生层不止听写一种，判据统一走 `captionSnapshot`。
    let sourceSnapshot = LayeredSourceDocument.captionSnapshot(in: detail.snapshots) ?? snapshot
    let sourceNote = MarkdownNoteFrontmatter.parse(sourceSnapshot.bodyText)
    let resolved = selection ?? ExportContentSelection.everything(in: detail)
    let body = Self.exportBody(from: detail, selection: resolved)
    func nonEmpty(_ value: String?) -> String? {
      guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
      return trimmed
    }
    // 标题与作者/发布时间取来源快照：转写稿的标题常是空的或「转写」这类占位，
    // 作者/发布时间它根本没有。
    let storedTitle = nonEmpty(sourceSnapshot.title)
      ?? nonEmpty(snapshot.title)
      ?? CapturedDocumentTitle.display(nil, for: detail.task.canonicalURL)
    let prepared = ReadingDocumentExport.preparedExport(
      storedTitle: storedTitle,
      canonicalURL: detail.task.canonicalURL,
      body: body.trimmingCharacters(in: .whitespacesAndNewlines)
    )

    var lines: [String] = ["---", "title: \(yamlQuoted(prepared.title))"]
    if prepared.includesSource {
      lines.append("source: \(yamlQuoted(detail.task.canonicalURL))")
    }
    if let author = nonEmpty(sourceNote.author) { lines.append("author: \(yamlQuoted(author))") }
    if let published = nonEmpty(sourceNote.published) { lines.append("published: \(yamlQuoted(published))") }
    lines.append("---")
    lines.append("")
    lines.append("# \(prepared.title)")
    lines.append("")
    lines.append(prepared.body)

    let base = sanitizedExportFilename(prepared.title)
    let named = resolved.filenameSuffix.map { base + "（\($0)）" } ?? base
    return (named, lines.joined(separator: "\n"))
  }

  /// 正文导出的顺序：总结、当前页签那一层、其余勾选的正文层、评论。
  /// 没传选择时全部都带上，顺序仍是总结、原文、译文、评论。
  /// 没有总结或译文就不出现空标题。评论只在最后出现一次；
  /// 译文里如果又带了一遍评论，挪到「评论（译文）」，不再整段重复。
  /// 「全部数据」仍走原来的 JSON，这里不改它。
  nonisolated static func exportBody(
    from detail: HistoryDetailProjection,
    selection: ExportContentSelection? = nil
  ) -> String {
    let resolved = selection ?? ExportContentSelection.everything(in: detail)
    let document = ExportContentDocument(detail: detail)
    return document.body(selecting: resolved)
  }

  private func yamlQuoted(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  private func sanitizedExportFilename(_ title: String) -> String {
    let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
    let cleaned = title.components(separatedBy: invalid).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let bounded = cleaned.isEmpty ? "导出" : String(cleaned.prefix(80))
    return bounded
  }

  func cancelExport() { invalidateExportPreparation() }
  func completeExportSave() {
    exportFile = nil
    isExportPanelPresented = false
    isExportSaveFailurePresented = false
  }
  func failExportSave() {
    exportFile = nil
    isExportPanelPresented = false
    isExportSaveFailurePresented = true
  }

  /// 用户已经选好路径。再点一次导出会取消上一份，避免两份一起写同一个路径。
  /// 排版必须留在主线程：`NSLayoutManager` 和系统的 Word 转换不能丢到后台。
  /// 失败不写出文件，走现有的保存失败提示。
  func startStyledExport(_ job: StyledExportJob) {
    styledExportTask?.cancel()
    let token = UUID()
    styledExportToken = token
    isStyledExportRunning = true
    isExportSaveFailurePresented = false
    CopyFeedbackController.shared.showGenerating(job.kind)
    styledExportTask = Task { @MainActor [weak self] in
      await Task.yield()
      guard let self, self.styledExportToken == token else { return }
      let data: Data?
      switch job.kind {
      case .pdf:
        data = ReadingDocumentExport.pdfData(from: ReadingDocumentExport.styledDocument(
          composedMarkdown: job.markdown,
          context: job.context,
          readingFont: job.readingFont,
          localImageURLs: job.localImageURLs
        ))
      case .docx:
        data = try? ReadingDocumentExport.docxData(from: ReadingDocumentExport.styledDocument(
          composedMarkdown: job.markdown,
          context: job.context,
          readingFont: job.readingFont,
          localImageURLs: job.localImageURLs
        ))
      }
      guard self.styledExportToken == token else { return }
      self.isStyledExportRunning = false
      guard let data, !data.isEmpty else {
        CopyFeedbackController.shared.hide()
        self.failExportSave()
        return
      }
      do {
        try ReadingDocumentExport.writePreparedExport(data, to: job.destination)
        CopyFeedbackController.shared.showExported(job.kind)
      } catch {
        CopyFeedbackController.shared.hide()
        self.failExportSave()
      }
    }
  }
  func dismissExportPreparationFailure() { isExportPreparationFailurePresented = false }
  func dismissExportSaveFailure() { isExportSaveFailurePresented = false }
  func requestDeletion(protectedTaskIDs: Set<TaskID> = []) {
    guard canDelete else { return }
    let protected = selectedTaskIDs.intersection(protectedTaskIDs)
    guard selectedTaskIDs.subtracting(protected).isEmpty == false else {
      isProtectedDeletionAlertPresented = true
      return
    }
    pendingDeletionTaskIDs = selectedTaskIDs
    pendingProtectedDeletionTaskIDs = protected
    pendingDeletionIsPermanent = selectedScope == .trash
    isDeleteConfirmationPresented = true
  }
  func requestDeletion(protectedTaskID: TaskID?) {
    requestDeletion(protectedTaskIDs: Set(protectedTaskID.map { [$0] } ?? []))
  }

  func cancelDeletion() {
    pendingDeletionTaskIDs = []
    pendingProtectedDeletionTaskIDs = []
    pendingDeletionIsPermanent = false
    isDeleteConfirmationPresented = false
  }
  func dismissDeleteFailure() { isDeleteFailurePresented = false }
  func dismissProtectedDeletionAlert() { isProtectedDeletionAlertPresented = false }
  func dismissDeleteOutcome() { isDeleteOutcomePresented = false; deleteOutcomeTitle = ""; deleteOutcomeMessage = "" }

  func confirmDeletion(protectedTaskIDs: Set<TaskID> = []) {
    guard !pendingDeletionTaskIDs.isEmpty, let history, !isReadOnly, !isDeleting else {
      pendingDeletionTaskIDs = []
      pendingProtectedDeletionTaskIDs = []
      isDeleteConfirmationPresented = false
      return
    }
    let protected = pendingDeletionTaskIDs.intersection(protectedTaskIDs)
    let taskIDs = pendingDeletionTaskIDs.subtracting(protected)
    guard !taskIDs.isEmpty else {
      pendingDeletionTaskIDs = []
      pendingProtectedDeletionTaskIDs = []
      isDeleteConfirmationPresented = false
      isProtectedDeletionAlertPresented = true
      return
    }
    let generation = configurationGeneration, requestID = UUID()
    let permanently = pendingDeletionIsPermanent
    deleteRequestID = requestID; isDeleteConfirmationPresented = false; isDeleting = true; deleteErrorCode = nil
    deleteTask = Task { [weak self, worker] in
      let result = permanently
        ? await worker.delete(history, taskIDs: taskIDs)
        : await worker.moveToTrash(history, taskIDs: taskIDs)
      if permanently, case let .success(batch, mediaToCleanup) = result, let store = self?.mediaStore {
        // Fail closed: if the repository cannot prove the content hash is no
        // longer referenced, retain the shared file for a later safe cleanup.
        var checkedHashes: Set<String> = []
        let candidates = mediaToCleanup.filter {
          batch.deletedTaskIDs.contains($0.taskID) && checkedHashes.insert($0.contentSHA256).inserted
        }
        // 引用检查是 SQL 查询，同样在 worker 上串行执行。查询失败的哈希
        // 不出现在结果里，也就永远不会被当成「可删」。
        let referenceStates = await worker.mediaReferenceStates(
          history, contentSHA256s: candidates.map(\.contentSHA256)
        )
        for asset in candidates {
          guard let stillReferenced = referenceStates[asset.contentSHA256] else { continue }
          store.deleteFileIfUnreferenced(asset: asset, stillReferenced: stillReferenced)
        }
      }
      guard !Task.isCancelled else { return }
      self?.receiveDeletion(
        result,
        protectedCount: protected.count,
        generation: generation,
        requestID: requestID,
        removedPermanently: permanently
      )
    }
  }
  func confirmDeletion(protectedTaskID: TaskID?) {
    confirmDeletion(protectedTaskIDs: Set(protectedTaskID.map { [$0] } ?? []))
  }

  func moveToTrash(taskIDs: Set<TaskID>) {
    guard canDelete, let history, !isReadOnly, !isDeleting, !taskIDs.isEmpty else { return }
    let generation = configurationGeneration, requestID = UUID()
    deleteRequestID = requestID; isDeleting = true; deleteErrorCode = nil
    deleteTask = Task { [weak self, worker] in
      let result = await worker.moveToTrash(history, taskIDs: taskIDs)
      guard !Task.isCancelled else { return }
      self?.receiveDeletion(
        result,
        protectedCount: 0,
        generation: generation,
        requestID: requestID,
        removedPermanently: false
      )
    }
  }

  func restoreFromTrash(taskIDs: Set<TaskID>) {
    guard let history, !isReadOnly, !isDeleting, !taskIDs.isEmpty else { return }
    let generation = configurationGeneration, requestID = UUID()
    deleteRequestID = requestID; isDeleting = true; deleteErrorCode = nil
    deleteTask = Task { [weak self, worker] in
      let result = await worker.restoreFromTrash(history, taskIDs: taskIDs)
      guard !Task.isCancelled else { return }
      self?.receiveDeletion(
        result,
        protectedCount: 0,
        generation: generation,
        requestID: requestID,
        removedPermanently: false
      )
    }
  }

  func purgeTrash(olderThanDays: Int) {
    guard let history, !isReadOnly, !isDeleting else { return }
    let generation = configurationGeneration
    let doubtStore = transcriptDoubtStore
    Task { [weak self, worker] in
      let result = await worker.purgeTrash(history, olderThanDays: olderThanDays, doubtStore: doubtStore)
      guard generation == self?.configurationGeneration else { return }
      if let code = result.1 {
        self?.deleteErrorCode = code
        self?.isDeleteFailurePresented = true
        return
      }
      if self?.selectedScope == .trash { self?.reload() }
      self?.reloadNavigationCounts()
    }
  }

  func trashCount() -> Int { navigationCounts.trash }

  /// 换列表后自动接住第一条：等新列表先画出来再选。
  ///
  /// 原来行和选中在同一拍里一起改，列表、选中高亮、详情头一起重排，点侧栏要等
  /// 三四百毫秒才看到新列表（2026-10-02 实测）。拆成两拍，列表先出来，详情紧跟着换。
  /// `replacingStaleSelection`：选中的那条已不在新列表里，但详情还留着它——这时也接住第一条。
  /// 期间用户自己点了列表里的哪一条（选中落在列表里），就不再抢。
  private func selectFirstRowAfterListPaint(replacingStaleSelection: Bool = false) {
    let generation = configurationGeneration, requestID = listRequestID
    DispatchQueue.main.async { [weak self] in
      guard let self, generation == self.configurationGeneration, requestID == self.listRequestID,
            let first = self.rows.first?.taskID else { return }
      let isStale = replacingStaleSelection
        && self.selectedTaskIDs.isDisjoint(with: self.rows.map(\.taskID))
      guard self.selectedTaskIDs.isEmpty || isStale else { return }
      self.selectedTaskID = first
    }
  }

  private func receiveInitialPage(
    _ result: PageResult,
    generation: UUID,
    requestID: UUID,
    preservedSelection: Set<TaskID>? = nil
  ) {
    guard generation == configurationGeneration, requestID == listRequestID else { return }
    switch result {
    case let .success(page):
      defer { fallbackSelectionTaskID = nil }
      if let newTop = page.rows.first?.taskID, !rows.isEmpty,
         newTop != rows.first?.taskID, !rows.contains(where: { $0.taskID == newTop }) {
        listRebuildToken += 1
      }
      rows = page.rows; nextCursor = page.nextCursor; listState = page.rows.isEmpty ? .empty : .loaded
      PerfProbe.mark("list.applied rows=\(page.rows.count)")
      searchResultCount = searchText.isEmpty ? nil : page.totalCount
      if searchText != lastReceivedSearchText {
        lastReceivedSearchText = searchText
        searchScrollToTopToken += 1
      }
      loadFavicons(for: page.rows, generation: generation)
      refreshRelatedRows()
      if let preservedSelection {
        selectedTaskIDs = preservedSelection
        if preservedSelection.isEmpty {
          navigationStandInDetail = nil
          detail = nil
          setDetailState(.idle)
        } else if detail == nil {
          loadDetailForSelection()
        }
        return
      }
      if page.rows.isEmpty {
        navigationStandInDetail = nil
        selectedTaskIDs = []; detail = nil; setDetailState(.idle)
      } else if selectedTaskIDs.isEmpty {
        if suppressesAutomaticSelection {
          // 图库/博主作品：阅读点选与批量勾选分开，进入时不自动打勾首条。
          navigationStandInDetail = nil
          detail = nil
          setDetailState(.idle)
        } else {
          selectFirstRowAfterListPaint()
        }
      } else {
        let visible = Set(rows.map(\.taskID))
        // 搜索或筛选把原选中项排除后，交集会变空。列表明明有结果却把详情清成
        // 空白，会让用户误以为「没有搜索结果」。自动接住第一条可见结果。
        // 博主目录与来源平台图库除外：右侧应先列出卡片，点进后再读。
        if selectedTaskIDs.isDisjoint(with: visible) {
          if suppressesAutomaticSelection {
            selectedTaskIDs = []
            detail = nil
            setDetailState(.idle)
          } else if let fallback = fallbackSelectionTaskID, visible.contains(fallback) {
            selectedTaskID = fallback
          } else {
            // 旧选中先不清：清空会让详情区先闪「从左边选一条内容」、再闪「正在载入详情…」，
            // 才换成新的一条（2026-10-04 走查：切到「视频」分区 1.5 秒换了四个样子）。
            // 上一条留在屏幕上，等第一条读出来整体换掉。
            selectFirstRowAfterListPaint(replacingStaleSelection: true)
          }
        } else {
          selectedTaskIDs.formIntersection(visible)
          if selectedTaskID != nil {
            // 选中的还是同一条、详情已在屏幕上：不重读。原来搜索框每停一下就整条详情重读重画，
            // 打字卡、右栏闪（2026-10-01 体检）。
            if detail?.task.id != selectedTaskID { loadDetailForSelection() }
          } else {
            // 多选仍保留批量语义，不擅自收窄成第一条。
            detail = nil
            setDetailState(.idle)
          }
        }
      }
    case let .failure(code):
      navigationStandInDetail = nil
      listState = .failed; listErrorCode = code; rows = []; selectedTaskIDs = []; detail = nil; setDetailState(.idle)
    }
  }

  private func receiveNextPage(_ result: PageResult, generation: UUID, requestID: UUID) {
    guard generation == configurationGeneration, requestID == listRequestID else { return }
    isLoadingNextPage = false
    switch result {
    case let .success(page):
      let existing = Set(rows.map(\.taskID)); let additions = page.rows.filter { !existing.contains($0.taskID) }
      rows.append(contentsOf: additions); nextCursor = page.nextCursor
      PerfProbe.mark("list.nextPage.applied rows=\(rows.count)")
      loadFavicons(for: additions, generation: generation)
    case let .failure(code): listErrorCode = code
    }
  }

  /// 单次点选马上读。连按只取消正在读的那条，等选中停稳再读最后一条。
  private func scheduleDetailAfterSelectionChange() {
    detailSettleTask?.cancel()
    if selectionLoadsImmediately || selectedTaskID == nil {
      loadDetailForSelection()
      return
    }
    detailTask?.cancel()
    let taskID = selectedTaskID
    detailSettleTask = Task { [weak self] in
      try? await Task.sleep(for: DetailSelectionPace.settle)
      guard !Task.isCancelled, let self, self.selectedTaskID == taskID else { return }
      self.loadDetailForSelection()
    }
  }

  private func loadDetailForSelection() {
    invalidateExportPreparation()
    guard let history, let taskID = selectedTaskID else {
      localMediaLease = nil
      localMediaFileURL = nil
      localMediaResolutionFailure = nil
      localMediaOriginalMissing = nil
      detail = nil
      localImageURLs = []
      setDetailState(.idle)
      return
    }
    // 上一条详情留在屏幕上，直到新详情读出来再整体换掉。清空会让详情视图树被
    // 拆成一屏转圈再重建，每次切换要多跑一整轮 AppKit 布局；媒体和图片这些配套
    // 状态也一起留到 `receiveDetail`，避免中途卡片消失又出现，白白多一次重排。
    let generation = configurationGeneration, requestID = UUID()
    detailRequestID = requestID; detailTask?.cancel(); detailErrorCode = nil; setDetailState(.loading)
    PerfProbe.mark("detail.request \(taskID.rawValue)")
    let imageCache = self.imageCache
    detailTask = Task { [weak self] in
      let payload = await Task.detached(priority: .userInitiated) {
        Self.detailPayload(history, taskID: taskID, imageCache: imageCache)
      }.value
      guard !Task.isCancelled else { return }
      self?.receiveDetail(
        payload.0, sideload: payload.1,
        taskID: taskID, generation: generation, requestID: requestID
      )
    }
  }

  /// 把一条失败摆到用户面前。复用已有的 alert 通道，不新增一套提示机制。
  func reportFailure(_ message: String) { snapshotEditFailure = message }

  /// 用户校对转写文本后的原地保存：写库走 worker，成功后就地更新详情投影。
  ///
  /// 以前这里在主线程同步写 SQLite，然后把**整条详情**（含全部 snapshot 与
  /// artifact 正文）从库里回读一遍再全树重渲——自动保存每停笔一秒就可能
  /// 触发，是「打字/保存卡顿」的主要来源之一。现在：
  /// - 写库在 worker 串行队列上，主线程不碰 SQLite；
  /// - 成功后只就地补丁当前详情里的那份 snapshot，不回读、不整树刷新；
  /// - 保存任务链式排队，保证连续两次保存不会乱序落库。
  func saveEditedSnapshotText(taskID: TaskID, snapshotID: ContentSnapshotID, bodyText: String) {
    // 进入编辑态那一步已经查过只读，但草稿落库可能晚很多（防抖、切换记录时的
    // 补存），中间资料库可能已经换掉了。写库方法自己带闸才防得住。
    guard let history, !isReadOnly else { return }
    let generation = configurationGeneration
    let updatedAt = nowMilliseconds()
    snapshotSaveTask = Task { [weak self, worker, previous = snapshotSaveTask] in
      await previous?.value
      let result = await worker.updateSnapshotBodyText(
        history,
        taskID: taskID,
        snapshotID: snapshotID,
        bodyText: bodyText,
        updatedAtMilliseconds: updatedAt
      )
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case .success:
        self.snapshotEditFailure = nil
        self.applySnapshotBodyTextLocally(taskID: taskID, snapshotID: snapshotID, bodyText: bodyText)
        // 工作台的修订记录也在 worker 上顺带完成；界面不等它。
        invalidateDistillCache()
        await worker.recordPieceRevisionIfNeeded(
          history, noteTaskID: taskID, bodyText: bodyText, nowMilliseconds: updatedAt
        )
      case .failure:
        self.snapshotEditFailure = "修改没能保存，请稍后重试；一直不行就重新打开汲作。"
      }
    }
  }

  /// 把刚落库的正文改动同步进当前详情投影，不回读数据库。
  /// 字数与指纹按仓库同一算法就地重算，保持投影内部一致。
  private func applySnapshotBodyTextLocally(
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    bodyText: String
  ) {
    guard selectedTaskID == taskID,
          let current = detail, current.task.id == taskID,
          let index = current.snapshots.firstIndex(where: { $0.id == snapshotID })
    else { return }
    let old = current.snapshots[index]
    var snapshots = current.snapshots
    snapshots[index] = ContentSnapshot(
      id: old.id,
      taskID: old.taskID,
      sequence: old.sequence,
      envelopeCreatedAtMilliseconds: old.envelopeCreatedAtMilliseconds,
      capturedAtMilliseconds: old.capturedAtMilliseconds,
      sourceKind: old.sourceKind,
      sourceURL: old.sourceURL,
      title: old.title,
      platform: old.platform,
      captureMethod: old.captureMethod,
      completeness: old.completeness,
      bodyText: bodyText,
      characterCount: bodyText.unicodeScalars.count,
      bodySHA256: SHA256CaptureFingerprinter().bodySHA256(bodyText),
      sourceLabel: old.sourceLabel,
      usedCookie: old.usedCookie
    )
    detail = HistoryDetailProjection(
      task: current.task,
      snapshots: snapshots,
      runs: current.runs,
      tags: current.tags,
      media: current.media,
      hadMediaDescriptor: current.hadMediaDescriptor,
      isFavorite: current.isFavorite
    )
  }

  // MARK: - 合集操作（2026-09-29）
  //
  // 合集 = 一组要放在一起看、有顺序的内容（像歌单）。这里只做手动和导入挂钩；
  // 数据读写全在 `CollectionStoring`，这里负责「点了之后界面怎么跟着变」。

  var selectedCollection: HistoryCollectionSummary? {
    guard let selectedCollectionID else { return nil }
    return collections.first { $0.id == selectedCollectionID }
  }

  var isBrowsingCollection: Bool { selectedCollectionID != nil }

  var canEditCollections: Bool { history != nil && !isReadOnly }

  /// 只有在合集里、没有搜索词、列表已经读出来时才能拖动排序：搜索结果是合集的一部分，
  /// 在一部分里拖动，挪到的位置没法对应回整个合集。
  var canReorderSelectedCollection: Bool {
    selectedCollectionID != nil && canEditCollections
      && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && listState == .loaded
  }

  func reloadCollections() {
    guard let history else { return }
    let generation = configurationGeneration
    collectionsTask?.cancel()
    collectionsTask = Task { [weak self, worker] in
      // 顺带读出每条在哪些合集里：右键的那条常常不是正在读的那条，菜单也要能打勾。
      // 合集是人手建的，条数有限，全读一遍比右键时再去库里查省事，也不会让菜单等。
      let result = await worker.collectionOperation(history) { store -> ([HistoryCollectionSummary], [TaskID: Set<CollectionID>]) in
        let list = try store.collections()
        var membership: [TaskID: Set<CollectionID>] = [:]
        for collection in list {
          for item in try store.collectionItems(id: collection.id) {
            membership[item.taskID, default: []].insert(collection.id)
          }
        }
        return (list, membership)
      }
      guard !Task.isCancelled, let self, generation == self.configurationGeneration else { return }
      guard case let .success((list, membership)) = result else { return }
      if list != self.collections { self.collections = list }
      if membership != self.collectionMembership { self.collectionMembership = membership }
      if let selected = self.selectedCollectionID, !list.contains(where: { $0.id == selected }) {
        // 看着的合集没了（被删、或恢复了一份旧备份）：回到「全部」，不停在一张说不清的空列表上。
        self.selectScope(.all)
      }
      self.refreshSelectedTaskCollections()
    }
  }

  func selectCollection(_ id: CollectionID) {
    isWorkbenchActive = false
    stopRunningBatchJobsForNavigation()
    clearCreatorMode()
    let leavingPlatformGallery = !selectedHosts.isEmpty
    if leavingPlatformGallery {
      abandonPlatformGalleryReadingStash()
    }
    selectedCollectionID = id
    selectedScope = .all
    selectedHosts = []
    selectedTagNormalizedNames = []
    if leavingPlatformGallery {
      discardVisibleList(state: .loading)
    } else {
      // 换合集是换范围：撤下旧选中，新列表到手接住第一条（走查 #9）。
      clearRowsForNavigation(dropsSelection: true)
    }
    reload()
  }

  /// 「待转写」一键转写要排的全部条目。读不出来时返回 nil。
  func loadUntranscribedBacklog() async -> [(taskID: TaskID, name: String)]? {
    guard let history else { return nil }
    return await worker.untranscribedBacklog(history)
  }

  /// 这一批内容全都在里面的合集：「加入合集」菜单给它们打勾、置灰。
  /// 正在读的那条以单独查到的结果为准（刚加完、侧栏还没刷新时也对）。
  func collectionIDs(containingAll taskIDs: [TaskID]) -> Set<CollectionID> {
    guard let first = taskIDs.first else { return [] }
    func members(_ id: TaskID) -> Set<CollectionID> {
      let known = collectionMembership[id] ?? []
      return id == selectedTaskID ? known.union(selectedTaskCollectionIDs) : known
    }
    return taskIDs.dropFirst().reduce(members(first)) { $0.intersection(members($1)) }
  }

  /// 右键菜单要作用的那一批：右键的这条在多选里时是整批，否则只是它自己。
  ///
  /// 顺序：在合集里按列表从上往下（就是合集顺序）；其它列表都是新的在上，而一套教程
  /// 通常是按顺序存的，所以按存入时间先后加，先存的排前面。加完还能拖动调整。
  func collectionTargets(for taskID: TaskID) -> [TaskID] {
    guard selectedTaskIDs.contains(taskID), selectedTaskIDs.count > 1 else { return [taskID] }
    let ordered = orderedSelectedTaskIDs()
    if isBrowsingCollection { return ordered }
    let savedAt = Dictionary(
      rows.map { ($0.taskID, $0.createdAtMilliseconds ?? $0.updatedAtMilliseconds) },
      uniquingKeysWith: { first, _ in first }
    )
    return ordered.enumerated().sorted { lhs, rhs in
      let left = savedAt[lhs.element] ?? .max, right = savedAt[rhs.element] ?? .max
      return left != right ? left < right : lhs.offset < rhs.offset
    }.map(\.element)
  }

  func addToCollection(_ id: CollectionID, taskIDs: [TaskID]) {
    guard let history, canEditCollections, !taskIDs.isEmpty else { return }
    let generation = configurationGeneration
    let name = collections.first { $0.id == id }?.name ?? "合集"
    Task { [weak self, worker] in
      let result = await worker.collectionOperation(history) { try $0.addTasks(taskIDs, toCollection: id) }
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case let .success(added):
        let existing = Set(taskIDs).count - added
        if added == 0 {
          self.showCollectionFeedback(taskIDs.count == 1 ? "已经在「\(name)」里了" : "这些都已经在「\(name)」里了")
        } else if existing > 0 {
          self.showCollectionFeedback("已把 \(added) 条加入「\(name)」，另有 \(existing) 条本来就在")
        } else {
          self.showCollectionFeedback(added == 1 ? "已加入「\(name)」" : "已把 \(added) 条加入「\(name)」")
        }
        self.afterCollectionContentChanged(id)
      case .failure:
        self.showCollectionFeedback("没能加入合集，请稍后重试。")
        self.reloadCollections()
      }
    }
  }

  /// 「从此合集移出」：只在正看着某个合集时出现。内容本身不删。
  func removeFromSelectedCollection(taskIDs: [TaskID]) {
    guard let history, let id = selectedCollectionID, canEditCollections, !taskIDs.isEmpty else { return }
    let generation = configurationGeneration
    let name = selectedCollection?.name ?? "合集"
    let removing = Set(taskIDs)
    // 先从眼前拿掉，库里的结果回来后再按真实数据重读一遍。
    rows.removeAll { removing.contains($0.taskID) }
    if rows.isEmpty { listState = .empty }
    Task { [weak self, worker] in
      let result = await worker.collectionOperation(history) { try $0.removeTasks(taskIDs, fromCollection: id) }
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case let .success(removed):
        self.showCollectionFeedback(removed <= 1 ? "已从「\(name)」移出，内容本身还在" : "已从「\(name)」移出 \(removed) 条，内容本身还在")
      case .failure:
        self.showCollectionFeedback("没能移出，请稍后重试。")
      }
      self.afterCollectionContentChanged(id, preservingSelection: false)
    }
  }

  /// 列表里拖动调整顺序（`onMove` 的两个参数原样传进来）。
  ///
  /// 存的是「挪到谁后面」：列表是分页读的，手里只有前几页，交不出整个合集的顺序。
  func moveCollectionRows(fromOffsets source: IndexSet, toOffset destination: Int) {
    guard let history, let id = selectedCollectionID, canReorderSelectedCollection else { return }
    let valid = source.filter { rows.indices.contains($0) }
    guard !valid.isEmpty else { return }
    let moving = valid.sorted().map { rows[$0] }
    var reordered = rows.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
    let insertion = max(0, min(destination - valid.filter { $0 < destination }.count, reordered.count))
    reordered.insert(contentsOf: moving, at: insertion)
    guard reordered.map(\.taskID) != rows.map(\.taskID) else { return }
    let anchor = insertion == 0 ? nil : reordered[insertion - 1].taskID
    let movingIDs = moving.map(\.taskID)
    rows = reordered
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let result = await worker.collectionOperation(history) {
        try $0.moveTasks(movingIDs, inCollection: id, after: anchor)
      }
      guard let self, generation == self.configurationGeneration else { return }
      if case .failure = result {
        self.showCollectionFeedback("没能保存新的顺序，已恢复原来的顺序。")
        self.reload(preservingCurrentSelection: true, refreshesAggregates: false)
      }
    }
  }

  func requestNewCollection(adding taskIDs: [TaskID] = []) {
    guard canEditCollections else { return }
    collectionNameDraft = ""
    collectionPrompt = .create(adding: taskIDs)
  }

  func requestRenameCollection(_ collection: HistoryCollectionSummary) {
    guard canEditCollections else { return }
    collectionNameDraft = collection.name
    collectionPrompt = .rename(collection)
  }

  func requestDeleteCollection(_ collection: HistoryCollectionSummary) {
    guard canEditCollections else { return }
    collectionPrompt = .delete(collection)
  }

  func cancelCollectionPrompt() {
    collectionPrompt = nil
  }

  func confirmCollectionPrompt() {
    guard let prompt = collectionPrompt else { return }
    collectionPrompt = nil
    guard let history, canEditCollections else { return }
    let generation = configurationGeneration
    switch prompt {
    case let .create(taskIDs):
      guard let name = HistoryCollectionNaming.normalized(collectionNameDraft) else {
        showCollectionFeedback("合集要有个名字。")
        return
      }
      Task { [weak self, worker] in
        let result = await worker.collectionOperation(history) { store -> HistoryCollectionSummary in
          let created = try store.createCollection(name: name)
          guard !taskIDs.isEmpty else { return created }
          try store.addTasks(taskIDs, toCollection: created.id)
          return try store.collection(id: created.id) ?? created
        }
        guard let self, generation == self.configurationGeneration else { return }
        switch result {
        case let .success(created):
          // 先把新合集放进侧栏，不等整张表重读完：否则点了「新建」侧栏要空一拍，像没点上。
          if !self.collections.contains(where: { $0.id == created.id }) { self.collections.append(created) }
          if taskIDs.isEmpty {
            // 从侧栏「＋」新建的：直接进去，空状态会说明怎么往里放东西。
            self.showCollectionFeedback("已新建合集「\(created.name)」")
            self.selectCollection(created.id)
          } else {
            self.showCollectionFeedback(
              created.itemCount <= 1 ? "已新建合集「\(created.name)」并加入" : "已新建合集「\(created.name)」，放进 \(created.itemCount) 条"
            )
          }
          self.reloadCollections()
        case .failure:
          self.showCollectionFeedback("没能新建合集，请稍后重试。")
        }
      }
    case let .rename(collection):
      guard let name = HistoryCollectionNaming.normalized(collectionNameDraft) else {
        showCollectionFeedback("合集要有个名字。")
        return
      }
      guard name != collection.name else { return }
      Task { [weak self, worker] in
        let result = await worker.collectionOperation(history) { try $0.renameCollection(id: collection.id, to: name) }
        guard let self, generation == self.configurationGeneration else { return }
        if case .failure = result { self.showCollectionFeedback("没能改名，请稍后重试。") }
        self.reloadCollections()
      }
    case let .delete(collection):
      Task { [weak self, worker] in
        let result = await worker.collectionOperation(history) { store -> Bool in
          do { try store.deleteCollection(id: collection.id); return true }
          catch RepositoryFailure.notFound { return true }
        }
        guard let self, generation == self.configurationGeneration else { return }
        switch result {
        case .success:
          self.collections.removeAll { $0.id == collection.id }
          self.showCollectionFeedback("已删除合集「\(collection.name)」，里面的内容都还在")
          if self.selectedCollectionID == collection.id { self.selectScope(.all) }
        case .failure:
          self.showCollectionFeedback("没能删除合集，请稍后重试。")
        }
        self.reloadCollections()
      }
    }
  }

  /// 总控集成入口：导入流程导入完一个文件夹时调用。
  ///
  /// 同一个文件夹路径再次导入时更新同一个合集（已有顺序不动，新条目追加在后）；
  /// 否则新建。不跳转、不抢当前阅读焦点。
  func handleImportedFolder(folderName: String, folderURL: URL, orderedTaskIDs: [TaskID]) {
    Task { [weak self] in
      await self?.applyImportedFolder(folderName: folderName, folderURL: folderURL, orderedTaskIDs: orderedTaskIDs)
    }
  }

  /// `handleImportedFolder` 的可等待版本，测试和需要结果的调用方用它。
  @discardableResult
  func applyImportedFolder(folderName: String, folderURL: URL, orderedTaskIDs: [TaskID]) async -> HistoryCollectionSummary? {
    guard let history, canEditCollections else { return nil }
    let generation = configurationGeneration
    let path = HistoryCollectionNaming.folderKey(folderURL)
    let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = trimmed.isEmpty ? folderURL.lastPathComponent : trimmed
    let result = await worker.collectionOperation(history) {
      try $0.createOrUpdateImportedFolderCollection(name: name, folderPath: path, orderedTaskIDs: orderedTaskIDs)
    }
    guard generation == configurationGeneration, case let .success(summary?) = result else { return nil }
    afterCollectionContentChanged(summary.id)
    return summary
  }

  /// 合集内容变了之后：刷新侧栏条数、当前这条的「所在合集」，正在看这个合集时重读列表。
  private func afterCollectionContentChanged(_ id: CollectionID, preservingSelection: Bool = true) {
    reloadCollections()
    if selectedCollectionID == id {
      reload(preservingCurrentSelection: preservingSelection, refreshesAggregates: false)
    }
  }

  private func refreshSelectedTaskCollections() {
    selectedTaskCollectionsTask?.cancel()
    guard let history, let taskID = selectedTaskID, !collections.isEmpty else {
      if !selectedTaskCollectionIDs.isEmpty { selectedTaskCollectionIDs = [] }
      return
    }
    selectedTaskCollectionsTask = Task { [weak self, worker] in
      let result = await worker.collectionOperation(history) { try $0.collections(containing: taskID) }
      guard !Task.isCancelled, let self, self.selectedTaskID == taskID, case let .success(list) = result else { return }
      let ids = Set(list.map(\.id))
      if ids != self.selectedTaskCollectionIDs { self.selectedTaskCollectionIDs = ids }
    }
  }

  private func showCollectionFeedback(_ text: String, symbol: String = CollectionIcon.collection, undoRestoring: Set<TaskID>? = nil) {
    collectionFeedbackTask?.cancel()
    collectionFeedback = text
    collectionFeedbackSymbol = symbol
    feedbackUndoTaskIDs = undoRestoring
    // 带「撤销」的多停一会儿，给人反应的时间。
    let duration = undoRestoring == nil ? 2_200 : 6_000
    collectionFeedbackTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(duration))
      guard !Task.isCancelled else { return }
      self?.collectionFeedback = nil
      self?.feedbackUndoTaskIDs = nil
    }
  }

  var canUndoFeedback: Bool { canUndoFeedbackObserved }

  /// 底部提示里的「撤销」：把刚移到回收站的那几条放回来。
  func undoFeedbackAction() {
    guard let ids = feedbackUndoTaskIDs, !ids.isEmpty else { return }
    collectionFeedbackTask?.cancel()
    collectionFeedback = nil
    feedbackUndoTaskIDs = nil
    guard let history, !isReadOnly else { return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let result = await worker.restoreFromTrash(history, taskIDs: ids)
      guard let self, generation == self.configurationGeneration else { return }
      if case let .failure(code) = result {
        self.deleteErrorCode = code; self.isDeleteFailurePresented = true
        return
      }
      self.reloadNavigationCounts()
      self.reloadAvailableTags()
      if let first = ids.first { self.reveal(taskID: first) } else { self.reload() }
    }
  }

  // MARK: - 工作台操作

  func enterWorkbench() {
    isWorkbenchActive = true
    clearCreatorMode(clearsRows: false)
    reloadPieces()
    reloadTopicCandidates()
    reloadWritingMethods()
    reloadHitPredictions()
  }

  func leaveWorkbench() {
    isWorkbenchActive = false
    selectedPieceID = nil
  }

  func reloadPieces() {
    guard let history else { return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let result = await worker.pieces(history)
      guard let self, generation == self.configurationGeneration else { return }
      switch result {
      case let .success(pieces):
        self.pieces = pieces
        self.workbenchFailure = nil
        // 选中的那件被删了就退回列表，而不是停在一个空详情上。
        if let id = self.selectedPieceID, !pieces.contains(where: { $0.id == id }) {
          self.selectedPieceID = nil
        }
      case .failure:
        self.workbenchFailure = "工作台没能读出来，请稍后重试；一直不行就重新打开汲作。"
      }
    }
  }

  private func reloadSelectedPiece() {
    guard let history, let id = selectedPieceID else {
      selectedPiece = nil
      pieceMaterials = []
      return
    }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let loaded = await worker.selectedPiece(history, id: id)
      // 读回来时选中项可能已经换了，旧结果直接丢掉。
      guard let self, generation == self.configurationGeneration,
            self.selectedPieceID == id else { return }
      self.selectedPiece = loaded.piece
      self.pieceMaterials = loaded.materials
    }
  }

  /// 记一个新灵感。
  ///
  /// 正文笔记先建好再登记创作——从第一秒起就有地方可写，
  /// 而不是「先建个壳，等你进去了才发现还要再点一次新建」。
  func registerPiece(spark: String, noteTaskID: TaskID) {
    guard let history else { return }
    let trimmed = spark.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let id = PieceID()
    do {
      try history.createPiece(
        id: id, spark: trimmed, noteTaskID: noteTaskID, createdAtMilliseconds: nowMilliseconds()
      )
      isWorkbenchActive = true
      reloadPieces()
      selectedPieceID = id
      workbenchFailure = nil
    } catch {
      workbenchFailure = "无法新建创作，请稍后重试。"
    }
  }

  // MARK: - 爆款实验室

  private(set) var hitPredictions: [HitPrediction] = []

  var hitCalibration: HitCalibration { .init(predictions: hitPredictions) }

  func reloadHitPredictions() {
    guard let history else { hitPredictions = []; return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let predictions = await worker.hitPredictions(history)
      guard let self, generation == self.configurationGeneration else { return }
      self.hitPredictions = predictions
    }
  }

  func hitPrediction(of pieceID: PieceID) -> HitPrediction? {
    hitPredictions.first { $0.pieceID == pieceID }
  }

  /// 记一次预测。
  ///
  /// 只在发布前记,而且一件创作只能记一次。允许重来就等于允许看到结果
  /// 再补一条,「盲」就没了——而整个校准循环靠的就是这个「盲」。
  func recordHitPrediction(
    pieceID: PieceID, predicted: HitPrediction.Tier, reasoning: String
  ) {
    guard let history, hitPrediction(of: pieceID) == nil else { return }
    do {
      try history.insertHitPrediction(.init(
        pieceID: pieceID, predicted: predicted,
        reasoning: reasoning.trimmingCharacters(in: .whitespacesAndNewlines),
        predictedAtMilliseconds: nowMilliseconds()
      ))
      reloadHitPredictions()
      workbenchFailure = nil
    } catch {
      workbenchFailure = "预测没能存下来，请稍后重试。"
    }
  }

  /// 录入真实结果。预测本身不动。
  func settleHitPrediction(id: UUID, actual: HitPrediction.Tier, review: String) {
    guard let history else { return }
    do {
      try history.settleHitPrediction(
        id: id, actual: actual,
        review: review.trimmingCharacters(in: .whitespacesAndNewlines),
        settledAtMilliseconds: nowMilliseconds()
      )
      reloadHitPredictions()
      workbenchFailure = nil
    } catch {
      workbenchFailure = "结果没能存下来，请稍后重试。"
    }
  }

  // MARK: - 方法库

  /// 启用的方法,直接可以塞进提示词。
  var enabledMethodBodies: [String] {
    writingMethods.filter(\.isEnabled).map(\.body)
  }

  func reloadWritingMethods() {
    guard let history else { writingMethods = []; return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let methods = await worker.writingMethods(history)
      guard let self, generation == self.configurationGeneration else { return }
      self.writingMethods = methods
    }
  }

  /// 加一条方法。过不了入库自检就返回拒绝理由,不写库。
  ///
  /// 这道门是整个方法库有没有用的分界:放进去一条「要写得有深度」,
  /// 它会进每一次起草的提示词,而模型对这句话的唯一反应是把形容词加密。
  @discardableResult
  func addWritingMethod(
    _ body: String, origin: WritingMethod.Origin = .handwritten
  ) -> MethodAdmission.Rejection? {
    guard let history else { return nil }
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if let rejection = MethodAdmission.check(trimmed, against: writingMethods) {
      return rejection
    }
    do {
      try history.insertWritingMethod(.init(
        body: trimmed, origin: origin, createdAtMilliseconds: nowMilliseconds()
      ))
      reloadWritingMethods()
      workbenchFailure = nil
    } catch {
      workbenchFailure = "方法没能存下来，请稍后重试。"
    }
    return nil
  }

  /// 正在从修改里提炼方法。
  private(set) var isDistilling = false
  /// 提炼出来、等你点头的候选。
  ///
  /// 不直接入库:提炼是模型给的,而方法会进每一次起草。让它自己
  /// 往库里写,等于把「什么算我的写法」这件事也交出去了。
  var distilledCandidates: [String] = []

  func distillUnavailableReason() -> String? {
    if history == nil { return "资料库还在打开。" }
    if isReadOnly { return "这份历史当前只能浏览。" }
    if draftAgent == nil { return "需要先安装 Claude Code。" }
    if isDistilling { return "正在提炼…" }
    // 方法库视图每次重绘都问这个值；查一次库返回全部起草/修订全文太重，
    // 按写作事件代次缓存，有新修订才重查。
    let usable: Int
    if let cached = distillUsablePairsCache, cached.generation == distillCacheGeneration {
      usable = cached.count
    } else {
      let pairs = (try? history?.draftRevisionPairs()) ?? []
      usable = pairs.filter { !$0.isNearlyUntouched }.count
      distillUsablePairsCache = (distillCacheGeneration, usable)
    }
    if usable < DistillPrompt.minimumPairs {
      // 说清还差多少。「数据不够」这种提示会让用户以为功能坏了。
      return "还需要 \(DistillPrompt.minimumPairs - usable) 篇改过的稿子。"
    }
    return nil
  }

  var canDistill: Bool { distillUnavailableReason() == nil }
  @ObservationIgnored private var distillUsablePairsCache: (generation: Int, count: Int)?
  @ObservationIgnored private var distillCacheGeneration = 0
  private func invalidateDistillCache() { distillCacheGeneration &+= 1 }

  /// 从「AI 写成这样、我改成了那样」里提炼方法。
  ///
  /// 几乎没改的那些排除在外:它们说明 AI 那版就是你要的,
  /// 里面看不出任何分歧,混进去只会稀释真正有信号的对照。
  func distillMethods() {
    guard let history, let agent = draftAgent, canDistill else { return }

    let workingDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("jizuo-agent", isDirectory: true)

    isDistilling = true
    workbenchFailure = nil

    Task { [weak self, worker] in
      // 修订配对从 worker 串行读回，主线程不碰 SQLite。canDistill 刚确认过
      // 数量够，这里的 guard 只是兜住读取和点击之间的并发变化。
      let pairs = await worker.draftRevisionPairs(history)
        .filter { !$0.isNearlyUntouched }
        .prefix(8)
        .map { DistillPrompt.Pair(generated: $0.generated, revised: $0.revised) }
      guard pairs.count >= DistillPrompt.minimumPairs else {
        self?.isDistilling = false
        return
      }
      let prompt = DistillPrompt.build(
        pairs: Array(pairs), existing: self?.writingMethods.map(\.body) ?? []
      )
      do {
        let text = try await agent.run(
          .init(prompt: prompt, workingDirectory: workingDirectory)
        ) { _ in }
        await MainActor.run {
          guard let self else { return }
          self.isDistilling = false
          // 过一遍入库自检再摆到用户面前。模型很会写「要更简洁」,
          // 而那种东西连让用户看一眼都是浪费。
          let candidates = DistillPrompt.parse(text)
            .filter { MethodAdmission.isAdmissible($0, against: self.writingMethods) }
          self.distilledCandidates = candidates
          if candidates.isEmpty {
            self.workbenchFailure = "这次没看出反复出现的差异。等再改几篇稿子试试。"
          }
        }
      } catch {
        await MainActor.run {
          guard let self else { return }
          self.isDistilling = false
          self.workbenchFailure = Self.draftFailureMessage(error)
        }
      }
    }
  }

  /// 收下一条提炼出来的方法。
  func acceptDistilled(_ body: String) {
    addWritingMethod(body, origin: .distilled)
    distilledCandidates.removeAll { $0 == body }
  }

  func dismissDistilled(_ body: String) {
    distilledCandidates.removeAll { $0 == body }
  }

  func setWritingMethodEnabled(_ isEnabled: Bool, for id: UUID) {
    guard let history else { return }
    // 停用不是删除——试过、发现不合适的方法本身也是信息。
    //
    // 开关是用户点出来的，写库失败必须说话：原来是 `try?`，界面上的开关
    // 已经翻过去了，下次打开 App 又翻回来，看着像 App 自己在乱改。
    do {
      try history.setWritingMethodEnabled(isEnabled, for: id)
    } catch {
      workbenchFailure = "这条方法的启用状态没能存到本机，方法本身还在。请检查存储后重新点一次开关。"
    }
    reloadWritingMethods()
  }

  func deleteWritingMethod(id: UUID) {
    guard let history else { return }
    do {
      try history.deleteWritingMethod(id: id)
    } catch {
      workbenchFailure = "这条方法没能删除，它仍然保存在本机。请检查存储后重试。"
    }
    reloadWritingMethods()
  }

  // MARK: - 每日选题板

  func reloadTopicCandidates() {
    guard let history else { topicCandidates = []; return }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let candidates = await worker.recentTopicCandidates(history)
      guard let self, generation == self.configurationGeneration else { return }
      self.topicCandidates = candidates
    }
  }

  /// 到点了就自动出一次。
  ///
  /// 「定时」在这里的含义很有限:App 开着的时候，到点了跑一次。不装后台
  /// 守护、不注册 launchd——那要处理权限、卸载残留、App 没在跑时结果往哪放，
  /// 是另一个量级的东西。而这个功能的价值是「早上打开就已经有了」，
  /// App 开着跑就能做到。
  ///
  /// 调用点是「进入工作台」而不是定时器:用户没在看的时候跑完，产出也
  /// 只是躺在那——他下次进来照样是「打开就有」。
  ///
  /// - Parameter onGenerated: 候选真的落库之后才调用。记账要挂在这里而不是
  ///   「已发起」上:模型没跑起来也把今天记成跑过，用户白等一天，
  ///   而他根本不知道今天这次已经被消耗掉了。
  /// - Returns: 有没有发起这一次。只表示「开始跑了」，不表示出了选题。
  @discardableResult
  func runScheduledTopicsIfDue(
    schedule: TopicSchedule,
    lastRun: Date?,
    recipe: TopicRecipe = .default,
    voice: String? = nil,
    now: Date = Date(),
    onGenerated: (() -> Void)? = nil
  ) -> Bool {
    guard schedule.shouldRun(now: now, lastRun: lastRun), canGenerateTopics else { return false }
    generateTopics(recipe: recipe, voice: voice, onGenerated: onGenerated)
    return true
  }

  func topicUnavailableReason() -> String? {
    if history == nil { return "资料库还在打开。" }
    if isReadOnly { return "这份历史当前只能浏览。" }
    if draftAgent == nil { return "需要先安装 Claude Code。" }
    if isGeneratingTopics { return "正在出选题…" }
    if isDryRunningTopics { return "正在试跑…" }
    if draftingPieceID != nil { return "正在生成，等这一次结束。" }
    return nil
  }

  var canGenerateTopics: Bool { topicUnavailableReason() == nil }

  /// 出今天的选题。
  ///
  /// 素材由取数层给,提示词只负责加工。生成失败或一条都没解析出来时
  /// 都要说清楚——用户看到空白选题板时,「没素材」「模型没跑起来」
  /// 「跑了但格式没对上」是三件要采取不同行动的事。
  func generateTopics(
    recipe: TopicRecipe = .default,
    voice: String? = nil,
    onGenerated: (() -> Void)? = nil
  ) {
    guard let history, let agent = draftAgent, canGenerateTopics else { return }
    let now = nowMilliseconds()

    isGeneratingTopics = true
    workbenchFailure = nil

    Task { [weak self, worker] in
      // 召回和逐条正文都在 worker 里一次取齐，主线程不再往返 N 次。
      let batch = await worker.collectTopicMaterials(history, lanes: recipe.recall.lanes, now: now)
      guard let prompt = self?.topicPrompt(accepting: batch, recipe: recipe, voice: voice) else {
        self?.isGeneratingTopics = false
        return
      }
      do {
        let text = try await agent.run(
          .init(prompt: prompt, workingDirectory: Self.agentWorkingDirectory)
        ) { _ in }
        await MainActor.run {
          guard let self else { return }
          self.applyTopics(
            text, materialTaskIDs: batch.taskIDs, generatedAt: now, onGenerated: onGenerated
          )
          self.isGeneratingTopics = false
        }
      } catch {
        await MainActor.run {
          guard let self else { return }
          self.isGeneratingTopics = false
          self.workbenchFailure = Self.draftFailureMessage(error)
        }
      }
    }
  }

  /// 按配方跑一次,但**不落库**。
  ///
  /// 改提示词最要命的失败方式是格式改坏:表现是「今天没出选题」,
  /// 而用户不会知道是自己那一行改动导致解析全丢。所以编辑器旁边必须有
  /// 一个能当场看见「解析出几条」的按钮——它花的额度和真跑一次一样,
  /// 但那点额度换的是「改坏了立刻知道」。
  func dryRunTopics(recipe: TopicRecipe, voice: String? = nil) {
    guard let history, let agent = draftAgent, canGenerateTopics else { return }
    let now = nowMilliseconds()
    topicDryRunResult = nil

    isDryRunningTopics = true
    workbenchFailure = nil

    Task { [weak self, worker] in
      let batch = await worker.collectTopicMaterials(history, lanes: recipe.recall.lanes, now: now)
      guard let prompt = self?.topicPrompt(accepting: batch, recipe: recipe, voice: voice) else {
        self?.isDryRunningTopics = false
        return
      }
      do {
        let text = try await agent.run(
          .init(prompt: prompt, workingDirectory: Self.agentWorkingDirectory)
        ) { _ in }
        await MainActor.run {
          guard let self else { return }
          self.isDryRunningTopics = false
          let parsed = TopicPrompt.parse(text)
          self.topicDryRunResult = parsed.isEmpty
            ? "解析出 0 条——产出没对上格式。检查「输出格式」那一段还在不在。"
            : "解析出 \(parsed.count) 条"
              + (parsed.contains(where: \.isOutOfBounds) ? "，含越界" : "，没有越界")
              + "。第一条：\(parsed[0].title)"
        }
      } catch {
        await MainActor.run {
          guard let self else { return }
          self.isDryRunningTopics = false
          self.workbenchFailure = Self.draftFailureMessage(error)
        }
      }
    }
  }

  private static var agentWorkingDirectory: URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("jizuo-agent", isDirectory: true)
  }

  /// 素材够不够、不够时该说什么，留在 MainActor 判断：失败文案要立刻落进
  /// `workbenchFailure`。素材本体的读取在 worker 的 `collectTopicMaterials`。
  private func topicPrompt(
    accepting batch: (materials: [TopicPrompt.Material], taskIDs: [TaskID]),
    recipe: TopicRecipe,
    voice: String?
  ) -> String? {
    guard batch.materials.count >= 2 else {
      // 一条选题至少要让两份素材发生关系,一份素材出不了选题。
      // 配方能把窗口收得很窄,所以这句话要指得出是哪里卡住的。
      workbenchFailure = recipe == .default
        ? "素材还不够。攒够两份以上再来出选题。"
        : "按当前配方只取到 \(batch.materials.count) 份素材。把天数或条数放宽一点。"
      return nil
    }
    return buildTopicPrompt(recipe: recipe, materials: batch.materials, voice: voice)
  }

  private func buildTopicPrompt(
    recipe: TopicRecipe, materials: [TopicPrompt.Material], voice: String?
  ) -> String {
    TopicPrompt.build(
      materials: materials,
      count: recipe.count,
      recentTopics: topicCandidates.prefix(20).map(\.title),
      voice: voice,
      boundaryCount: recipe.boundaryCount,
      excerptLimit: recipe.excerptLimit,
      template: recipe.effectiveTemplate
    )
  }

  private func applyTopics(
    _ text: String,
    materialTaskIDs: [TaskID],
    generatedAt: Int64,
    onGenerated: (() -> Void)? = nil
  ) {
    guard let history else { return }
    let parsed = TopicPrompt.parse(text)
    guard !parsed.isEmpty else {
      // 跑起来了但一条都没解析出来。这和「没跑起来」是两回事,
      // 说错了用户会去重装 Claude Code,而真正该做的是再跑一次。
      workbenchFailure = "这次的产出没对上格式，一条都没收下。再跑一次试试。"
      return
    }
    let day = TopicCandidate.dayStart(of: Date(timeIntervalSince1970: Double(generatedAt) / 1000))
    let candidates = parsed.enumerated().map { offset, item in
      TopicCandidate(
        dayStartMilliseconds: day,
        title: item.title,
        summary: item.summary,
        // 模型给的是素材编号,要换回真正的 id。编号越界就丢掉那一个,
        // 不丢整条候选——标题和摘要本身仍然有用。
        materialTaskIDs: item.materialIndexes.compactMap { index in
          index >= 1 && index <= materialTaskIDs.count ? materialTaskIDs[index - 1] : nil
        },
        isOutOfBounds: item.isOutOfBounds,
        createdAtMilliseconds: generatedAt + Int64(offset)
      )
    }
    do {
      try history.insertTopicCandidates(candidates)
      reloadTopicCandidates()
      // 落库成功才算今天这一次跑过了。
      onGenerated?()
    } catch {
      workbenchFailure = "选题没能存下来，请稍后重试。"
    }
  }

  func declineTopic(_ id: UUID) {
    guard let history else { return }
    // 划掉的不删——「这类角度他从来不选」只能从被否决的东西里得出来。
    do {
      try history.setTopicVerdict(.declined, for: id)
    } catch {
      workbenchFailure = "这条选题没能划掉，它还留在选题板上。请检查存储后重试。"
    }
    reloadTopicCandidates()
  }

  /// 选中一条候选,把它开成一件创作。
  ///
  /// 候选带来的素材直接挂上去:用户选它就是因为那几份素材的组合,
  /// 让他进去再手动找一遍,等于把他刚做完的判断扔掉重来。
  func takeTopic(_ candidate: TopicCandidate, noteTaskID: TaskID) {
    guard let history else { return }
    let id = PieceID()
    let now = nowMilliseconds()
    do {
      try history.createPiece(
        id: id, spark: candidate.title, noteTaskID: noteTaskID, createdAtMilliseconds: now
      )
      for taskID in candidate.materialTaskIDs {
        try? history.addMaterial(taskID: taskID, to: id, addedAtMilliseconds: now)
      }
      // 创作已经建好了，标记「已采用」失败不该把人挡在外面——但也不能不说：
      // 不标记的话这条选题下次刷新还会再冒出来，看着像点了没反应。
      var verdictFailure: String?
      do {
        try history.setTopicVerdict(.taken, for: candidate.id)
      } catch {
        verdictFailure = "创作已经建好了，这条选题没能标成「已采用」，它下次还会出现在选题板上。直接划掉它即可。"
      }
      reloadTopicCandidates()
      isWorkbenchActive = true
      reloadPieces()
      selectedPieceID = id
      workbenchFailure = verdictFailure
    } catch {
      workbenchFailure = "没能从这条选题开始，选题板和已有的创作都没有变化。请检查存储后重试。"
    }
  }

  /// 按 id 取一条记录的详情投影。
  ///
  /// 工作台要对**素材**跑总结,而素材不是当前选中的那条,拿不到 `detail`。
  func detailProjection(for taskID: TaskID) -> HistoryDetailProjection? {
    guard let history else { return nil }
    return try? history.detail(taskID: taskID)
  }

  /// 起草可用吗?不可用时返回原因。
  func draftUnavailableReason(for id: PieceID) -> String? {
    guard history != nil else { return "请先选中这件创作" }
    if isReadOnly { return "这份历史当前只能浏览" }
    guard draftAgent != nil else { return "需要先安装 Claude Code" }
    if draftingPieceID != nil { return "正在起草…" }
    return nil
  }

  func canDraft(for id: PieceID) -> Bool { draftUnavailableReason(for: id) == nil }

  /// 「把这几份素材变成一篇初稿」。
  ///
  /// 这是工作台里第一个真正的 Agent 动作。产出直接写进稿件正文——
  /// 不另存一份「AI 版本」再让人手动搬,那会立刻变成两份要对齐的东西。
  func draftFromMaterials(pieceID: PieceID, voice: String? = nil) {
    guard let history, let agent = draftAgent, canDraft(for: pieceID) else { return }

    // 先占住起草位：素材在 worker 上读的这段时间里，不能再放进第二次起草
    // （canDraft 靠 draftingPieceID 挡重入）。随后 runIntoDraft 会重设同一批状态。
    draftingPieceID = pieceID
    draftingText = ""
    workbenchFailure = nil

    Task { [weak self, worker] in
      // 创作本体和素材循环读全部在 worker 内完成，一次往返取齐。
      guard let inputs = await worker.draftInputs(history, pieceID: pieceID) else {
        self?.draftingPieceID = nil
        return
      }
      guard let self else { return }
      // 等素材的这段时间里可能已经点了「停止」（cancelDrafting 清掉占位），
      // 那就不再启动。
      guard self.draftingPieceID == pieceID else { return }
      let prompt = DraftPrompt.build(
        spark: inputs.piece.spark, materials: inputs.materials,
        voice: voice, methods: self.enabledMethodBodies
      )
      // 工作目录锁在专用沙箱里:即便工具已经禁掉,进程的 cwd 仍是它能看到的世界。
      let workingDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("jizuo-agent", isDirectory: true)

      self.runIntoDraft(prompt: prompt, agent: agent, piece: inputs.piece, workingDirectory: workingDirectory)
    }
  }

  /// 第二块画板:照我的表达方式把这稿子重写一遍。
  ///
  /// 和起草共用同一条执行通道,也共用同一份表达方式设置——方案里那句
  /// 「每块画板都吃这份设置,改一次后面所有产出跟着变」说的就是这个。
  ///
  /// 产物同样记成 `drafted`:对判断沉淀来说,「AI 给了一版、我又改了」
  /// 这件事的性质不因它是起草还是改写而不同。
  func rewriteDraft(
    pieceID: PieceID,
    voice: String? = nil,
    intensity: RewritePrompt.Intensity = .polish
  ) {
    guard let history, let agent = draftAgent, canRewrite(for: pieceID),
          let piece = try? history.piece(id: pieceID),
          let detail = try? history.detail(taskID: piece.noteTaskID),
          let snapshot = detail.snapshots.last else { return }

    let body = MarkdownNoteFrontmatter.parse(snapshot.bodyText).body
    let prompt = RewritePrompt.build(
      body: body, voice: voice, methods: enabledMethodBodies, intensity: intensity
    )
    let workingDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("jizuo-agent", isDirectory: true)
    runIntoDraft(prompt: prompt, agent: agent, piece: piece, workingDirectory: workingDirectory)
  }

  /// 稿子空的时候没什么可改写的。
  func canRewrite(for pieceID: PieceID) -> Bool {
    guard draftingPieceID == nil, draftAgent != nil,
          let piece = pieces.first(where: { $0.id == pieceID })
    else { return false }
    return piece.bodyLength > 0
  }

  func rewriteUnavailableReason(for pieceID: PieceID) -> String? {
    if draftAgent == nil { return "还没接上 Claude Code。" }
    if draftingPieceID != nil { return "正在生成，等这一次结束。" }
    if let piece = pieces.first(where: { $0.id == pieceID }), piece.bodyLength == 0 {
      return "稿子还是空的，先写点东西或者起草一版。"
    }
    return nil
  }

  /// 「跑一次 Agent,把产物写进稿子」——两块画板共用。
  ///
  /// 抽出来不是为了少写几行,而是为了让流式缓冲、状态清理和失败归类
  /// 只有一份实现:这三件事里任何一件在某块画板上漏掉,表现都是
  /// 「界面卡在正在生成」,而那种 bug 从代码上看不出来。
  private func runIntoDraft(
    prompt: String,
    agent: ClaudeCLIAgent,
    piece: PieceSummary,
    workingDirectory: URL
  ) {
    draftingPieceID = piece.id
    draftingText = ""
    workbenchFailure = nil

    Task { [weak self] in
      do {
        // 流式片段先落进一个线程安全的收集器,再由主线程定期取——
        // 直接在回调里碰 self 会踩并发检查,而回调是从子进程读取线程来的。
        let stream = DraftStreamBuffer()
        // 250ms 一拍、内容没变不发布：draftingText 是 @Published，每发一次
        // 整个窗口树重求值一次。最终全文不依赖 ticker——agent.run 返回后
        // applyDraft 拿到的是完整产出，末段不会因合批而丢。
        let ticker = Task { @MainActor [weak self] in
          var lastPublished = ""
          while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, self.draftingPieceID != nil else { return }
            let text = await stream.text
            if text != lastPublished {
              lastPublished = text
              self.draftingText = text
            }
          }
        }
        defer { ticker.cancel() }

        let text = try await agent.run(
          .init(prompt: prompt, workingDirectory: workingDirectory)
        ) { progress in
          if case let .text(chunk) = progress {
            Task { await stream.append(chunk) }
          }
        }
        await MainActor.run {
          guard let self else { return }
          self.applyDraft(text, to: piece)
          self.draftingPieceID = nil
          self.draftingText = ""
        }
      } catch {
        await MainActor.run {
          guard let self else { return }
          self.draftingPieceID = nil
          self.draftingText = ""
          self.workbenchFailure = Self.draftFailureMessage(error)
        }
      }
    }
  }

  /// 把产出写进稿件正文。
  private func applyDraft(_ text: String, to piece: PieceSummary) {
    guard let history,
          let detail = try? history.detail(taskID: piece.noteTaskID),
          let snapshot = detail.snapshots.last else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      workbenchFailure = "没有产出内容,稿子没有改动。"
      return
    }
    // AI 写好的稿子只有落库才算数。原来是 `try?`：写失败时界面照常刷新，
    // 用户以为稿子已经改好，关掉再打开才发现是旧的那版，而产出已经没了。
    do {
      try history.updateSnapshotBodyText(
        taskID: piece.noteTaskID, snapshotID: snapshot.id,
        bodyText: trimmed, updatedAtMilliseconds: nowMilliseconds()
      )
    } catch {
      workbenchFailure = "这一版稿子没能写回本机，原来的稿子没有被改动。请检查存储后重新跑一次。"
      return
    }
    // 记下 AI 写的这一版。它单独看没什么用,但和你随后改成的那版配对之后,
    // 差异就是「你和它的分歧」——那是让 skill 变得像你的唯一原料。
    invalidateDistillCache(); try? history.recordPieceEvent(.init(
      pieceID: piece.id, kind: .drafted, detail: trimmed,
      createdAtMilliseconds: nowMilliseconds()
    ))
    reloadPieces()
    if selectedPieceID == piece.id { reloadSelectedPiece() }
  }

  private static func draftFailureMessage(_ error: Error) -> String {
    guard let failure = error as? ClaudeCLIAgent.Failure else {
      return "起草失败,稿子没有改动。"
    }
    switch failure {
    case .notInstalled:
      return "没有找到 Claude Code。装好之后再试一次。安装说明：https://code.claude.com/docs/en/setup"
    case .notLoggedIn:
      return "Claude Code 还没登录。在终端跑一次 claude 完成登录。"
    case let .rateLimited(resetsAt):
      // 这是订阅额度,不是程序坏了——说清楚,否则用户会以为是 bug。
      let when = resetsAt.map {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return ",\($0 > Date() ? f.string(from: $0) + " 后恢复" : "稍后恢复")"
      } ?? ""
      return "订阅额度暂时用完了\(when)。这不是程序出错。"
    case .cancelled:
      return "已停止。"
    case let .failed(message):
      return "起草失败:\(message)"
    }
  }

  func cancelDrafting() {
    guard let agent = draftAgent else { return }
    Task { await agent.cancel() }
    draftingPieceID = nil
    draftingText = ""
  }

  /// 「这篇成了」——稿件转成作品,离开工作台进入输出。
  func finishPiece(id: PieceID) {
    guard let history else { return }
    do {
      _ = try history.finishPiece(id: id, finishedAtMilliseconds: nowMilliseconds())
      invalidateDistillCache(); try? history.recordPieceEvent(.init(
        pieceID: id, kind: .finished, detail: "", createdAtMilliseconds: nowMilliseconds()
      ))
      reloadPieces()
      if selectedPieceID == id { reloadSelectedPiece() }
      reloadNavigationCounts()
    } catch {
      workbenchFailure = "无法标记完成，请稍后重试。"
    }
  }

  /// 手动改阶段。传 nil 回到自动推断。
  func setStage(_ stage: PieceStage?, for id: PieceID) {
    guard let history else { return }
    do {
      try history.setPieceStage(stage, for: id, updatedAtMilliseconds: nowMilliseconds())
      invalidateDistillCache(); try? history.recordPieceEvent(.init(
        pieceID: id, kind: .staged, detail: stage?.rawValue ?? "auto",
        createdAtMilliseconds: nowMilliseconds()
      ))
      reloadPieces()
      if selectedPieceID == id { reloadSelectedPiece() }
    } catch {
      workbenchFailure = "无法更新阶段，请稍后重试。"
    }
  }

  func addMaterial(taskID: TaskID, to pieceID: PieceID) {
    guard let history else { return }
    let generation = configurationGeneration
    let now = nowMilliseconds()
    Task { [weak self, worker] in
      // 挂素材、取标题、记事件整套在 worker 上做完；主线程只收结果。
      let succeeded = await worker.addPieceMaterial(
        history, taskID: taskID, pieceID: pieceID, nowMilliseconds: now
      )
      guard let self, generation == self.configurationGeneration else { return }
      if succeeded {
        self.reloadPieces()
        if self.selectedPieceID == pieceID { self.reloadSelectedPiece() }
      } else {
        self.workbenchFailure = "无法加入素材，请稍后重试。"
      }
    }
  }

  func removeMaterial(taskID: TaskID, from pieceID: PieceID) {
    guard let history else { return }
    try? history.removeMaterial(taskID: taskID, from: pieceID)
    reloadPieces()
    if selectedPieceID == pieceID { reloadSelectedPiece() }
  }

  /// 删掉一件创作。正文笔记留着——「不做这篇了」不等于「把稿子扔了」。
  func deletePiece(id: PieceID) {
    guard let history else { return }
    do {
      try history.deletePiece(id: id)
      if selectedPieceID == id { selectedPieceID = nil }
      reloadPieces()
    } catch {
      workbenchFailure = "无法删除，请稍后重试。"
    }
  }

  func dismissWorkbenchFailure() { workbenchFailure = nil }

  /// 点了 `[[某条笔记]]`。
  ///
  /// 目标不存在时不静默——链接指不到东西是写笔记时的常态（先写下想法，那条
  /// 笔记还没建），但用户点下去必须知道发生了什么，而不是以为程序卡了。
  func followWikiLink(toTitle title: String) {
    guard let history else { return }
    do {
      guard let target = try history.noteID(matchingTitle: title) else {
        snapshotEditFailure = "还没有叫「\(title)」的笔记。"
        return
      }
      // 先切到笔记再选中：目标不在当前列表里时，选中会被列表刷新清掉。
      showNotes()
      reveal(taskID: target)
    } catch {
      snapshotEditFailure = "无法打开链接的笔记，请稍后重试。"
    }
  }

  /// 当前这条笔记被哪些笔记链到。
  func backlinks(forTitle title: String) -> [NoteBacklink] {
    guard let history else { return [] }
    return (try? history.notesLinking(toTitle: title)) ?? []
  }

  /// 供输入 `[[` 时补全的标题表。
  func noteTitlesForLinking() -> [String] {
    guard let history else { return [] }
    return (try? history.noteTitles()) ?? []
  }

  /// 笔记改名。
  ///
  /// 空标题不写回默认值以外的东西：列表里一行没有抓手的空白比「无标题笔记」更难认。
  func renameNote(taskID: TaskID, title: String) {
    // 闸必须在这里，不能只靠调用方：打开一条标题含 U+FFFC 的笔记时，视图会**自动**
    // 调本方法清洗标题——没有任何用户操作，只读资料库就被写了一次。三个调用点里
    // 只有这一个是自动的，也正是它没有前置检查。
    guard let history, !isReadOnly else { return }
    // 粘贴进来的富文本会带 U+FFFC 之类的码位，在标题里显示成删不掉的方块。
    let trimmed = UserNoteDocument.sanitizedTitle(title)
    do {
      try history.updateTaskTitle(
        taskID: taskID,
        title: trimmed.isEmpty ? UserNoteDocument.untitledTitle : trimmed,
        updatedAtMilliseconds: nowMilliseconds()
      )
      snapshotEditFailure = nil
      refreshDetailAfterTranscription(taskID: taskID)
      reload()
    } catch {
      snapshotEditFailure = "标题没能保存，请稍后重试；一直不行就重新打开汲作。"
    }
  }

  // 「存的是工作台稿件、而且 AI 起草过，就记一版修订」这段逻辑在
  // HistoryRepositoryWorker.recordPieceRevisionIfNeeded：判断必须是保存时
  // 顺带产生的（用户不会专门点「记录我的修改」），又不该占主线程。

  func dismissSnapshotEditFailure() { snapshotEditFailure = nil }

  var canLiveTranscribePlayback: Bool { livePlaybackTranscribe != nil }

  /// YouTube 无字幕视频：捕获内嵌播放器音频实时转写。调用方须先让视频
  /// 开始播放。转写文本落库为该任务的本机转写 snapshot（与抖音同路径）。
  func startLivePlaybackTranscription(detail: HistoryDetailProjection, platform: String) {
    guard let history, let livePlaybackTranscribe else { return }
    let taskID = detail.task.id
    transcriptionTask?.cancel()
    livePlaybackStopContinuation?.finish()
    let requestID = UUID()
    transcriptionRequestID = requestID
    transcriptionTaskID = taskID
    setTranscriptionText("")
    transcriptionUsesOnlineService = false
    transcriptionState = .transcribing
    let (stopSignal, stopContinuation) = AsyncStream.makeStream(of: Void.self)
    livePlaybackStopContinuation = stopContinuation
    transcriptionTask = Task { [weak self, worker] in
      guard let self, self.transcriptionRequestID == requestID else { return }
      let createdAt = self.nowMilliseconds()
      let began = await worker.beginTaskTranscription(history, taskID: taskID, createdAtMilliseconds: createdAt)
      guard case let .success(attempt) = began else {
        guard !Task.isCancelled, self.transcriptionRequestID == requestID else { return }
        self.transcriptionState = .failed("无法创建本机转写任务。")
        return
      }
      do {
        var latest = ""
        // partial 每个事件都是整篇全文，直接发布会让 高频整串
        // 换值、整个窗口树跟着重求值。这里照 favicon 的合批手法：250ms 内
        // 只留最新值，间隔到了才发布一次；流结束后冲刷最后一段。
        var pendingPartial: String?
        var lastPartialFlush = ContinuousClock.now
        let localeIdentifier = Self.speechLocaleIdentifier(for: detail)
        // 实时流没有可预听的文件，只能边转边判。
        //
        // 这条路径拿不到本地文件，用不了转写那套「先听一小段再决定 locale」。
        // 而流一旦跑完，视频也播完了，重转已无意义——所以判断必须在中途做：
        // 攒够一小段就用同一套判据检查，不对就立刻停下并说明，而不是让它一路
        // 产出整篇乱码。用户据此换个语言重来，只损失这一小段而不是全程。
        var languageChecked = false
        var languageMismatched = false
        stream: for try await event in livePlaybackTranscribe(localeIdentifier, stopSignal) {
          try Task.checkCancellation()
          guard self.transcriptionRequestID == requestID else { break }
          switch event {
          case .partial(let text):
            latest = text
            if !languageChecked,
               text.trimmingCharacters(in: .whitespacesAndNewlines).count >= Self.livePlaybackLanguageProbeCharacters {
              languageChecked = true
              if !CapturedContentLanguage.isPlausibleTranscript(text, forLocaleIdentifier: localeIdentifier) {
                languageMismatched = true
                break stream
              }
            }
            pendingPartial = text
            if ContinuousClock.now - lastPartialFlush > .milliseconds(250) {
              self.setTranscriptionText(text)
              pendingPartial = nil
              lastPartialFlush = .now
            }
          case .finalParagraphs, .finalPhrases: break
          case .final(let text):
            latest = text
          case .transcribing:
            self.transcriptionState = .transcribing
          case .extractingAudio:
            break
          }
        }
        guard !Task.isCancelled, self.transcriptionRequestID == requestID else {
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .cancelled,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          return
        }
        // 语种判错时不保存那半段乱码——它会顶替阅读区的原文，还会一路流到
        // 总结和翻译，让人以为是那两步坏了。
        if languageMismatched {
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .cancelled,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          self.setTranscriptionText("")
          self.transcriptionState = .failed(
            "听出来的内容不像\(Self.languageName(forLocaleIdentifier: localeIdentifier))，已停止。"
              + "这条记录的配文语言和视频里说的话可能不是一回事，换一种语言再试。"
          )
          return
        }
        // 冲刷：合批期间攒下的最后一段必须落地，不能丢在缓冲里。
        if let pendingPartial { self.setTranscriptionText(pendingPartial) }
        let trimmed = latest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
          _ = await worker.updateTaskTranscriptionStatus(
            history, taskID: taskID, attempt: attempt, status: .cancelled,
            updatedAtMilliseconds: self.nowMilliseconds()
          )
          self.transcriptionState = .failed("未识别到语音，请确认视频正在播放且有声音。")
          return
        }
        let received = self.nowMilliseconds()
        _ = await worker.saveTaskTranscription(
          history, taskID: taskID, attempt: attempt, detail: detail,
          text: trimmed, platform: platform, localeIdentifier: localeIdentifier,
          receivedAtMilliseconds: received
        )
        self.livePlaybackStopContinuation = nil
        self.transcriptionState = .completed
        self.refreshDetailAfterTranscription(taskID: taskID)
        self.markRowTranscribed(taskID: taskID)
        self.requestTranscribedVideoCleanup()
      } catch is CancellationError {
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
      } catch let error as AppAudioLiveTranscriber.LiveTranscriptionError where error == .screenRecordingPermissionDenied {
        guard self.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.transcriptionState = .failed("已弹出「录屏与系统录音」授权。请在系统对话框或「系统设置 → 隐私与安全性 → 录屏与系统录音」中打开「\(ProductDisplay.name)」，然后退出并重新打开\(ProductDisplay.name)，再点「转写」。")
      } catch {
        guard self.transcriptionRequestID == requestID else { return }
        _ = await worker.updateTaskTranscriptionStatus(
          history, taskID: taskID, attempt: attempt, status: .cancelled,
          updatedAtMilliseconds: self.nowMilliseconds()
        )
        self.transcriptionState = .failed("转写失败，请确认视频正在播放且有声音后重试。")
      }
    }
  }

  /// 优雅停止：发停止信号让转写器关流、保存已转写文本，而不是硬取消丢弃。
  /// 视频播完或用户点「停止转写」都走这里。
  func stopLivePlaybackTranscription() {
    livePlaybackStopContinuation?.finish()
    livePlaybackStopContinuation = nil
  }

  /// 转写成功后列表那一行也跟着变：原来只重读详情，行上一直挂着「还没转写 · 上次转写没成功」，
  /// 要切一下列表才更新（2026-10-06 实测）。
  private func markRowTranscribed(taskID: TaskID) {
    guard let index = rows.firstIndex(where: { $0.taskID == taskID }) else { return }
    rows[index] = rows[index].replacingTranscribed()
    reloadNavigationCounts()
  }

  private func refreshDetailAfterTranscription(taskID: TaskID) {
    guard selectedTaskID == taskID, let history else { return }
    let generation = configurationGeneration, requestID = UUID()
    detailRequestID = requestID
    detailTask?.cancel()
    let imageCache = self.imageCache
    detailTask = Task { [weak self] in
      let payload = await Task.detached(priority: .userInitiated) {
        Self.detailPayload(history, taskID: taskID, imageCache: imageCache)
      }.value
      guard !Task.isCancelled else { return }
      self?.receiveDetail(
        payload.0,
        sideload: payload.1,
        taskID: taskID,
        generation: generation,
        requestID: requestID
      )
      if self?.doubtSaveTaskID == taskID { self?.doubtSaveTaskID = nil }
    }
  }

  private func receiveDetail(
    _ result: DetailResult,
    sideload: DetailSideload,
    taskID: TaskID,
    generation: UUID,
    requestID: UUID
  ) {
    guard generation == configurationGeneration, requestID == detailRequestID, selectedTaskID == taskID else { return }
    navigationStandInDetail = nil
    switch result {
    case let .success(value):
      // 先放上后台读好的分段和排版，再换详情。换详情会立刻让界面来取这两份，
      // 取的时候必须已经在，不能再同步扫一遍库。
      preloadedTranscriptParagraphs = sideload.transcriptParagraphs
      preloadedTranscriptParagraphSnapshotID = sideload.transcriptParagraphSnapshotID
      preloadedReformatRecord = sideload.reformatRecord
      preloadedReformatTaskID = taskID
      detail = value
      localImageURLs = sideload.localImageURLs
      if let snapshot = value.snapshots.last {
        backfillRemoteImagesIfNeeded(
          snapshot: snapshot,
          taskID: taskID,
          generation: generation
        )
      }
      localMediaCleared = false
      clearedVideoRedownloadState = .idle
      localMediaOriginalMissing = nil
      if originalRelocationState != .verifying { originalRelocationState = .idle }
      if let media = value.media, let mediaStore {
        do {
          let lease = try mediaStore.resolve(media)
          localMediaLease = lease
          localMediaFileURL = lease.url
          localMediaResolutionFailure = nil
        } catch let ExternalMediaReferenceError.originalMissing(lastKnownPath) {
          // 原文件被删、被挪到别的盘或者移动硬盘没接：不是出错，是「去哪找」的问题。
          localMediaLease = nil
          localMediaFileURL = nil
          localMediaResolutionFailure = nil
          localMediaOriginalMissing = .init(
            taskID: value.task.id,
            fileName: lastKnownPath.map { ($0 as NSString).lastPathComponent },
            lastKnownPath: lastKnownPath
          )
        } catch MediaStoragePreferenceError.missingResource where media.fileBookmark == nil {
          // App 自己目录里的视频只会被清理规则或容量上限删掉，不是「文件被挪走了」。
          localMediaLease = nil
          localMediaFileURL = nil
          localMediaResolutionFailure = nil
          localMediaCleared = true
        } catch let error as MediaStoragePreferenceError {
          localMediaLease = nil
          localMediaFileURL = nil
          localMediaResolutionFailure = error.userMessage
        } catch {
          localMediaLease = nil
          localMediaFileURL = nil
          localMediaResolutionFailure = "已保存的视频不可用，请检查文件位置。"
        }
      } else {
        localMediaLease = nil
        localMediaFileURL = nil
        localMediaResolutionFailure = nil
      }
      startPendingAutoDiarization(detail: value)
      mindMapRecord = sideload.mindMapRecord
      // 后台自动管线可能正在给另一条生成脑图。切换详情只应让当前条目看到
      // 自己的 idle 状态，不能把那条仍在运行的全局任务清掉并放开并发闸门。
      if !mindMapState.isActive, mindMapTaskID != taskID {
        mindMapState = .idle
        mindMapTaskID = nil
      }
      ledgerTokenTotals = sideload.ledgerTokenTotals
      taskExcerpts = sideload.taskExcerpts
      if loadedNoteTaskID != taskID {
        // 覆盖草稿之前先把上一条待落库的笔记冲刷掉。这里必须在同一个同步段里把
        // pendingNote 取走：赋值 taskNoteDraft 会触发编辑器的 onChange →
        // scheduleNoteSave(新条目)，那一步会覆盖 pendingNote。await 让出去再冲刷
        // 就晚了，上一条的最后一段编辑会被静默丢掉。
        let carriedOver = takePendingNote()
        loadedNoteTaskID = taskID
        taskNoteDraft = sideload.note
        if let carriedOver { persistNoteDetached(carriedOver) }
      }
      setDetailState(.loaded)
      PerfProbe.mark("detail.applied \(taskID.rawValue)")
    case let .failure(code):
      preloadedTranscriptParagraphs = []
      preloadedTranscriptParagraphSnapshotID = nil
      preloadedReformatRecord = nil
      preloadedReformatTaskID = nil
      detail = nil
      localImageURLs = []
      localMediaFileURL = nil
      localMediaLease = nil
      localMediaResolutionFailure = nil
      localMediaOriginalMissing = nil
      mindMapRecord = nil
      ledgerTokenTotals = nil
      detailErrorCode = code
      setDetailState(.failed)
    }
  }

  /// A capture can persist before a transient CDN/network failure leaves its
  /// image cache empty. Opening that history item retries the already-stored
  /// remote markdown references once per App session, then refreshes only the
  /// local image list. History text and database rows remain unchanged.
  private func backfillRemoteImagesIfNeeded(
    snapshot: ContentSnapshot,
    taskID: TaskID,
    generation: UUID
  ) {
    guard localImageURLs.isEmpty,
          let imageCache,
          let imageResources,
          !MarkdownRemoteImageReferences.absoluteHTTPSURLs(in: snapshot.bodyText).isEmpty,
          imageBackfillAttemptedSnapshotIDs.insert(snapshot.id).inserted
    else { return }

    imageBackfillTask?.cancel()
    let captureID = "history-backfill-\(UUID().uuidString.lowercased())"
    imageBackfillTask = Task { [weak self] in
      await imageCache.stageRemoteMarkdownImages(
        markdown: snapshot.bodyText,
        captureID: captureID,
        resources: imageResources
      )
      guard !Task.isCancelled else {
        imageCache.discardStaged(captureID: captureID)
        return
      }
      imageCache.promote(
        captureID: captureID,
        taskID: taskID,
        snapshotID: snapshot.id
      )
      guard let self,
            self.configurationGeneration == generation,
            self.selectedTaskID == taskID,
            self.detail?.snapshots.last?.id == snapshot.id
      else { return }
      self.localImageURLs = imageCache.localImageURLs(
        taskID: taskID,
        snapshotID: snapshot.id
      )
    }
  }

  private func receiveDeletion(
    _ result: DeleteResult,
    protectedCount: Int,
    generation: UUID,
    requestID: UUID,
    removedPermanently: Bool
  ) {
    guard generation == configurationGeneration, requestID == deleteRequestID else { return }
    isDeleting = false; pendingDeletionTaskIDs = []; pendingProtectedDeletionTaskIDs = []
    switch result {
    case let .success(batch, _):
      let deleted = Set(batch.deletedTaskIDs)
      if removedPermanently {
        batch.deletedTaskIDs.forEach { imageCache?.delete(taskID: $0) }
        // 永久删除：存疑清单里这几条的原文片段也一并清掉（移到回收站可以恢复，不动）。
        removeDoubts(taskIDs: batch.deletedTaskIDs)
      }
      // 删完接住相邻那条，而不是把右侧清成「未选中」：连删几条不用反复回去点（2026-10-01 体检）。
      let firstRemovedIndex = rows.firstIndex { deleted.contains($0.taskID) }
      rows.removeAll { deleted.contains($0.taskID) }
      if let firstRemovedIndex, !rows.isEmpty, !suppressesAutomaticSelection {
        selectedTaskID = rows[min(firstRemovedIndex, rows.count - 1)].taskID
      } else {
        selectedTaskIDs = []
      }
      if rows.isEmpty {
        listState = .empty
        detail = nil
        localImageURLs = []
        localMediaFileURL = nil
        setDetailState(.idle)
      }
      let failedCount = batch.failedTaskIDs.count
      // 从回收站里恢复成功也要报一声：以前这里只在「有失败/有跳过」时才弹，
      // 而恢复的失败集以前恒为空，于是那条「已恢复」永远走不到——用户点完恢复
      // 既不报成功也不报错，只能自己去列表里猜。
      let restoredFromTrash = selectedScope == .trash && !removedPermanently
      // 普通「移到回收站」全部成功：底部一句短提示带「撤销」，不弹窗打断。
      // 原来成功时什么都不说，删掉的东西去哪了也看不到。
      if failedCount == 0, protectedCount == 0, !removedPermanently, selectedScope != .trash,
         !batch.deletedTaskIDs.isEmpty {
        showCollectionFeedback(
          "已移到回收站 \(batch.deletedTaskIDs.count) 条",
          symbol: "trash",
          undoRestoring: Set(batch.deletedTaskIDs)
        )
      }
      if failedCount > 0 || protectedCount > 0 || restoredFromTrash {
        let verb = removedPermanently ? "已删除" : (selectedScope == .trash ? "已恢复" : "已移到回收站")
        var parts = ["\(verb) \(batch.deletedTaskIDs.count) 条"]
        if failedCount > 0 { parts.append("\(failedCount) 条失败") }
        if protectedCount > 0 { parts.append("\(protectedCount) 条正在生成，已跳过") }
        // 恢复成功时正文本来就是「已恢复 N 条」，标题却写「删除结果」。
        // 走查里这扇窗被读成「删了标签」。标签一行都没动，标题不能再说删除。
        deleteOutcomeTitle = restoredFromTrash ? "已恢复" : "删除结果"
        deleteOutcomeMessage = parts.joined(separator: "，") + "。"
        isDeleteOutcomePresented = true
      }
      reloadAvailableTags()
      reloadNavigationCounts()
      refreshSelectedCreator()
      if isCreatorDirectoryActive { reloadCreators() }
    case let .failure(code): deleteErrorCode = code; isDeleteFailurePresented = true
    }
  }

  /// Immediately downloads a signed media URL and attaches the local asset.
  /// Fail-open: text capture already committed; missing video only hides the player card.
  @discardableResult
  func ingestCapturedMedia(
    _ media: CaptureMedia,
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    pageURL: String? = nil
  ) async -> Bool {
    do {
      let asset = try await downloadAndAttachMedia(
        media,
        taskID: taskID,
        snapshotID: snapshotID,
        pageURL: pageURL
      )
      revealAttachedMedia(asset, taskID: taskID)
      return true
    } catch {
      // Keep the history row; playback is optional for Loop V-1 resilience.
      if selectedTaskID == taskID {
        loadDetailForSelection()
      }
      return false
    }
  }

  /// Saves an opt-in browser capture without taking over the user's current selection.
  /// State stays keyed to the capture task so completion cannot be mistaken for another row.
  func autoSaveCapturedMedia(
    _ media: CaptureMedia,
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    pageURL: String? = nil
  ) async {
    capturedMediaAutoSaveStates[taskID] = .saving
    do {
      let asset = try await downloadAndAttachMedia(
        media,
        taskID: taskID,
        snapshotID: snapshotID,
        pageURL: pageURL
      )
      capturedMediaAutoSaveStates[taskID] = .saved
      if selectedTaskID == taskID {
        revealAttachedMedia(asset, taskID: taskID)
      }
    } catch let error as MediaDownloadError {
      receiveCapturedMediaAutoSaveFailure(error.userMessage, taskID: taskID)
    } catch {
      receiveCapturedMediaAutoSaveFailure(
        "保存失败：资料库里这条没有关联视频，请检查视频存储设置后重试。",
        taskID: taskID
      )
    }
  }

  func dismissCapturedMediaAutoSaveFailure() {
    isCapturedMediaAutoSaveFailurePresented = false
  }

  private func receiveCapturedMediaAutoSaveFailure(_ message: String, taskID: TaskID) {
    capturedMediaAutoSaveStates[taskID] = .failed(message)
    capturedMediaAutoSaveFailureMessage = "视频自动保存失败：\(message) 历史正文仍已保存，可回到该条记录重试。"
    isCapturedMediaAutoSaveFailurePresented = true
    if selectedTaskID == taskID {
      loadDetailForSelection()
    }
  }

  private func downloadAndAttachMedia(
    _ media: CaptureMedia,
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    pageURL: String?
  ) async throws -> MediaAsset {
    guard let history else { throw RepositoryFailure.unavailable }
    let asset: MediaAsset
    if let mediaDownloadOperation {
      asset = try await mediaDownloadOperation(media, taskID, snapshotID, pageURL)
      try await worker.attachMedia(history, asset: asset)
    } else {
      guard let mediaDownloader else { throw RepositoryFailure.unavailable }
      let result = try await mediaDownloader.downloadAndStoreResult(
        media: media,
        taskID: taskID,
        snapshotID: snapshotID,
        pageURL: pageURL
      )
      do {
        try await worker.attachMedia(history, asset: result.asset)
      } catch {
        mediaStore?.rollbackCreatedFile(result.storedFile)
        throw error
      }
      asset = (try await worker.latestMediaAsset(history, taskID: taskID)) ?? result.asset
    }
    return asset
  }

  private func revealAttachedMedia(_ asset: MediaAsset, taskID: TaskID) {
    guard let mediaStore else { return }
    // Always refresh the open detail so the existing local AVKit card appears.
    if selectedTaskID == taskID {
      if let lease = try? mediaStore.resolve(asset) {
        localMediaLease = lease
        localMediaFileURL = lease.url
        localMediaResolutionFailure = nil
        localMediaCleared = false
      }
      loadDetailForSelection()
    } else {
      reveal(taskID: taskID)
    }
  }

  private func receiveExport(_ result: ExportResult, taskID: TaskID, generation: UUID, requestID: UUID) {
    guard generation == configurationGeneration, requestID == exportRequestID, selectedTaskID == taskID else { return }
    isPreparingExport = false
    switch result {
    case let .success(file):
      exportFile = file
      isExportPanelPresented = true
    case .failure:
      exportFile = nil
      isExportPreparationFailurePresented = true
    }
  }

  private func invalidateExportPreparation() {
    exportTask?.cancel()
    exportRequestID = UUID()
    isPreparingExport = false
    exportFile = nil
    isExportPanelPresented = false
  }

  private var listFilter: HistoryListFilter {
    .init(
      tagNames: selectedTagNormalizedNames.sorted(),
      hosts: selectedHosts.sorted(),
      scope: selectedScope,
      searchText: searchText,
      creatorID: selectedCreatorID,
      ordersBySavedTime: true,
      // 「全部 / 自有 / 外部」和按标签、形式筛选都带上笔记与作品：侧栏这几处的计数
      // 本来就包含它们，点进来却看不到，数字和列表就对不上（2026-09-23 / 09-24）。
      // 选了平台或博主时笔记本来就进不来，保持原来的等值条件，走更好的索引。
      // 「自有 → 作品」这类按合成 host（笔记、作品）选的行也要带上：它们本来就只有笔记 / 作品。
      includesNotes: [HistoryListScope.all, .own, .external].contains(selectedScope)
        && (selectedHosts.isEmpty || !selectedHosts.isDisjoint(with: Self.recordKindHosts))
        && selectedCreatorID == nil,
      // 「全部博主」页和工作台没有列头菜单，形式在那里不生效，免得被一个看不见的筛选滤掉；值留着，回来照旧。
      form: isCreatorDirectoryActive || isWorkbenchActive ? nil : selectedForm,
      collectionID: selectedCollectionID
    )
  }

  static let recordKindHosts: Set<String> = [HistoryPlatformDisplay.noteHost, HistoryPlatformDisplay.workHost]

  private static func singleSelection(in taskIDs: Set<TaskID>) -> TaskID? {
    taskIDs.count == 1 ? taskIDs.first : nil
  }

  /// 「意思相近」里要显示的：关键词结果全部加载完才出现，且不重复关键词已搜到的。
  var visibleRelatedRows: [HistoryRowProjection] {
    guard !hasMoreListPages, !relatedRows.isEmpty else { return [] }
    let shown = Set(rows.map(\.taskID))
    return Array(relatedRows.filter { !shown.contains($0.taskID) }.prefix(Self.relatedRowLimit))
  }

  static let relatedRowLimit = 10

  /// 按当前搜索词找意思相近的条目，再用当前筛选（平台、归属、形式……）过一遍。
  private func refreshRelatedRows() {
    relatedTask?.cancel()
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty, let semanticSearch, semanticSearch.isReady, let history, selectedScope != .trash else {
      if !relatedRows.isEmpty { relatedRows = [] }
      return
    }
    let filter = listFilter
    let generation = configurationGeneration
    relatedTask = Task { [weak self] in
      let ranked = await semanticSearch.search(query)
      guard !Task.isCancelled, !ranked.isEmpty else {
        if !Task.isCancelled { self?.relatedRows = [] }
        return
      }
      let order = Dictionary(uniqueKeysWithValues: ranked.enumerated().map { ($1.taskID, $0) })
      let rows = await Task.detached(priority: .userInitiated) {
        (try? history.historyPage(limit: SemanticSearchService.candidateLimit, after: nil, filter: filter.restricted(to: ranked.map(\.taskID))))?.rows ?? []
      }.value
      guard let self, !Task.isCancelled, generation == self.configurationGeneration,
            self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query
      else { return }
      self.relatedRows = rows.sorted { (order[$0.taskID] ?? .max) < (order[$1.taskID] ?? .max) }
      self.loadFavicons(for: self.relatedRows, generation: generation)
    }
  }

  private func scheduleSearchReload() {
    guard history != nil else { return }
    searchTask?.cancel()
    let generation = configurationGeneration
    searchTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled, generation == self?.configurationGeneration else { return }
      self?.searchTask = nil
      self?.reload(preservingCurrentSelection: false, refreshesAggregates: false)
    }
  }

  private func reloadAvailableTags(reloadsListIfSelectedTagsDisappear: Bool = true) {
    guard let history else { return }
    let generation = configurationGeneration
    tagsTask?.cancel()
    tagsTask = Task { [weak self, worker] in
      let result = await worker.tags(history)
      guard !Task.isCancelled else { return }
      self?.receiveAvailableTags(
        result,
        generation: generation,
        reloadsListIfSelectedTagsDisappear: reloadsListIfSelectedTagsDisappear
      )
    }
  }

  private func scheduleCreatorSearchReload() {
    guard history != nil, isCreatorDirectoryActive else { return }
    creatorSearchTask?.cancel()
    let generation = configurationGeneration
    creatorSearchTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled, generation == self?.configurationGeneration else { return }
      self?.reloadCreators()
    }
  }

  func reloadCreators() {
    guard let history, isCreatorDirectoryActive else { return }
    let generation = configurationGeneration
    let search = creatorSearchText
    // 「按最近保存」要把博主一次取完再排：只排已加载的一页，博主超过一页时顺序
    // 会错，翻到下一页还会整片重排（2026-10-13 审查）。每页最多 200，最多拉 5 页。
    let loadsAllPages = creatorArrangement == .byRecentSave
    creatorPageTask?.cancel()
    isLoadingCreatorPage = true
    creatorDirectoryLoadFailed = false
    creatorNextCursor = nil
    creatorPageTask = Task { [weak self, worker] in
      var collected: [CreatorSummary] = []
      var cursor: CreatorPageCursor?
      var failed = false
      // 「按最近保存」一次取完：每页最多 200，最多拉到 creatorAllPagesLimit。
      while collected.count < Self.creatorAllPagesLimit {
        let result = await worker.creatorPage(history, cursor: cursor, searchText: search, loadsAllPages: loadsAllPages)
        guard case let .success(page) = result else { failed = true; break }
        collected.append(contentsOf: page.rows)
        cursor = page.nextCursor
        if cursor == nil || !loadsAllPages { break }
      }
      guard let self, !Task.isCancelled, generation == self.configurationGeneration else { return }
      self.isLoadingCreatorPage = false
      if failed {
        self.creatorDirectoryLoadFailed = true
        self.creatorFailure = "无法载入博主列表，请稍后重试。"
        return
      }
      self.creatorDirectoryLoadFailed = false
      self.creatorDirectoryRows = collected
      // 「按最近保存」一次取完，没有下一页；「按平台」保持分页。
      self.creatorNextCursor = loadsAllPages ? nil : cursor
      self.reconcileDirectorySelection()
    }
  }

  /// 「按最近保存」一次取完时最多拉多少位：超出这个量级就该在数据库里排，而不是在客户端。
  static let creatorAllPagesLimit = 1_000

  private func reconcileDirectorySelection() {
    guard isCreatorDirectoryActive else { return }
    let visibleIDs = Set(creatorDirectoryRows.map(\.id))
    if let current = selectedCreatorID, visibleIDs.contains(current) {
      sessionDirectoryCreatorID = current
      if selectedCreatorSnapshot?.id != current {
        selectedCreatorSnapshot = creatorDirectoryRows.first(where: { $0.id == current })
      }
      reload()
      return
    }
    if let remembered = sessionDirectoryCreatorID, visibleIDs.contains(remembered) {
      focusCreatorInDirectory(remembered)
      return
    }
    let searching = !creatorSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if searching {
      selectedCreatorID = nil
      selectedCreatorSnapshot = nil
      isReadingCreatorWorkInDirectory = false
      discardVisibleList(state: .empty)
      return
    }
    if selectedCreatorID != nil {
      reload()
      return
    }
    if let first = creatorDirectoryRows.first {
      focusCreatorInDirectory(first.id)
    }
  }

  func refreshSelectedCreator() {
    guard let history, let id = selectedCreatorID else {
      selectedCreatorSnapshot = nil
      return
    }
    let generation = configurationGeneration
    Task { [weak self, worker] in
      let summary = await worker.creator(history, id: id)
      guard let self, generation == self.configurationGeneration, self.selectedCreatorID == id else { return }
      if let summary {
        self.selectedCreatorSnapshot = summary
      } else if self.isCreatorDirectoryActive {
        self.selectedCreatorSnapshot = nil
      }
    }
  }

  func loadNextCreatorPageIfNeeded(after row: CreatorSummary) {
    guard creatorArrangement != .byRecentSave,
          isCreatorDirectoryActive,
          creatorDirectoryRows.last?.id == row.id,
          let cursor = creatorNextCursor,
          !isLoadingCreatorPage,
          let history else { return }
    let generation = configurationGeneration
    let search = creatorSearchText
    isLoadingCreatorPage = true
    creatorPageTask = Task { [weak self, worker] in
      let result = await worker.creatorPage(history, cursor: cursor, searchText: search)
      guard let self, !Task.isCancelled, generation == self.configurationGeneration else { return }
      self.isLoadingCreatorPage = false
      if case let .success(page) = result {
        self.creatorDirectoryRows.append(contentsOf: page.rows)
        self.creatorNextCursor = page.nextCursor
      }
    }
  }

  /// 外部助手要统计时用。和侧栏同一条后台路径，扫库不占主线程。
  func navigationCountsForAssistant() async -> HistoryNavigationCounts? {
    guard let history else { return nil }
    guard case let .success(counts) = await worker.navigationCounts(history) else { return nil }
    return counts
  }

  private func reloadNavigationCounts() {
    // 合集的条数跟着内容变（删进回收站、恢复、导入）：和侧栏其它计数一起刷新。
    reloadCollections()
    guard let history else { return }
    let generation = configurationGeneration
    navigationCountsTask?.cancel()
    navigationCountsTask = Task { [weak self, worker] in
      let result = await worker.navigationCounts(history)
      guard !Task.isCancelled, generation == self?.configurationGeneration else { return }
      if case let .success(counts) = result {
        // Legacy captures carried automatic platform tags; the 平台 section
        // above already covers them, so keep the tag list content-only.
        //
        // 就地改 tags，不重建整个结构体：重建要手抄每一个字段，而 init 的默认值
        // 会把漏抄变成静默的 0，不是编译错误。
        var filtered = counts
        filtered.tags = counts.tags.filter {
          !HistoryTagNormalizer.platformSynonymNormalizedNames.contains($0.tag.normalizedName)
        }
        self?.navigationCounts = filtered
      }
    }
  }

  private func receiveAvailableTags(
    _ result: TagsResult,
    generation: UUID,
    reloadsListIfSelectedTagsDisappear: Bool
  ) {
    guard generation == configurationGeneration else { return }
    guard case let .success(tags) = result else { return }
    availableTags = tags
    let known = Set(tags.map(\.normalizedName))
    let retained = selectedTagNormalizedNames.intersection(known)
    guard retained != selectedTagNormalizedNames else { return }
    selectedTagNormalizedNames = retained
    if reloadsListIfSelectedTagsDisappear { reload() }
  }

  private func receiveTagMutation(_ result: TagMutationResult, taskID: TaskID, generation: UUID) {
    guard generation == configurationGeneration, selectedTaskID == taskID else { return }
    switch result {
    case .success:
      loadDetailForSelection()
      reloadAvailableTags()
      reloadNavigationCounts()
    case let .failure(code):
      tagErrorCode = code
    }
  }

  /// 每个站点取一次图标，取到后分给这个站点名下所有行。
  ///
  /// 原来按行排队：同一站点的 50 条各取一遍；而且翻下一页时把上一页还没取完的整批取消，
  /// 那几行的图标一直空着（2026-10-02 走查）。现在按站点去重、记住取过的站点，
  /// 新一批只补上一批没覆盖的站点，不打断正在取的。
  private func loadFavicons(for rows: [HistoryRowProjection], generation: UUID) {
    guard let faviconCache, let faviconResources else { return }
    if faviconGeneration != generation {
      faviconTask?.cancel()
      faviconTask = nil
      faviconHostURLs = [:]
      faviconHostsInFlight = []
      faviconGeneration = generation
    }
    let needing = rows.filter {
      PlatformIconCatalog.assetName(for: $0.host) == nil && faviconImageURLs[$0.taskID] == nil
    }
    guard !needing.isEmpty else { return }
    // 已经取到的站点直接用上。
    var known: [TaskID: URL] = [:]
    for row in needing { if let url = faviconHostURLs[row.host] { known[row.taskID] = url } }
    if !known.isEmpty { receiveFavicons(known, generation: generation) }
    var hostSources: [(host: String, url: URL)] = []
    var seen = Set<String>()
    for row in needing where faviconHostURLs[row.host] == nil && !faviconHostsInFlight.contains(row.host) {
      guard seen.insert(row.host).inserted, let url = URL(string: row.canonicalURL) else { continue }
      hostSources.append((row.host, url))
    }
    guard !hostSources.isEmpty else { return }
    faviconHostsInFlight.formUnion(hostSources.map(\.host))
    // 和上一批并行，不取消它：上一批取的站点不在这批里。换库（generation 变）时整组取消。
    let previous = faviconTask
    faviconTask = Task { [weak self, faviconCache, faviconResources] in
      await withTaskCancellationHandler {
        await self?.fetchHostFavicons(hostSources, cache: faviconCache, resources: faviconResources, generation: generation)
      } onCancel: {
        previous?.cancel()
      }
    }
  }

  private func fetchHostFavicons(
    _ hostSources: [(host: String, url: URL)],
    cache faviconCache: WebsiteFaviconCache,
    resources faviconResources: any SafeResourceFetching,
    generation: UUID
  ) async {
    // 攒批发布：逐个到货逐个赋值会让整棵界面树每个图标刷一次。
    var pending: [String: URL] = [:]
    var lastFlush = ContinuousClock.now
    await withTaskGroup(of: (String, URL?).self) { group in
      var next = hostSources.makeIterator()
      func enqueueNext() {
        guard let source = next.next() else { return }
        group.addTask {
          guard !Task.isCancelled else { return (source.host, nil) }
          let localURL = await faviconCache.localImageURL(
            fetchingIfNeededFor: source.url,
            resources: faviconResources
          )
          return (source.host, localURL)
        }
      }
      for _ in 0..<6 { enqueueNext() }
      while let (host, localURL) = await group.next() {
        guard !Task.isCancelled else {
          group.cancelAll()
          break
        }
        if let localURL { pending[host] = localURL }
        if !pending.isEmpty, ContinuousClock.now - lastFlush > .milliseconds(250) {
          self.receiveHostFavicons(pending, generation: generation)
          pending = [:]
          lastFlush = .now
        }
        enqueueNext()
      }
    }
    if !pending.isEmpty {
      self.receiveHostFavicons(pending, generation: generation)
    }
  }

  @ObservationIgnored private var faviconHostURLs: [String: URL] = [:]
  @ObservationIgnored private var faviconHostsInFlight: Set<String> = []
  @ObservationIgnored private var faviconGeneration: UUID?

  private func receiveHostFavicons(_ urls: [String: URL], generation: UUID) {
    guard generation == configurationGeneration else { return }
    faviconHostURLs.merge(urls) { _, new in new }
    faviconHostsInFlight.subtract(urls.keys)
    var byTask: [TaskID: URL] = [:]
    for row in rows { if let url = urls[row.host] { byTask[row.taskID] = url } }
    receiveFavicons(byTask, generation: generation)
  }

  /// Uses the exact `<link rel="icon">` that the browser saw on the captured
  /// page. This path is especially important for protected sites whose HTML
  /// cannot be fetched a second time without the browser session.
  func loadBrowserDeclaredFavicon(
    taskID: TaskID,
    sourceURL: URL,
    faviconURL: URL
  ) {
    guard let faviconCache, let faviconResources else { return }
    browserDeclaredFaviconTasks[taskID]?.cancel()
    let generation = configurationGeneration
    browserDeclaredFaviconTasks[taskID] = Task { [weak self, faviconCache, faviconResources] in
      let localURL = await faviconCache.localImageURL(
        fetchingBrowserDeclaredURL: faviconURL,
        for: sourceURL,
        resources: faviconResources
      )
      guard !Task.isCancelled else { return }
      self?.browserDeclaredFaviconTasks[taskID] = nil
      if let localURL {
        self?.receiveFavicons([taskID: localURL], generation: generation)
      }
    }
  }

  private func receiveFavicons(_ urls: [TaskID: URL], generation: UUID) {
    guard generation == configurationGeneration else { return }
    let visible = Set(rows.map(\.taskID))
    let accepted = urls.filter { visible.contains($0.key) }
    guard !accepted.isEmpty else { return }
    faviconImageURLs.merge(accepted) { _, new in new }
  }

  nonisolated static func storageCode(for error: Error, context: StorageFailureContext) -> StorageErrorCode {
    if let failure = error as? RepositoryFailure { return StorageErrorMapper.map(failure, context: context).code }
    return StorageErrorMapper.mapUnknown(context: context).code
  }

  nonisolated private static func pageResult(_ history: HistoryApplicationService, cursor: HistoryPageCursor?, filter: HistoryListFilter) -> PageResult {
    #if LINKDIGEST_PERF
    let perfStart = PerfProbe.nowMilliseconds()
    defer { PerfProbe.write("read", String(format: "page %.3f", PerfProbe.nowMilliseconds() - perfStart)) }
    // 截图巡检要拍到「切范围、新列表还没到」那一下：把读页拖慢一点。
    if let delay = ProcessInfo.processInfo.environment["PERF_EXPERIMENT_SLOW_PAGE_MS"].flatMap(Double.init) {
      Thread.sleep(forTimeInterval: delay / 1_000)
    }
    #endif
    do {
      return .success(try history.historyPage(limit: 50, after: cursor, filter: filter))
    }
    catch { return .failure(storageCode(for: error, context: .open)) }
  }

  nonisolated private static func detailResult(_ history: HistoryApplicationService, taskID: TaskID) -> DetailResult {
    do { return .success(try history.detail(taskID: taskID)) }
    catch { return .failure(storageCode(for: error, context: .open)) }
  }

  /// 一条详情的配套数据：脑图、Token 账、摘录、笔记草稿、本地图片、转写分段、排版记录。
  ///
  /// 这些原来在 `receiveDetail` 里同步读——几次 SQLite 加一次目录枚举全压在主线程，
  /// 切换文章时整段时间界面不出帧。它们和正文投影一起在后台读完再回主线程一次性铺上。
  /// 长转写的分段是整篇时间码，打开那一下若再同步读，会长到几十毫秒。
  struct DetailSideload: Sendable {
    var localImageURLs: [URL] = []
    var mindMapRecord: TaskMindMapRecord?
    var ledgerTokenTotals: TaskTokenTotals?
    var taskExcerpts: [TaskExcerpt] = []
    var note: String = ""
    var transcriptParagraphs: [TranscriptParagraph] = []
    var transcriptParagraphSnapshotID: ContentSnapshotID?
    var reformatRecord: TaskReformatRecord?
  }

  nonisolated private static func detailSideload(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    snapshotID: ContentSnapshotID?,
    transcriptSnapshotID: ContentSnapshotID?,
    imageCache: GitHubREADMEImageCache?
  ) -> DetailSideload {
    var side = DetailSideload()
    if let snapshotID {
      side.localImageURLs = imageCache?.localImageURLs(taskID: taskID, snapshotID: snapshotID) ?? []
    }
    side.mindMapRecord = (try? history.mindMapStore?.loadMindMap(taskID: taskID)) ?? nil
    side.ledgerTokenTotals = (try? history.tokenUsageStore?.ledgerTokenTotals(taskID: taskID)) ?? nil
    side.taskExcerpts = (try? history.annotationStore?.listExcerpts(taskID: taskID)) ?? []
    side.note = ((try? history.annotationStore?.loadNote(taskID: taskID) ?? nil) ?? "")
    if let transcriptSnapshotID {
      side.transcriptParagraphs = (try? history.transcriptParagraphStore?.loadTranscriptParagraphs(
        snapshotID: transcriptSnapshotID.rawValue
      )) ?? []
      side.transcriptParagraphSnapshotID = transcriptSnapshotID
    }
    side.reformatRecord = (try? history.reformatStore?.loadReformat(taskID: taskID)) ?? nil
    return side
  }

  /// 正文投影和配套数据在同一个后台任务里读完，主线程只做一次赋值。
  nonisolated private static func detailPayload(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    imageCache: GitHubREADMEImageCache?
  ) -> (DetailResult, DetailSideload) {
    #if LINKDIGEST_PERF
    let perfStart = PerfProbe.nowMilliseconds()
    defer { PerfProbe.write("read", String(format: "detail %.3f", PerfProbe.nowMilliseconds() - perfStart)) }
    #endif
    let result = detailResult(history, taskID: taskID)
    guard case let .success(value) = result else { return (result, DetailSideload()) }
    let side = detailSideload(
      history, taskID: taskID,
      snapshotID: value.snapshots.last?.id,
      transcriptSnapshotID: LayeredSourceDocument.transcriptSnapshot(in: VideoTranscriptScope(value))?.id,
      imageCache: imageCache
    )
    return (result, side)
  }

  nonisolated static func batchSummaryState(
    _ history: HistoryApplicationService,
    taskID: TaskID
  ) -> BatchSummaryItemState {
    guard let detail = try? history.detail(taskID: taskID) else { return .unreadable }
    if batchSummaryIsSummarized(detail) { return .alreadySummarized }
    let body = detail.snapshots.last?.bodyText ?? ""
    // 还没转写的录音只有占位说明，算「没有正文」，不进这一批。
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !LocalImportDocument.isUntranscribedPlaceholder(body)
    else {
      return .withoutContent
    }
    return .needsSummary(detail)
  }

  /// 预检整批。放在非 MainActor 上是因为一次可能要读几十条 detail，
  /// SQLite 永远不在主线程执行。
  nonisolated static func batchSummaryPlan(
    _ history: HistoryApplicationService,
    taskIDs: [TaskID]
  ) -> BatchSummaryPlan {
    var plan = BatchSummaryPlan()
    for taskID in taskIDs {
      switch batchSummaryState(history, taskID: taskID) {
      case let .needsSummary(detail):
        plan.pending.append(BatchSummaryPlan.Item(
          taskID: taskID,
          title: batchSummaryTitle(for: detail),
          estimatedInputTokens: batchSummaryEstimatedTokens(
            in: detail.snapshots.last?.bodyText ?? ""
          )
        ))
      case .alreadySummarized:
        plan.alreadySummarized += 1
      case .withoutContent:
        plan.withoutContent += 1
      case .unreadable:
        plan.unreadable += 1
      }
    }
    return plan
  }

  nonisolated static func batchTranslationState(
    _ history: HistoryApplicationService,
    taskID: TaskID,
    outputLanguage: String
  ) -> BatchTranslationItemState {
    guard let detail = try? history.detail(taskID: taskID) else { return .unreadable }
    if batchTranslationIsTranslated(detail) { return .alreadyTranslated }
    let body = LayeredSourceDocument.modelInput(from: VideoTranscriptScope(detail))
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !LocalImportDocument.isUntranscribedPlaceholder(detail.snapshots.last?.bodyText ?? "")
    else {
      return .withoutContent
    }
    guard LayeredSourceDocument.needsTranslation(from: detail.snapshots, outputLanguage: outputLanguage) else {
      return .sameLanguage
    }
    return .needsTranslation(detail)
  }

  nonisolated static func batchTranslationPlan(
    _ history: HistoryApplicationService,
    taskIDs: [TaskID],
    outputLanguage: String
  ) -> BatchTranslationPlan {
    var plan = BatchTranslationPlan()
    for taskID in taskIDs {
      switch batchTranslationState(history, taskID: taskID, outputLanguage: outputLanguage) {
      case let .needsTranslation(detail):
        plan.pending.append(BatchTranslationPlan.Item(
          taskID: taskID,
          title: batchSummaryTitle(for: detail),
          estimatedInputTokens: batchSummaryEstimatedTokens(
            in: LayeredSourceDocument.modelInput(from: VideoTranscriptScope(detail))
          )
        ))
      case .alreadyTranslated:
        plan.alreadyTranslated += 1
      case .withoutContent:
        plan.withoutContent += 1
      case .unreadable:
        plan.unreadable += 1
      case .sameLanguage:
        plan.sameLanguage += 1
      }
    }
    return plan
  }
}

// MARK: 素材卡（第二批）

extension HistoryViewModel {
  /// 启动时挂上素材卡。全部模型调用都经 `gate`（数据去向确认）；只读时不生成。
  func installMaterialCards(extractor: any MaterialCardExtracting, gate: ModelCallGate) {
    materialCardDependencies = (extractor, gate)
    rebuildMaterialCards()
  }

  /// 历史库在启动后才挂上（也可能换库），所以每次 `configure` 后按当前库重建。
  func rebuildMaterialCards() {
    guard let (extractor, gate) = materialCardDependencies,
          let history, let store = history.materialCardStore else { materialCards = nil; return }
    let service = MaterialCardService(
      store: store, extractor: extractor,
      loadSource: { taskID in
        guard let detail = try? await Task.detached(operation: { try history.detail(taskID: taskID) }).value,
              let snapshot = VideoTranscriptScope(detail).currentTranscriptSnapshot()
        else { return nil }
        return MaterialCardService.Source(text: snapshot.bodyText, title: detail.snapshots.last?.title)
      },
      currentTagNames: { taskID in
        guard let detail = try? await Task.detached(operation: { try history.detail(taskID: taskID) }).value else { return [] }
        return Set(detail.tags.map(\.normalizedName))
      },
      attachLiveSpeakerTag: { taskID in
        (try? await Task.detached(operation: { try history.addTags([MaterialCatalog.liveSpeakerTagName], to: taskID) }).value) != nil
      },
      recordTokens: { taskID, outcome in
        guard let ledger = history.tokenUsageStore else { return }
        let usage = TaskTokenUsage(
          taskID: taskID, operation: "material_card",
          promptTokens: outcome.promptTokens, completionTokens: outcome.completionTokens, totalTokens: outcome.totalTokens,
          createdAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
        try? await Task.detached(priority: .utility) { try ledger.appendTokenUsage(usage) }.value
      },
      now: { Int64(Date().timeIntervalSince1970 * 1000) }
    )
    materialCards = MaterialCardController(
      service: service, gate: gate,
      isReadOnly: { [weak self] in self?.isReadOnly ?? true },
      didChange: { [weak self] _ in
        self?.reloadAvailableTags()
        self?.reloadNavigationCounts()
      }
    )
  }
}
