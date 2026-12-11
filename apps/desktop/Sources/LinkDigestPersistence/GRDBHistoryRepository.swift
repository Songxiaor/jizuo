import Foundation
import GRDB
import LinkDigestCore

public final class GRDBHistoryRepository: HistoryRepository, @unchecked Sendable {
  public let database: LocalDatabase
  private let fingerprinter: any CaptureFingerprinting
  public var accessMode: HistoryRepositoryAccessMode { database.accessMode }
  public var readOnlyRecoveryHint: String? { database.readOnlyRecoveryHint }

  public init(database: LocalDatabase, fingerprinter: any CaptureFingerprinting = SHA256CaptureFingerprinter()) {
    self.database = database
    self.fingerprinter = fingerprinter
  }

  public static func open(at location: LocalDatabaseLocation, dependencies: PersistenceDependencies = .live) throws -> GRDBHistoryRepository {
    try GRDBHistoryRepository(database: LocalDatabase.open(at: location, dependencies: dependencies))
  }

  public func acceptCapture(_ command: AcceptCaptureCommand) throws -> AcceptCaptureResult {
    do {
      guard provenanceIsConsistent(command.provenance, with: command.document) else {
        throw RepositoryFailure.invalidInput
      }
      try CapturedDocumentValidator.validate(command.document)
    }
    catch { throw RepositoryFailure.invalidInput }
    let document = command.document
    let canonical: CanonicalURL
    do { canonical = try CanonicalURL(document.url) }
    catch { throw RepositoryFailure.invalidInput }
    guard let envelopeCreated = milliseconds(document.createdAt), let captured = milliseconds(document.capturedAt) else {
      throw RepositoryFailure.invalidInput
    }
    let deliveryKey = command.provenance.deliveryKey
    let payloadDigest = command.provenance.semanticPayloadSHA256
    let contractVersion = command.provenance.captureContractVersion
    let bodyDigest = fingerprinter.bodySHA256(document.text)

    do {
      return try database.write { db in
        if let row = try Row.fetchOne(db, sql: "SELECT capture_contract_version, payload_sha256, task_id, snapshot_id FROM capture_deliveries WHERE delivery_key = ?", arguments: [deliveryKey]) {
          let existing: String = row["payload_sha256"]
          let existingVersion: Int = row["capture_contract_version"]
          guard existing == payloadDigest, existingVersion == contractVersion else { throw RepositoryFailure.captureIdempotencyConflict }
          return AcceptCaptureResult(taskID: requiredID(row["task_id"]), snapshotID: requiredID(row["snapshot_id"]), taskWasCreated: false, snapshotWasCreated: false, deliveryWasReplayed: true)
        }

        let taskID: TaskID
        let taskWasCreated: Bool
        if let row = try Row.fetchOne(db, sql: "SELECT id, deleted_at_ms FROM tasks WHERE canonicalization_version = 1 AND canonical_url = ?", arguments: [canonical.value]) {
          taskID = requiredID(row["id"]); taskWasCreated = false
          // 同一条链接在回收站里又被抓一次 = 把它拿回来。
          //
          // `canonical_url` 上有 UNIQUE 约束，不能另建一行；而不复活的话，抓取
          // 只会更新快照，记录仍然留在回收站里——用户看到的是「抓了，但什么都
          // 没出现」，也不会知道它其实已经存在、只是被自己删过。
          if row["deleted_at_ms"] != nil {
            try db.execute(
              sql: "UPDATE tasks SET deleted_at_ms = NULL, updated_at_ms = ? WHERE id = ?",
              arguments: [command.receivedAtMilliseconds, taskID.rawValue]
            )
          }
        } else {
          taskID = TaskID(); taskWasCreated = true
          // Platform is first-class in the sidebar's 平台 section, so captures
          // no longer duplicate it as an automatic tag.
          try db.execute(sql: "INSERT INTO tasks (id, canonical_url, canonicalization_version, created_at_ms, updated_at_ms) VALUES (?, ?, 1, ?, ?)", arguments: [taskID.rawValue, canonical.value, command.receivedAtMilliseconds, command.receivedAtMilliseconds])
          // `content_kind` / `normalized_host` 是从 canonical_url 派生的物化列，
          // 建条目时必须跟着写；漏了这条记录就不会出现在侧边栏任何一格里。
          try TaskClassificationSQL.refreshClassification(db, taskID: taskID.rawValue)
        }

        let snapshotID: ContentSnapshotID
        let snapshotWasCreated: Bool
        if let raw: String = try String.fetchOne(db, sql: "SELECT id FROM content_snapshots WHERE task_id = ? AND body_sha256 = ?", arguments: [taskID.rawValue, bodyDigest]) {
          snapshotID = requiredID(raw); snapshotWasCreated = false
          if document.usedCookie {
            try db.execute(
              sql: "UPDATE content_snapshots SET source_label = ?, used_cookie_v2 = 1 WHERE id = ? AND task_id = ?",
              arguments: [document.sourceLabel, snapshotID.rawValue, taskID.rawValue]
            )
            guard db.changesCount == 1 else { throw RepositoryFailure.integrityCheckFailed }
          }
        } else {
          snapshotID = ContentSnapshotID(); snapshotWasCreated = true
          let sequence = (try Int.fetchOne(db, sql: "SELECT MAX(sequence) FROM content_snapshots WHERE task_id = ?", arguments: [taskID.rawValue]) ?? 0) + 1
          try db.execute(sql: """
            INSERT INTO content_snapshots (
              id, task_id, sequence, envelope_created_at_ms, captured_at_ms, source_kind, source_url, title,
              platform, capture_method, completeness, body_text, character_count, body_sha256, source_label,
              used_cookie, used_cookie_v2
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?, 0, ?)
            """, arguments: [snapshotID.rawValue, taskID.rawValue, sequence, envelopeCreated, captured, document.origin.rawValue, document.url, document.title, document.platform, document.method, document.completeness, Data(document.text.utf8), document.characterCount, bodyDigest, document.sourceLabel, document.usedCookie ? 1 : 0])
          try db.execute(sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?", arguments: [command.receivedAtMilliseconds, taskID.rawValue])
        }

        try db.execute(sql: "INSERT INTO capture_deliveries (delivery_key, capture_contract_version, request_id, payload_sha256, task_id, snapshot_id, received_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?)", arguments: [deliveryKey, contractVersion, document.requestID, payloadDigest, taskID.rawValue, snapshotID.rawValue, command.receivedAtMilliseconds])
        return AcceptCaptureResult(taskID: taskID, snapshotID: snapshotID, taskWasCreated: taskWasCreated, snapshotWasCreated: snapshotWasCreated, deliveryWasReplayed: false)
      }
    } catch RepositoryFailure.unavailable {
      if let replay = try replayResult(deliveryKey: deliveryKey, contractVersion: contractVersion, payloadDigest: payloadDigest) { return replay }
      throw RepositoryFailure.unavailable
    }
  }

  /// 一次性清理历史上自动附加的平台同义标签（GitHub/X/公众号/抖音）。
  /// 平台已是导航的第一维度，这些旧标签只会与之重复。幂等，可安全重复调用。
  public func removeLegacyPlatformTags() throws {
    let names = Array(HistoryTagNormalizer.platformSynonymNormalizedNames)
    guard !names.isEmpty else { return }
    let placeholders = names.map { _ in "?" }.joined(separator: ",")
    do {
      try database.write { db in
        try db.execute(
          sql: "DELETE FROM task_tags WHERE tag_id IN (SELECT id FROM tags WHERE normalized_name IN (\(placeholders)))",
          arguments: StatementArguments(names)
        )
        try db.execute(
          sql: "DELETE FROM tags WHERE normalized_name IN (\(placeholders))",
          arguments: StatementArguments(names)
        )
      }
    } catch let failure as RepositoryFailure {
      throw failure
    } catch {
      throw RepositoryFailure.unavailable
    }
  }

  public func taskID(forCanonicalURL canonicalURL: CanonicalURL) throws -> TaskID? {
    try database.read { db in
      guard let raw: String = try String.fetchOne(
        db,
        sql: "SELECT id FROM tasks WHERE canonicalization_version = 1 AND canonical_url = ?",
        arguments: [canonicalURL.value]
      ) else { return nil }
      return requiredID(raw)
    }
  }

  public func containsCanonicalURL(_ canonicalURL: CanonicalURL) throws -> Bool {
    try database.read { db in
      // Do not page through history rows for clipboard dedupe: this is the
      // authoritative versioned canonical key and remains exact at any size.
      //
      // 回收站里的不算「已捕获」：否则用户删掉的内容会被当成已在库，剪贴板
      // 重复检测静默跳过，重新抓取什么都不会发生。
      try Bool.fetchOne(
        db,
        sql: "SELECT EXISTS(SELECT 1 FROM tasks WHERE canonicalization_version = ? AND canonical_url = ? AND deleted_at_ms IS NULL)",
        arguments: [CanonicalURL.version, canonicalURL.value]
      ) ?? false
    }
  }

  public func taskID(matchingCanonicalURL canonicalURL: CanonicalURL) throws -> TaskID? {
    try database.read { db in
      guard let raw = try String.fetchOne(
        db,
        sql: "SELECT id FROM tasks WHERE canonicalization_version = ? AND canonical_url = ?",
        arguments: [CanonicalURL.version, canonicalURL.value]
      ) else { return nil }
      return TaskID(raw)
    }
  }

  public func existingTaskIDs(in taskIDs: Set<String>) throws -> Set<String> {
    guard !taskIDs.isEmpty else { return [] }
    return try database.read { db in
      Set(try String.fetchAll(db, sql: "SELECT id FROM tasks")).intersection(taskIDs)
    }
  }

  public func existingXTweetIDs(in tweetIDs: Set<String>) throws -> Set<String> {
    guard !tweetIDs.isEmpty else { return [] }
    return try database.read { db in
      let urls = try String.fetchAll(
        db,
        sql: """
          SELECT canonical_url FROM tasks
          WHERE canonicalization_version = ?
            AND (
              canonical_url LIKE 'https://x.com/%/status/%'
              OR canonical_url LIKE 'https://twitter.com/%/status/%'
            )
          """,
        arguments: [CanonicalURL.version]
      )
      return Set(urls.compactMap(XBookmarksSyncRequest.tweetID(fromCanonicalURL:))).intersection(tweetIDs)
    }
  }

  private func provenanceIsConsistent(
    _ provenance: CaptureDeliveryProvenance,
    with document: CapturedDocument
  ) -> Bool {
    guard provenance.semanticPayloadSHA256.count == 64,
          provenance.semanticPayloadSHA256.unicodeScalars.allSatisfy({
            (48...57).contains($0.value) || (97...102).contains($0.value)
          })
    else { return false }

    let suffix: String
    if let key = document.idempotencyKey {
      guard !key.isEmpty else { return false }
      suffix = "id:\(key)"
    } else {
      guard !document.requestID.isEmpty else { return false }
      suffix = "req:\(document.requestID)"
    }

    let expectedKey: String
    switch (document.origin, provenance.captureContractVersion) {
    case (.browserCapture, 1): expectedKey = "capture:v1:\(suffix)"
    case (.browserCapture, 2): expectedKey = "capture:v2:\(suffix)"
    // 用户笔记与手动链接、本机转写同属「非浏览器来源」，deliveryKey 由
    // `CaptureDeliveryIdentity.key(for document:)` 统一生成为 `manual:v1:*`。
    //
    // 漏掉这一行的后果不是报错信息不好看——是 default 分支直接 return false，
    // 落库以 stateConflict 失败，而 UI 上只表现为「点新建没有任何反应」。
    case (.manualLink, 1), (.localTranscription, 1), (.userNote, 1), (.pieceDraft, 1), (.work, 1),
         (.burnedInSubtitles, 1), (.localImport, 1):
      expectedKey = "manual:v1:\(suffix)"
    default: return false
    }
    return provenance.deliveryKey == expectedKey
  }

  public func createRun(_ command: CreateRunCommand) throws -> CreateRunResult {
    guard !command.idempotencyKey.isEmpty else { throw RepositoryFailure.invalidInput }
    do {
      return try database.write { db in
        if let row = try Row.fetchOne(db, sql: "SELECT * FROM runs WHERE idempotency_key = ?", arguments: [command.idempotencyKey]) {
          guard runMatches(row, command) else { throw RepositoryFailure.runIdempotencyConflict }
          return CreateRunResult(runID: requiredID(row["id"]), wasCreated: false)
        }
        guard try Int.fetchOne(db, sql: "SELECT 1 FROM content_snapshots WHERE task_id = ? AND id = ?", arguments: [command.taskID.rawValue, command.snapshotID.rawValue]) == 1 else { throw RepositoryFailure.notFound }
        if let parent = command.rerunOfRunID {
          guard let parentTask: String = try String.fetchOne(db, sql: "SELECT task_id FROM runs WHERE id = ?", arguments: [parent.rawValue]), parentTask == command.taskID.rawValue else { throw RepositoryFailure.invalidInput }
        }
        try db.execute(sql: """
          INSERT INTO runs (id, task_id, snapshot_id, idempotency_key, rerun_of_run_id, kind, target_language, status, created_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?)
          """, arguments: [command.runID.rawValue, command.taskID.rawValue, command.snapshotID.rawValue, command.idempotencyKey, command.rerunOfRunID?.rawValue, command.kind.rawValue, command.targetLanguage, command.createdAtMilliseconds])
        try db.execute(sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?", arguments: [command.createdAtMilliseconds, command.taskID.rawValue])
        return CreateRunResult(runID: command.runID, wasCreated: true)
      }
    } catch RepositoryFailure.unavailable {
      if let existing = try existingRun(command) { return existing }
      throw RepositoryFailure.unavailable
    }
  }

  public func markRunRunning(_ command: MarkRunRunningCommand) throws {
    return try database.write { db in
      try db.execute(sql: """
        UPDATE runs SET status = 'running', started_at_ms = ?, provider_profile_id = ?, provider_kind = ?,
          provider_base_url = ?, provider_api_mode = ?, model = ?
        WHERE id = ? AND status = 'queued'
        """, arguments: [command.startedAtMilliseconds, command.provider.profileID, command.provider.providerKind, command.provider.baseURL, command.provider.apiMode, command.provider.model, command.runID.rawValue])
      guard db.changesCount == 1 else { throw RepositoryFailure.invalidStateTransition }
    }
  }

  public func savePartialArtifact(_ command: SavePartialArtifactCommand) throws {
    guard !command.bodyText.isEmpty else { throw RepositoryFailure.invalidInput }
    try database.write { db in
      guard let statusRaw: String = try String.fetchOne(db, sql: "SELECT status FROM runs WHERE id = ?", arguments: [command.runID.rawValue]), RunStatus(rawValue: statusRaw) == .running else { throw RepositoryFailure.invalidStateTransition }
      try db.execute(sql: """
        INSERT INTO artifacts (id, run_id, content_format, completeness, body_text, created_at_ms, updated_at_ms)
        VALUES (?, ?, ?, 'partial', CAST(? AS TEXT), ?, ?)
        ON CONFLICT(run_id) DO UPDATE SET content_format = excluded.content_format, completeness = 'partial', body_text = excluded.body_text, updated_at_ms = excluded.updated_at_ms
        """, arguments: [command.artifactID.rawValue, command.runID.rawValue, command.contentFormat.rawValue, Data(command.bodyText.utf8), command.updatedAtMilliseconds, command.updatedAtMilliseconds])
    }
  }

  public func finishRun(_ command: FinishRunCommand) throws {
    guard command.status.isTerminal else { throw RepositoryFailure.invalidStateTransition }
    if command.status == .completed {
      guard command.artifact?.completeness == .complete, command.artifact?.bodyText.isEmpty == false else { throw RepositoryFailure.invalidInput }
    } else if command.artifact?.completeness == .complete { throw RepositoryFailure.invalidInput }

    try database.write { db in
      guard let statusRaw: String = try String.fetchOne(db, sql: "SELECT status FROM runs WHERE id = ?", arguments: [command.runID.rawValue]), let current = RunStatus(rawValue: statusRaw), current.canTransition(to: command.status) else { throw RepositoryFailure.invalidStateTransition }
      if let artifact = command.artifact {
        guard !artifact.bodyText.isEmpty else { throw RepositoryFailure.invalidInput }
        try db.execute(sql: """
          INSERT INTO artifacts (id, run_id, content_format, completeness, body_text, created_at_ms, updated_at_ms)
          VALUES (?, ?, ?, ?, CAST(? AS TEXT), ?, ?)
          ON CONFLICT(run_id) DO UPDATE SET content_format = excluded.content_format, completeness = excluded.completeness, body_text = excluded.body_text, updated_at_ms = excluded.updated_at_ms
          """, arguments: [artifact.id.rawValue, command.runID.rawValue, artifact.contentFormat.rawValue, artifact.completeness.rawValue, Data(artifact.bodyText.utf8), command.finishedAtMilliseconds, command.finishedAtMilliseconds])
      }
      try database.dependencies.beforeTerminalCommit()
      try db.execute(sql: """
        UPDATE runs SET status = ?, finished_at_ms = ?, failure_code = ?, failure_retryable = ?,
          input_tokens = ?, output_tokens = ?, total_tokens = ?, cost_amount_micros = ?, cost_currency_code = ?
        WHERE id = ? AND status IN ('queued', 'running')
        """, arguments: [command.status.rawValue, command.finishedAtMilliseconds, command.failureCode, command.failureRetryable, command.usageCost.inputTokens, command.usageCost.outputTokens, command.usageCost.totalTokens, command.usageCost.costAmountMicros, command.usageCost.costCurrencyCode, command.runID.rawValue])
      guard db.changesCount == 1 else { throw RepositoryFailure.invalidStateTransition }
    }
  }

  public func recoverInterruptedRuns(at milliseconds: Int64) throws -> Int {
    try database.write { db in
      try db.execute(sql: "UPDATE runs SET status = 'interrupted', finished_at_ms = ?, failure_code = 'APP_INTERRUPTED', failure_retryable = 1 WHERE status IN ('queued', 'running')", arguments: [milliseconds])
      return db.changesCount
    }
  }

  /// 「这条有总结了吗」的**唯一**判据：存在一次 `summarize` 运行，跑完了，
  /// 而且真的落下了产物。
  ///
  /// 三个条件缺一不可，而旧实现两处各缺一个，方向还相反：
  ///
  /// - 「待总结」原来问的是「有没有任何一次成功运行带产物」。翻译也是一次运行，
  ///   所以**翻译过一次的条目就从「待总结」里消失了**——而它一句总结都没有。
  ///   这是最难发现的一种：列表少了一条，没有任何提示。
  /// - 行上的总结徽标原来问的是「有没有 summarize 跑完」，不看产物。跑完但产物
  ///   为空（模型返回空、写入中断）时徽标照亮，点进去什么都没有。
  ///
  /// 收成一份，两处都指向它，口径不可能再分叉。

  /// 当前视频的转写快照判据（与 `VideoTranscriptScope.isCurrentVideoTranscript` 同一规则）。
  ///
  /// 同一链接重抓后作者可能换掉视频：旧视频的转写还在库里，但它不是当前视频的稿子。
  /// SQL 侧只认「序号大于引入当前视频那份快照」的转写；同一快照重下高清、同一内容哈希
  /// 重复保存都不算换视频；旧数据没把媒体绑到快照时按落库时间兜底。
  ///
  /// `alias` 是 `content_snapshots` 的别名；调用方的 tasks 别名必须是 `t`。
  static func currentVideoTranscriptCondition(_ alias: String) -> String {
    let latestCreatedAt = """
      SELECT latest.created_at_ms FROM media_assets latest
      WHERE latest.task_id = t.id
      ORDER BY latest.created_at_ms DESC, latest.id DESC LIMIT 1
      """
    let latestSHA = """
      SELECT latest.content_sha256 FROM media_assets latest
      WHERE latest.task_id = t.id
      ORDER BY latest.created_at_ms DESC, latest.id DESC LIMIT 1
      """
    let introducingSequence = """
      SELECT intro.sequence FROM media_assets latest
      INNER JOIN content_snapshots intro ON intro.id = latest.snapshot_id
      WHERE latest.task_id = t.id
      ORDER BY latest.created_at_ms DESC, latest.id DESC LIMIT 1
      """
    return """
      \(alias).source_kind = 'local_transcription'
      AND trim(\(alias).body_text) <> ''
      AND (
        NOT EXISTS (SELECT 1 FROM media_assets cm WHERE cm.task_id = t.id)
        OR NOT EXISTS (
          SELECT 1 FROM media_assets other
          WHERE other.task_id = t.id AND other.content_sha256 <> (\(latestSHA))
        )
        OR (
          (\(introducingSequence)) IS NOT NULL
          AND \(alias).sequence > (\(introducingSequence))
        )
        OR (
          (\(introducingSequence)) IS NULL
          AND \(alias).captured_at_ms >= (\(latestCreatedAt))
        )
      )
    """
  }

  /// `EXISTS` 包一层：任一快照满足「当前视频的转写」。
  static func currentVideoTranscriptSQL(_ alias: String = "s", extraConditions: String = "") -> String {
    """
    EXISTS (SELECT 1 FROM content_snapshots \(alias)
      WHERE \(alias).task_id = t.id
        AND \(currentVideoTranscriptCondition(alias))
        \(extraConditions))
    """
  }

  /// 有本机转写（机器听写稿）、还没有模型校对稿的条目。两张子查询都走 content_snapshots 的 task_id 索引。
  ///
  /// 只数有内容可校的（2026-10-04）：没人说话的音视频听写出「00:00 you」「02:11 我」这种一个词，
  /// 原来也算「待校对」，批量校对会把这个词发给模型。12 个字符以内（时间码加一两个字）不算。
  /// 换过视频后，旧视频的稿子和旧的校对稿都不算：当前视频要有机器稿、且这份机器稿还没校对。
  static let untidiedTranscriptSQL = """
    \(currentVideoTranscriptSQL(
      extraConditions: "AND s.capture_method <> 'openai_compatible_chat_tidy' AND s.character_count > 12"
    ))
    AND NOT EXISTS (SELECT 1 FROM content_snapshots s2 WHERE s2.task_id = t.id
      AND s2.capture_method = 'openai_compatible_chat_tidy'
      AND \(currentVideoTranscriptCondition("s2")))
    """

  /// 带音视频、当前视频还没有文字稿（本机或在线转写都算）的条目（侧栏「待转写」）。
  /// 看的是有没有当前视频的转写快照，不看 media_assets 的状态字段：旧数据里有转写好了状态仍是 none 的。
  static let untranscribedMediaSQL = """
    EXISTS (SELECT 1 FROM media_assets m WHERE m.task_id = t.id)
    AND NOT \(currentVideoTranscriptSQL())
    """

  static let completedSummarySQL = """
    SELECT 1
    FROM runs summary_run
    INNER JOIN artifacts summary_artifact ON summary_artifact.run_id = summary_run.id
    WHERE summary_run.task_id = t.id
      AND summary_run.kind = 'summarize'
      AND summary_run.status = 'completed'
    """

  public func historyPage(limit: Int, after cursor: HistoryPageCursor?) throws -> HistoryPage {
    try historyPage(limit: limit, after: cursor, filter: .none)
  }

  public func historyPage(limit: Int, after cursor: HistoryPageCursor?, filter: HistoryListFilter) throws -> HistoryPage {
    let bounded = min(max(limit, 1), 200)
    return try database.read { db in
      // 合集（Migration024）：只看这个合集里的，按合集里的顺序排，不按时间。
      // 合集 id 是校验过的 UUID，直接内联进 JOIN——JOIN 写在 WHERE 之前，占位参数
      // 却是按谓词顺序拼的，放参数会错位（理由同 usedTagSQL）。
      let collectionID = filter.collectionID
      // 回收站永远按删除时间（写在 updated_at_ms 上）排，见 listPredicates。
      let ordersBySavedTime = filter.ordersBySavedTime && !filter.scope.isTrashOnly && collectionID == nil
      // created_at_ms 在建表时就是 NOT NULL，不需要 COALESCE；包一层函数反而用不上索引。
      let orderColumn = ordersBySavedTime ? "t.created_at_ms" : "t.updated_at_ms"
      let built = try listPredicates(
        filter: filter, cursor: cursor, ordersBySavedTime: ordersBySavedTime, orderColumn: orderColumn
      )
      let predicates = built.predicates
      var arguments = built.arguments
      let collectionJoin = collectionID.map {
        "INNER JOIN collection_items ci ON ci.task_id = t.id AND ci.collection_id = '\($0.rawValue)'"
      } ?? ""
      let collectionPositionColumn = collectionID == nil ? "" : "ci.position AS collection_position,"
      let orderClause = collectionID == nil
        ? "\(orderColumn) DESC, t.id DESC"
        : "ci.position ASC, t.id ASC"
      let predicate = predicates.isEmpty ? "" : "WHERE \(predicates.joined(separator: " AND "))"
      // 搜索的第一页顺带数一次命中总数：谓词只引用 t 和子查询，和下面同一套条件。
      // 只在搜索时数——浏览时侧栏已有计数，不必每次翻列表都多扫一遍。
      let totalCount: Int? = (cursor == nil && !filter.searchText.isEmpty)
        ? try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks t \(collectionJoin) \(predicate)", arguments: arguments)
        : nil
      arguments += [bounded]
      let rows = try Row.fetchAll(db, sql: """
        SELECT t.id, t.canonical_url, t.updated_at_ms, t.created_at_ms, t.is_favorite,
          \(collectionPositionColumn)
          es.title AS title,
          es.source_label AS source_label,
          CASE WHEN es.body_text IS NULL THEN NULL ELSE substr(CAST(es.body_text AS BLOB), 1, 8192) END AS source_body_utf8,
          r.kind, r.status, r.model, COALESCE(r.finished_at_ms, r.started_at_ms, r.created_at_ms) AS latest_run_at_ms,
          r.input_tokens, r.output_tokens, r.total_tokens, r.cost_amount_micros, r.cost_currency_code,
          CASE WHEN a.body_text IS NULL THEN NULL ELSE substr(CAST(a.body_text AS BLOB), 1, 960) END AS artifact_preview_utf8,
          (\(Self.currentVideoTranscriptSQL())) AS has_transcript,
          -- 这条抓进来时带没带视频。`capture_contract_version = 2` 是持久信号；
          -- 签名播放地址本身从不入库，所以不能靠「有没有可播地址」判断。
          -- 已保存到本地的视频走 media_assets，两者取并集。
          (
            EXISTS(SELECT 1 FROM capture_deliveries cd WHERE cd.task_id = t.id AND cd.capture_contract_version = 2)
            OR EXISTS(SELECT 1 FROM media_assets ma WHERE ma.task_id = t.id)
          ) AS has_media,
          EXISTS(SELECT 1 FROM media_assets fm WHERE fm.task_id = t.id AND fm.transcription_status = 'failed') AS transcription_failed,
          EXISTS(\(Self.completedSummarySQL)) AS has_summary,
          EXISTS(SELECT 1 FROM task_mind_maps mm WHERE mm.task_id = t.id) AS has_mind_map,
          (
            SELECT group_concat(display_name, char(31)) FROM (
              SELECT tag.display_name FROM task_tags tt
              INNER JOIN tags tag ON tag.id = tt.tag_id
              WHERE tt.task_id = t.id
              ORDER BY tt.created_at_ms, tag.id
            )
          ) AS tag_names
        FROM tasks t
        \(collectionJoin)
        LEFT JOIN content_snapshots es ON es.task_id = t.id AND es.id = (
          COALESCE(
            (
              -- A completion may reuse an older source snapshot with identical
              -- text. In that case the evidence, not sequence, makes it the
              -- effective list/search snapshot. A newly created transcription
              -- still falls back to source metadata so author/platform do not
              -- disappear from the sidebar.
              --
              -- 派生层清单在 SQL 里只能手写一份，改动必须与 Swift 侧的
              -- `LayeredSourceDocument.derivedKinds` 同步。漏掉一种的后果实测
              -- 过：画面字幕成了「有效快照」，侧边栏的平台标签变成「画面字幕」，
              -- 作者和发布时间一起消失。
              SELECT CASE
                WHEN effective_snapshot.source_kind NOT IN ('local_transcription', 'burned_in_subtitles')
                THEN latest_evidence.snapshot_id
                ELSE NULL
              END
              FROM (
                SELECT snapshot_id, attempt_generation, id
                FROM task_transcription_evidence
                WHERE task_id = t.id
                UNION ALL
                SELECT snapshot_id, attempt_generation, id
                FROM media_transcription_evidence
                WHERE task_id = t.id
                ORDER BY attempt_generation DESC, id DESC
                LIMIT 1
              ) latest_evidence
              INNER JOIN content_snapshots effective_snapshot
                ON effective_snapshot.id = latest_evidence.snapshot_id
            ),
            (
              SELECT s.id
              FROM content_snapshots s
              -- 同上：必须排除**所有**派生层，不只是听写。
              WHERE s.task_id = t.id AND s.source_kind NOT IN ('local_transcription', 'burned_in_subtitles')
              ORDER BY s.sequence DESC
              LIMIT 1
            )
          )
        )
        LEFT JOIN runs r ON r.id = (SELECT id FROM runs WHERE task_id = t.id ORDER BY created_at_ms DESC, id DESC LIMIT 1)
        LEFT JOIN artifacts a ON a.run_id = r.id
        \(predicate)
        ORDER BY \(orderClause) LIMIT ?
        """, arguments: arguments)
      let projections = try rows.map(historyRow)
      let lastPosition: Int64? = collectionID == nil ? nil : rows.last?["collection_position"]
      let next = projections.count == bounded ? projections.last.map {
        HistoryPageCursor(
          updatedAtMilliseconds: $0.updatedAtMilliseconds,
          taskID: $0.taskID,
          savedAtMilliseconds: ordersBySavedTime ? ($0.createdAtMilliseconds ?? $0.updatedAtMilliseconds) : nil,
          collectionPosition: lastPosition
        )
      } : nil
      return HistoryPage(rows: projections, nextCursor: next, totalCount: totalCount)
    }
  }

  /// 列表的 WHERE 条件。`historyPage` 和 `formCounts` 共用同一套，菜单里的条数和点进去的列表
  /// 才是同一个口径（2026-10-12（Syc 定）：「形式」挪到列头菜单）。
  private func listPredicates(
    filter: HistoryListFilter,
    cursor: HistoryPageCursor?,
    ordersBySavedTime: Bool,
    orderColumn: String
  ) throws -> (predicates: [String], arguments: StatementArguments) {
    var arguments: StatementArguments = []
    var predicates: [String] = []
    // 回收站是唯一「反过来看」的作用域：其余每一个都要求没被删。
    //
    // 判定放在最前面且**无条件**加进去，不跟着任何分支走：漏一条分支的表现是
    // 「删掉的东西在某个筛选下又冒出来了」，而那种 bug 只有用户自己会撞上。
    //
    // 回收站按删除时间倒序。`moveToTrash` 会把 `updated_at_ms` 一并写成删除时刻，
    // 所以这里沿用同一个 `updated_at_ms DESC` 排序和同一套游标，不需要第二种
    // 分页逻辑——两个值在回收站里恒等。
    if filter.scope.isTrashOnly {
      predicates.append("t.deleted_at_ms IS NOT NULL")
    } else {
      predicates.append("t.deleted_at_ms IS NULL")
      // 过去没写字的每日笔记只在显示层藏起来，数据不动（见 hiddenEmptyDailyNoteSQL）。
      predicates.append("NOT \(Self.hiddenEmptyDailyNoteSQL(tableAlias: "t"))")
    }
    let collectionID = filter.collectionID
    if let cursor {
      if collectionID != nil {
        // 合集按位置翻页；拿别的列表的游标来翻合集，位置对不上，按无效输入拒绝。
        guard let position = cursor.collectionPosition else { throw RepositoryFailure.invalidInput }
        predicates.append("(ci.position > ? OR (ci.position = ? AND t.id > ?))")
        arguments += [position, position, cursor.taskID.rawValue]
      } else {
        let value = ordersBySavedTime ? (cursor.savedAtMilliseconds ?? cursor.updatedAtMilliseconds) : cursor.updatedAtMilliseconds
        predicates.append("(\(orderColumn) < ? OR (\(orderColumn) = ? AND t.id < ?))")
        arguments += [value, value, cursor.taskID.rawValue]
      }
    }
    if !filter.tagNormalizedNames.isEmpty {
      let placeholders = Array(repeating: "?", count: filter.tagNormalizedNames.count).joined(separator: ", ")
      predicates.append("""
        t.id IN (
          SELECT tt.task_id
          FROM task_tags tt
          INNER JOIN tags tag ON tag.id = tt.tag_id
          WHERE tag.normalized_name IN (\(placeholders))
          GROUP BY tt.task_id
          HAVING COUNT(DISTINCT tag.normalized_name) = ?
        )
        """)
      for tagName in filter.tagNormalizedNames {
        arguments += [tagName]
      }
      arguments += [filter.tagNormalizedNames.count]
    }
    if !filter.hosts.isEmpty {
      let placeholders = Array(repeating: "?", count: filter.hosts.count).joined(separator: ", ")
      predicates.append("t.normalized_host IN (\(placeholders))")
      for host in filter.hosts { arguments += [host] }
    }
    if let creatorID = filter.creatorID {
      predicates.append("""
        EXISTS (
          SELECT 1 FROM creator_works cw
          WHERE cw.task_id = t.id AND cw.creator_id = ?
        )
        """)
      arguments += [creatorID.rawValue]
    }
    // 笔记是独立区域：除了 `.notes` 自己，其余作用域一律把它排除。
    //
    // 抓来的资料和自己写的东西混在一张列表里，找素材时会被自己的草稿打断，
    // 写东西时又要在一堆网页里翻。底层仍共用同一张表，所以标签、搜索、导出
    // 照常可用——分开的只是「看到什么」。
    //
    // 判定改读 `tasks.content_kind`（Migration021 物化的列），语义与原来的前缀
    // LIKE 逐条等价，但换成了索引可用的等值比较。
    let notePredicate = "t.content_kind = '\(TaskClassificationSQL.noteKind)'"
    // 稿件是「过程」,比笔记藏得更深:除了 `.drafts` 自己,任何作用域都不显示它,
    // **搜索也不例外**。半成品被搜出来会和成品混在一起,而用户搜的是「我写过的
    // 那句话」,他要的是笔记或成品,不是某件创作中途的一版草稿。
    let draftPredicate = "t.content_kind = '\(TaskClassificationSQL.draftKind)'"
    let workPredicate = "t.content_kind = '\(TaskClassificationSQL.workKind)'"
    if filter.scope.isTrashOnly {
      // 回收站不按内容类型分区：删掉的笔记、稿件、成品、抓取记录都在同一个
      // 地方找回来。按类型再分一次，等于要求用户先想起「我删的那个是笔记还是
      // 网页」——而他记得的只有「刚才手滑了」。
    } else if filter.scope.isDraftsOnly {
      predicates.append(draftPredicate)
    } else if filter.scope.isWorksOnly {
      predicates.append(workPredicate)
    } else {
      predicates.append("t.content_kind <> '\(TaskClassificationSQL.draftKind)'")
      // 成品和笔记同样待遇:浏览时归自己那一区,搜索时可达——
      // 它是「我做出来的东西」,正是用户搜索时最想找到的。
      if filter.scope.isNotesOnly {
        predicates.append(notePredicate)
      } else if filter.searchText.isEmpty && filter.includesNotes {
        // 「全部 / 自有 / 外部」和按标签、形式筛选都要看到笔记与作品：它们也是记录。
        predicates.append("t.content_kind IN ('\(TaskClassificationSQL.captureKind)', '\(TaskClassificationSQL.noteKind)', '\(TaskClassificationSQL.workKind)')")
      } else if filter.searchText.isEmpty {
        // 浏览态只剩「抓来的资料」，三条排除合成一条等值判定。
        predicates.append("t.content_kind = '\(TaskClassificationSQL.captureKind)'")
      }
    }
    // 搜索时不排除笔记：分区是为了「浏览时互不打扰」，而搜索恰恰是用户
    // 想不起来东西在哪才用的。要求他先答对「这句话我是写在笔记里还是存的
    // 网页」才肯给结果，等于把搜索最该解决的问题反过来当成前提。
    switch filter.scope {
    case .all, .notes, .drafts, .works, .trash:
      break
    case .favorite:
      predicates.append("t.is_favorite = 1")
    case .own:
      predicates.append(TaskClassificationSQL.ownSQL(tableAlias: "t"))
    case .external:
      predicates.append("NOT \(TaskClassificationSQL.ownSQL(tableAlias: "t"))")
    case .recent:
      // 「最近」按**保存时间**算，不按更新时间。
      //
      // 原来用的是 `updated_at_ms`，而那个值会被总结、翻译、改标题、加标签、
      // 收藏——甚至自动补标签——推到当下。结果是：去年存的一篇今天总结了一下，
      // 它就出现在「最近」里，而用户心里的「最近」只有一个意思：最近存进来的。
      predicates.append("t.created_at_ms >= (unixepoch('now') - 604800) * 1000")
    case .untidied:
      predicates.append(Self.untidiedTranscriptSQL)
    case .untranscribed:
      predicates.append(Self.untranscribedMediaSQL)
    case .unsummarized:
      predicates.append("NOT EXISTS (\(Self.completedSummarySQL))")
      // 自己写的备忘录、录音不是「待总结的文章」。
      if !filter.includesArchivesInScopes {
        predicates.append("t.normalized_host NOT IN (\(LocalImportSource.archiveHostsSQLList))")
      }
    }
    if let form = filter.form {
      // 形式名是枚举常量，直接内联，不占位置参数（理由同 usedTagSQL）。
      predicates.append("(\(TaskClassificationSQL.formSQL(tableAlias: "t"))) = '\(form.rawValue)'")
    }
    if filter.excludesUsed {
      predicates.append("NOT EXISTS (\(Self.usedTagSQL))")
    }
    if let only = filter.onlyTaskIDs {
      if only.isEmpty {
        predicates.append("0")
      } else {
        predicates.append("t.id IN (\(Array(repeating: "?", count: only.count).joined(separator: ",")))")
        for id in only { arguments += [id.rawValue] }
      }
    }
    if !filter.searchText.isEmpty {
      let pattern = "%\(escapedLikePattern(filter.searchText))%"
      // 正文与标签也要能搜到。
      //
      // 原来只搜链接、标题、来源标签——「我记得有篇讲盲派格局的」找不回来，
      // 因为那篇标题里根本没有「盲派」。条目一多，搜不到正文等于搜索废掉。
      //
      // 作者不必单独加一列：抓取时写进正文 frontmatter 的 `author:` 行，
      // 搜正文自然覆盖。多加一个判定只会多一次扫描而不多命中任何东西。
      //
      // 正文和产物走 FTS5 trigram 索引（Migration022），不再对 5.3MB 文本逐字
      // LIKE。trigram 的 MATCH 语义就是「包含这个子串」，和旧 LIKE 一致；三元组
      // 建不起来的短词（1-2 个字）退回 LIKE 全扫。
      //
      // 覆盖面比旧实现**大一层**：旧查询只搜「有效快照」，而有效快照的定义排除了
      // 转写稿和画面字幕，于是视频里说过的话永远搜不到。这里按快照逐条入索引。
      let tagPredicate = """
        EXISTS (
            SELECT 1 FROM task_tags stt
            INNER JOIN tags stg ON stg.id = stt.tag_id
            WHERE stt.task_id = t.id
              AND (
                stg.display_name LIKE ? ESCAPE '\\'
                OR stg.normalized_name LIKE ? ESCAPE '\\'
              )
          )
        """
      if filter.searchText.unicodeScalars.count >= Migration022.minimumTrigramLength {
        // `IN (子查询)` 而不是相关子查询：FTS 只跑一次，结果物化成临时索引，
        // 再和 tasks 对 id。写成 `EXISTS (... AND m.task_id = t.id)` 会退化成
        // 每条 task 跑一次 MATCH。
        predicates.append("""
          (
            t.canonical_url LIKE ? ESCAPE '\\'
            OR t.id IN (
              SELECT m.task_id
              FROM task_search
              INNER JOIN task_search_map m ON m.rowid_value = task_search.rowid
              WHERE task_search MATCH ?
            )
            OR \(tagPredicate)
          )
          """)
        arguments += [pattern, ftsSubstringPhrase(filter.searchText), pattern, pattern]
      } else {
        // 退回路径的覆盖面和 FTS 路径保持一致（同样按快照逐条看、同样包含
        // 转写稿），否则「搜两个字」和「搜三个字」会给出口径不同的结果。
        predicates.append("""
          (
            t.canonical_url LIKE ? ESCAPE '\\'
            OR EXISTS (
              SELECT 1 FROM content_snapshots ss
              WHERE ss.task_id = t.id
                AND (
                  COALESCE(ss.title, '') LIKE ? ESCAPE '\\'
                  OR ss.source_label LIKE ? ESCAPE '\\'
                  OR ss.body_text LIKE ? ESCAPE '\\'
                )
            )
            OR \(tagPredicate)
            OR EXISTS (
              -- 总结、翻译、整理稿也要能搜到：记住的常常是总结里的一句话，
              -- 而不是原文的措辞。
              --
              -- 用 EXISTS 遍历这条目的全部产物，而不是复用外面那个 `a`——
              -- 那个只 JOIN 最近一次运行，先总结后翻译时搜总结就会漏。
              SELECT 1 FROM runs sr
              INNER JOIN artifacts sa ON sa.run_id = sr.id
              WHERE sr.task_id = t.id
                AND sa.body_text LIKE ? ESCAPE '\\'
            )
          )
          """)
        arguments += [pattern, pattern, pattern, pattern, pattern, pattern, pattern]
      }
    }
    return (predicates, arguments)
  }

  /// 列头「显示」菜单：在当前侧栏选择下（不看已选的形式）每种形式各几条。只在这一组里数，
  /// 不是全库：选了「外部 → X」，菜单里的「视频 46」点进去就是 46 条（2026-10-12（Syc 定））。
  public func formCounts(filter: HistoryListFilter) throws -> [HistoryNavigationForm] {
    let unformed = filter.replacingForm(nil)
    return try database.read { db in
      let built = try listPredicates(
        filter: unformed, cursor: nil, ordersBySavedTime: false, orderColumn: "t.updated_at_ms"
      )
      let collectionJoin = unformed.collectionID.map {
        "INNER JOIN collection_items ci ON ci.task_id = t.id AND ci.collection_id = '\($0.rawValue)'"
      } ?? ""
      let predicate = built.predicates.isEmpty ? "" : "WHERE \(built.predicates.joined(separator: " AND "))"
      let counts = try Row.fetchAll(db, sql: """
        SELECT \(TaskClassificationSQL.formSQL(tableAlias: "t")) AS form, COUNT(*) AS count
        FROM tasks t \(collectionJoin) \(predicate) GROUP BY form
        """, arguments: built.arguments).reduce(into: [String: Int]()) { result, row in
          let form: String = row["form"] ?? ""
          result[form] = row["count"]
        }
      return ContentForm.allCases.compactMap { form -> HistoryNavigationForm? in
        guard let count = counts[form.rawValue], count > 0 else { return nil }
        return .init(form: form, count: count)
      }
    }
  }

  /// 条目 `t` 是否带「已使用」标签。标签名是常量，直接内联，不占位置参数——
  /// `historyPage` 的谓词与参数按顺序拼接，在 switch 里插参数容易错位。
  static var usedTagSQL: String {
    let name = MaterialCatalog.usedTagNormalizedName.replacingOccurrences(of: "'", with: "''")
    return """
      SELECT 1 FROM task_tags used_tt
      INNER JOIN tags used_tag ON used_tag.id = used_tt.tag_id
      WHERE used_tt.task_id = t.id AND used_tag.normalized_name = '\(name)'
      """
  }

  public func navigationCounts() throws -> HistoryNavigationCounts {
    try database.read { db in
      // 笔记是独立区域，所有"输入侧"的计数都要把它排除，否则「全部 10」里
      // 混着自己写的草稿，数字对不上用户在列表里看到的东西。
      //
      // 判定全部落在 `tasks.content_kind` / `tasks.normalized_host` 上（Migration021
      // 物化的两列）。以前这九条查询各自现算前缀 LIKE 和那个几百字符的 host CASE，
      // 每开一次侧边栏就把 tasks 全表按行求值几十遍。
      // 放进回收站的一律不计数：数字和列表必须说同一件事，否则「全部 10」点进去
      // 只有 8 条，用户会以为列表坏了。
      let isLive = "deleted_at_ms IS NULL"
      // 过去没写字的每日笔记，列表不显示，计数也不算（和 historyPage 同一条判定）。
      let isNote = "\(isLive) AND content_kind = '\(TaskClassificationSQL.noteKind)' AND NOT \(Self.hiddenEmptyDailyNoteSQL(tableAlias: "tasks"))"
      let isWork = "\(isLive) AND content_kind = '\(TaskClassificationSQL.workKind)'"
      // 「抓来的资料」= 既不是笔记也不是稿件也不是成品。以前要三条 NOT 叠起来，
      // 现在是一次等值比较，而且走 idx_tasks_kind_order。
      let isCaptured = "\(isLive) AND content_kind = '\(TaskClassificationSQL.captureKind)'"
      let notes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(isNote)") ?? 0
      let works = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(isWork)") ?? 0
      let all = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(isCaptured)") ?? 0
      // 「最近」= 最近 7 天**存进来的**，与列表同一口径（见 historyPage 里的注释）。
      let recent = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM tasks WHERE \(isCaptured) AND created_at_ms >= (unixepoch('now') - 604800) * 1000"
      ) ?? 0
      let unsummarized = try Int.fetchOne(db, sql: """
        SELECT COUNT(*)
        FROM tasks t
        WHERE \(isCaptured) AND NOT EXISTS (\(Self.completedSummarySQL))
          AND t.normalized_host NOT IN (\(LocalImportSource.archiveHostsSQLList))
        """) ?? 0
      let untidied = try Int.fetchOne(db, sql: """
        SELECT COUNT(*) FROM tasks t
        WHERE t.deleted_at_ms IS NULL AND t.content_kind = '\(TaskClassificationSQL.captureKind)' AND \(Self.untidiedTranscriptSQL)
        """) ?? 0
      let untranscribedRow = try Row.fetchOne(db, sql: """
        SELECT COUNT(*) AS n,
          COALESCE(SUM(CASE WHEN failed THEN 0 ELSE (SELECT MAX(m.duration_seconds) FROM media_assets m WHERE m.task_id = t.id) END), 0) AS seconds,
          COALESCE(SUM(failed), 0) AS failed
        FROM (SELECT t.*, EXISTS(SELECT 1 FROM media_assets fm WHERE fm.task_id = t.id AND fm.transcription_status = 'failed') AS failed
              FROM tasks t) t
        WHERE t.deleted_at_ms IS NULL AND t.content_kind = '\(TaskClassificationSQL.captureKind)' AND \(Self.untranscribedMediaSQL)
        """)
      let untranscribed: Int = untranscribedRow?["n"] ?? 0
      let untranscribedSeconds: Double = untranscribedRow?["seconds"] ?? 0
      let untranscribedFailed: Int = untranscribedRow?["failed"] ?? 0
      let favorite = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE \(isCaptured) AND is_favorite = 1") ?? 0
      // 「全部」= 资料 + 笔记 + 作品；自有 + 外部 = 全部，数字能加得上。
      let isRecord = "t.deleted_at_ms IS NULL AND t.content_kind IN ('\(TaskClassificationSQL.captureKind)', '\(TaskClassificationSQL.noteKind)', '\(TaskClassificationSQL.workKind)') AND NOT \(Self.hiddenEmptyDailyNoteSQL(tableAlias: "t"))"
      let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks t WHERE \(isRecord)") ?? 0
      let own = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM tasks t WHERE \(isRecord) AND \(TaskClassificationSQL.ownSQL(tableAlias: "t"))"
      ) ?? 0
      let ownLocalFiles = try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM tasks t WHERE \(isRecord) AND t.normalized_host = '\(LocalImportSource.files.rawValue)' AND \(TaskClassificationSQL.ownSQL(tableAlias: "t"))"
      ) ?? 0
      // 「自有 / 外部」各自按来源分组（2026-10-12（Syc 定）：「来源」并进归属）。和 `own`
      // 同一个口径（isRecord + ownSQL），子项加起来才等于上面那一行；笔记、作品带着合成 host 一起数。
      var ownPlatforms: [HistoryNavigationPlatform] = []
      var externalPlatforms: [HistoryNavigationPlatform] = []
      for row in try Row.fetchAll(db, sql: """
        SELECT t.normalized_host AS host, \(TaskClassificationSQL.ownSQL(tableAlias: "t")) AS is_own, COUNT(*) AS count
        FROM tasks t WHERE \(isRecord) AND t.normalized_host <> ''
        GROUP BY t.normalized_host, is_own
        ORDER BY count DESC, host COLLATE NOCASE ASC
        """) {
        let host: String = row["host"] ?? ""
        let isOwn: Bool = row["is_own"] ?? false
        let count: Int = row["count"] ?? 0
        guard !host.isEmpty, count > 0 else { continue }
        if isOwn { ownPlatforms.append(.init(host: host, count: count)) }
        else { externalPlatforms.append(.init(host: host, count: count)) }
      }
      let formCounts = try Row.fetchAll(db, sql: """
        SELECT \(TaskClassificationSQL.formSQL(tableAlias: "t")) AS form, COUNT(*) AS count
        FROM tasks t WHERE \(isRecord) GROUP BY form
        """).reduce(into: [String: Int]()) { result, row in
          let form: String = row["form"] ?? ""
          result[form] = row["count"]
        }
      let forms = ContentForm.allCases.compactMap { form -> HistoryNavigationForm? in
        guard let count = formCounts[form.rawValue], count > 0 else { return nil }
        return .init(form: form, count: count)
      }
      let trash = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE deleted_at_ms IS NOT NULL") ?? 0

      let platforms = try Row.fetchAll(db, sql: """
        SELECT t.normalized_host AS host, COUNT(*) AS count
        FROM tasks t
        WHERE t.normalized_host <> '' AND \(isCaptured)
        GROUP BY t.normalized_host
        ORDER BY count DESC, host COLLATE NOCASE ASC
        """).compactMap { row -> HistoryNavigationPlatform? in
          let host: String = row["host"] ?? ""
          let count: Int = row["count"]
          return host.isEmpty ? nil : .init(host: host, count: count)
        }
      let tags = try Row.fetchAll(db, sql: """
        SELECT tag.display_name, tag.normalized_name, COUNT(DISTINCT tt.task_id) AS count
        FROM tags tag
        INNER JOIN task_tags tt ON tt.tag_id = tag.id
        INNER JOIN tasks tsk ON tsk.id = tt.task_id AND tsk.deleted_at_ms IS NULL
          AND tsk.content_kind <> '\(TaskClassificationSQL.draftKind)'
        GROUP BY tag.id, tag.display_name, tag.normalized_name
        ORDER BY count DESC, tag.normalized_name COLLATE NOCASE ASC
        """).compactMap { row -> HistoryNavigationTag? in
          guard let tag = self.tag(row) else { return nil }
          let count: Int = row["count"]
          return .init(tag: tag, count: count)
        }
      let creatorCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM creators") ?? 0
      let pinnedCreators = try loadCreatorSummaries(
        db: db,
        sql: """
          SELECT \(Self.creatorSelectSQL)
          FROM creators c
          WHERE c.pinned_rank IS NOT NULL
          ORDER BY c.pinned_rank ASC, c.id ASC
          """,
        arguments: []
      )
      return .init(
        all: all, recent: recent, unsummarized: unsummarized, untidied: untidied, untranscribed: untranscribed, untranscribedSeconds: untranscribedSeconds, untranscribedFailed: untranscribedFailed, favorite: favorite,
        total: total, own: own, external: total - own, ownLocalFiles: ownLocalFiles,
        ownPlatforms: ownPlatforms, externalPlatforms: externalPlatforms, forms: forms, notes: notes, works: works,
        trash: trash, platforms: platforms, tags: tags, creatorCount: creatorCount, pinnedCreators: pinnedCreators
      )
    }
  }

  public func upsertCreator(_ command: UpsertCreatorCommand) throws -> CreatorSummary {
    try database.write { db in
      let id = CreatorID()
      try db.execute(
        sql: """
          INSERT INTO creators (
            id, platform, author_id, profile_url, display_name, avatar_url, pinned_rank, created_at_ms, updated_at_ms
          ) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?)
          ON CONFLICT(platform, author_id) DO UPDATE SET
            display_name = CASE
              WHEN excluded.display_name IS NOT NULL THEN excluded.display_name
              ELSE creators.display_name
            END,
            avatar_url = CASE
              WHEN excluded.avatar_url IS NOT NULL THEN excluded.avatar_url
              ELSE creators.avatar_url
            END,
            profile_url = excluded.profile_url,
            updated_at_ms = excluded.updated_at_ms
          """,
        arguments: [
          id.rawValue,
          command.identity.platform,
          command.identity.authorID,
          command.profileURL,
          command.displayName,
          command.avatarURL,
          command.nowMilliseconds,
          command.nowMilliseconds,
        ]
      )
      guard let creator = try loadCreatorSummary(
        db: db,
        platform: command.identity.platform,
        authorID: command.identity.authorID
      ) else {
        throw RepositoryFailure.integrityCheckFailed
      }
      return creator
    }
  }

  public func attachCreatorWork(creatorID: CreatorID, taskID: TaskID) throws {
    try database.write { db in
      try attachCreatorWorkLocked(db: db, creatorID: creatorID, taskID: taskID)
    }
  }

  public func attachCreatorWorks(creatorID: CreatorID, canonicalURLs: [String]) throws -> AttachCreatorWorksResult {
    try database.write { db in
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM creators WHERE id = ?", arguments: [creatorID.rawValue]) == 1 else {
        throw RepositoryFailure.notFound
      }
      var attached: [TaskID] = []
      var unmatched: [String] = []
      var seen = Set<String>()
      for raw in canonicalURLs {
        guard let canonical = try? CanonicalURL(raw) else {
          unmatched.append(raw)
          continue
        }
        guard seen.insert(canonical.value).inserted else { continue }
        guard let rawID: String = try String.fetchOne(
          db,
          sql: "SELECT id FROM tasks WHERE canonicalization_version = 1 AND canonical_url = ?",
          arguments: [canonical.value]
        ), let taskID = TaskID(rawID) else {
          unmatched.append(canonical.value)
          continue
        }
        try attachCreatorWorkLocked(db: db, creatorID: creatorID, taskID: taskID)
        attached.append(taskID)
      }
      return .init(attachedTaskIDs: attached, unmatchedCanonicalURLs: unmatched)
    }
  }

  public func setCreatorPinned(creatorID: CreatorID, pinned: Bool) throws {
    try database.write { db in
      guard let row = try Row.fetchOne(
        db,
        sql: "SELECT pinned_rank FROM creators WHERE id = ?",
        arguments: [creatorID.rawValue]
      ) else {
        throw RepositoryFailure.notFound
      }
      let currentRank: Int? = row["pinned_rank"]
      if pinned {
        if currentRank != nil { return }
        let count = try Int.fetchOne(
          db,
          sql: "SELECT COUNT(*) FROM creators WHERE pinned_rank IS NOT NULL"
        ) ?? 0
        guard count < CreatorDisplay.maximumPinnedCount else { throw RepositoryFailure.invalidInput }
        let used = Set(try Int.fetchAll(db, sql: "SELECT pinned_rank FROM creators WHERE pinned_rank IS NOT NULL"))
        guard let rank = (1...CreatorDisplay.maximumPinnedCount).first(where: { !used.contains($0) }) else {
          throw RepositoryFailure.invalidInput
        }
        try db.execute(
          sql: "UPDATE creators SET pinned_rank = ? WHERE id = ?",
          arguments: [rank, creatorID.rawValue]
        )
      } else if currentRank != nil {
        try db.execute(
          sql: "UPDATE creators SET pinned_rank = NULL WHERE id = ?",
          arguments: [creatorID.rawValue]
        )
      }
    }
  }

  public func creatorPage(limit: Int, after cursor: CreatorPageCursor?, searchText: String) throws -> CreatorPage {
    let bounded = min(max(limit, 1), 200)
    return try database.read { db in
      var arguments: StatementArguments = []
      var predicates: [String] = []
      if let cursor {
        let pinFlag = cursor.pinnedRank == nil ? 1 : 0
        predicates.append("""
          (
            CASE WHEN c.pinned_rank IS NULL THEN 1 ELSE 0 END > ?
            OR (
              CASE WHEN c.pinned_rank IS NULL THEN 1 ELSE 0 END = ?
              AND (
                (
                  c.pinned_rank IS NOT NULL AND ? IS NOT NULL AND (
                    c.pinned_rank > ?
                    OR (
                      c.pinned_rank = ?
                      AND (c.updated_at_ms < ? OR (c.updated_at_ms = ? AND c.id < ?))
                    )
                  )
                )
                OR (
                  c.pinned_rank IS NULL AND ? IS NULL AND (
                    c.updated_at_ms < ? OR (c.updated_at_ms = ? AND c.id < ?)
                  )
                )
              )
            )
          )
          """)
        arguments += [
          pinFlag,
          pinFlag,
          cursor.pinnedRank,
          cursor.pinnedRank ?? 0,
          cursor.pinnedRank ?? 0,
          cursor.updatedAtMilliseconds,
          cursor.updatedAtMilliseconds,
          cursor.creatorID.rawValue,
          cursor.pinnedRank,
          cursor.updatedAtMilliseconds,
          cursor.updatedAtMilliseconds,
          cursor.creatorID.rawValue,
        ]
      }
      let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
      if !query.isEmpty {
        predicates.append("""
          (
            IFNULL(c.display_name, '') LIKE ? ESCAPE '\\'
            OR c.author_id LIKE ? ESCAPE '\\'
            OR c.profile_url LIKE ? ESCAPE '\\'
          )
          """)
        let pattern = "%\(escapedLikePattern(query))%"
        arguments += [pattern, pattern, pattern]
      }
      let whereSQL = predicates.isEmpty ? "" : "WHERE " + predicates.joined(separator: " AND ")
      arguments += [bounded + 1]
      let rows = try loadCreatorSummaries(
        db: db,
        sql: """
          SELECT \(Self.creatorSelectSQL)
          FROM creators c
          \(whereSQL)
          ORDER BY (c.pinned_rank IS NULL) ASC, c.pinned_rank ASC, c.updated_at_ms DESC, c.id DESC
          LIMIT ?
          """,
        arguments: arguments
      )
      let page = Array(rows.prefix(bounded))
      let next: CreatorPageCursor? = rows.count > bounded
        ? page.last.map {
          .init(pinnedRank: $0.pinnedRank, updatedAtMilliseconds: $0.updatedAtMilliseconds, creatorID: $0.id)
        }
        : nil
      return .init(rows: page, nextCursor: next)
    }
  }

  public func deleteCreator(creatorID: CreatorID) throws {
    try database.write { db in
      // creator_works 对 creators 是 ON DELETE CASCADE，关联随博主一起清掉；
      // tasks 里的作品本身不动，用户仍能在资料库里找到它们。
      try db.execute(sql: "DELETE FROM creators WHERE id = ?", arguments: [creatorID.rawValue])
      guard db.changesCount > 0 else { throw RepositoryFailure.notFound }
    }
  }

  public func creator(id: CreatorID) throws -> CreatorSummary? {
    try database.read { db in
      try loadCreatorSummaries(
        db: db,
        sql: """
          SELECT \(Self.creatorSelectSQL)
          FROM creators c
          WHERE c.id = ?
          """,
        arguments: [id.rawValue]
      ).first
    }
  }

  public func detail(taskID: TaskID) throws -> HistoryDetailProjection {
    try database.read { db in try detail(db: db, taskID: taskID) }
  }

  public func exportProjection(taskID: TaskID) throws -> HistoryExportProjection {
    let value = try detail(taskID: taskID)
    return HistoryExportProjection(task: value.task, snapshots: value.snapshots, runs: value.runs, tags: value.tags)
  }

  public func allTags() throws -> [HistoryTag] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT tag.display_name, tag.normalized_name
        FROM tags tag
        WHERE EXISTS (SELECT 1 FROM task_tags tt WHERE tt.tag_id = tag.id)
        ORDER BY tag.normalized_name COLLATE NOCASE, tag.id
        """).compactMap(tag)
    }
  }

  public func addTags(_ rawNames: [String], to taskID: TaskID) throws -> [HistoryTag] {
    let candidates = HistoryTagNormalizer.normalizedTags(rawNames)
    return try database.write { db in
      try assignTags(candidates, to: taskID, db: db, createdAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
      return try tags(db: db, taskID: taskID)
    }
  }

  public func removeTag(normalizedName: String, from taskID: TaskID) throws {
    guard let requested = HistoryTagNormalizer.normalized(normalizedName) else { throw RepositoryFailure.invalidInput }
    try database.write { db in
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
        throw RepositoryFailure.notFound
      }
      try db.execute(sql: """
        DELETE FROM task_tags
        WHERE task_id = ?
          AND tag_id = (SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE)
        """, arguments: [taskID.rawValue, requested.normalizedName])
      try db.execute(sql: "DELETE FROM tags WHERE NOT EXISTS (SELECT 1 FROM task_tags WHERE task_tags.tag_id = tags.id)")
    }
  }

  // MARK: - 标签管理（2026-09-24）
  //
  // 系统标记（已使用、已归档、自有、外部）有各自的语义，MCP 与归属判断依赖它们，
  // 不允许在这里改名、合并或删除；也不允许把别的标签改成这些名字。

  private static func isSystemTag(_ normalizedName: String) -> Bool {
    MaterialCatalog.protectedTagNormalizedNames.contains(normalizedName.lowercased())
      || MaterialCatalog.protectedTagNormalizedNames.contains(normalizedName)
  }

  public func renameTag(normalizedName: String, to rawName: String) throws -> HistoryTag {
    guard
      let source = HistoryTagNormalizer.normalized(normalizedName),
      let target = HistoryTagNormalizer.normalized(rawName),
      !Self.isSystemTag(source.normalizedName), !Self.isSystemTag(target.normalizedName)
    else { throw RepositoryFailure.invalidInput }
    return try database.write { db in
      guard let sourceID = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [source.normalizedName]) else {
        throw RepositoryFailure.notFound
      }
      let occupied = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [target.normalizedName])
      if let occupied, occupied != sourceID {
        // 新名字已经是另一个标签：改名就是合并进去。
        try Self.moveTaskTags(from: sourceID, to: occupied, db: db)
        return try Self.tag(id: occupied, db: db)
      }
      // 同一个标签只改写法（大小写、空格）或换成全新的名字。
      try db.execute(
        sql: "UPDATE tags SET normalized_name = ?, display_name = ? WHERE id = ?",
        arguments: [target.normalizedName, target.name, sourceID]
      )
      return target
    }
  }

  public func mergeTags(_ sourceNormalizedNames: [String], into rawTarget: String) throws -> HistoryTag {
    guard
      let target = HistoryTagNormalizer.normalized(rawTarget), !Self.isSystemTag(target.normalizedName)
    else { throw RepositoryFailure.invalidInput }
    let sources = sourceNormalizedNames.compactMap { HistoryTagNormalizer.normalized($0)?.normalizedName }
    guard !sources.isEmpty, !sources.contains(where: Self.isSystemTag) else { throw RepositoryFailure.invalidInput }
    return try database.write { db in
      let now = Int64(Date().timeIntervalSince1970 * 1_000)
      let targetID: Int64
      if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [target.normalizedName]) {
        targetID = existing
      } else {
        try db.execute(
          sql: "INSERT INTO tags (normalized_name, display_name, created_at_ms) VALUES (?, ?, ?)",
          arguments: [target.normalizedName, target.name, now]
        )
        targetID = db.lastInsertedRowID
      }
      for source in sources {
        guard let sourceID = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [source]),
              sourceID != targetID else { continue }
        try Self.moveTaskTags(from: sourceID, to: targetID, db: db)
      }
      try db.execute(sql: "DELETE FROM tags WHERE NOT EXISTS (SELECT 1 FROM task_tags WHERE task_tags.tag_id = tags.id)")
      return try Self.tag(id: targetID, db: db)
    }
  }

  public func deleteTagEverywhere(normalizedName: String) throws -> Int {
    guard let tag = HistoryTagNormalizer.normalized(normalizedName), !Self.isSystemTag(tag.normalizedName) else {
      throw RepositoryFailure.invalidInput
    }
    return try database.write { db in
      guard let tagID = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [tag.normalizedName]) else {
        throw RepositoryFailure.notFound
      }
      try db.execute(sql: "DELETE FROM task_tags WHERE tag_id = ?", arguments: [tagID])
      let affected = db.changesCount
      try db.execute(sql: "DELETE FROM tags WHERE id = ?", arguments: [tagID])
      return affected
    }
  }

  /// 把挂在 `source` 上的条目改挂到 `target`（已挂着的不重复），再删掉 `source`。
  /// 换挂不会让条目的标签数变多，所以不受每条 10 个标签的上限影响。
  private static func moveTaskTags(from source: Int64, to target: Int64, db: Database) throws {
    try db.execute(sql: """
      INSERT OR IGNORE INTO task_tags (task_id, tag_id, created_at_ms)
      SELECT task_id, ?, created_at_ms FROM task_tags WHERE tag_id = ?
      """, arguments: [target, source])
    try db.execute(sql: "DELETE FROM task_tags WHERE tag_id = ?", arguments: [source])
    try db.execute(sql: "DELETE FROM tags WHERE id = ?", arguments: [source])
  }

  private static func tag(id: Int64, db: Database) throws -> HistoryTag {
    guard let row = try Row.fetchOne(db, sql: "SELECT display_name, normalized_name FROM tags WHERE id = ?", arguments: [id]) else {
      throw RepositoryFailure.notFound
    }
    return HistoryTag(name: row["display_name"], normalizedName: row["normalized_name"])
  }

  public func setFavorite(_ isFavorite: Bool, for taskID: TaskID) throws {
    try database.write { db in
      try db.execute(
        sql: "UPDATE tasks SET is_favorite = ? WHERE id = ?",
        arguments: [isFavorite ? 1 : 0, taskID.rawValue])
      // 收藏是纯用户标记，不动 updated_at_ms——否则收藏一下就把条目顶到「最近」最前，
      // 打乱按时间的阅读顺序。
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  public func deleteTask(taskID: TaskID) throws {
    let result = try deleteTasks(taskIDs: [taskID])
    guard result.deletedTaskIDs == [taskID] else { throw RepositoryFailure.notFound }
  }

  public func deleteTasks(taskIDs: Set<TaskID>) throws -> BatchDeleteResult {
    guard !taskIDs.isEmpty else { throw RepositoryFailure.invalidInput }
    let requested = taskIDs.sorted { $0.rawValue < $1.rawValue }
    return try database.write { db in
      var deleted: [TaskID] = []
      var failed: [TaskID] = []
      for taskID in requested {
        try db.execute(sql: "DELETE FROM tasks WHERE id = ?", arguments: [taskID.rawValue])
        if db.changesCount == 1 { deleted.append(taskID) }
        else { failed.append(taskID) }
      }
      try db.execute(sql: "DELETE FROM tags WHERE NOT EXISTS (SELECT 1 FROM task_tags WHERE task_tags.tag_id = tags.id)")
      try database.dependencies.beforeTerminalCommit()
      return BatchDeleteResult(
        requestedTaskIDs: requested,
        deletedTaskIDs: deleted,
        failedTaskIDs: failed
      )
    }
  }

  // MARK: - 回收站

  @discardableResult
  public func moveToTrash(taskIDs: Set<TaskID>) throws -> [TaskID] {
    guard !taskIDs.isEmpty else { throw RepositoryFailure.invalidInput }
    let now = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    return try database.write { db in
      var moved: [TaskID] = []
      for taskID in taskIDs.sorted(by: { $0.rawValue < $1.rawValue }) {
        // `updated_at_ms` 一并写成删除时刻，回收站因此可以沿用列表那套
        // 「按 updated_at_ms 倒序 + 同一个游标」的分页，不需要第二种分页逻辑。
        // 这也确实是一次修改，把它记成修改时间并不勉强。
        //
        // 已经在回收站里的不重新盖时间：重复调用不该把它的「删除时间」推到现在，
        // 否则 30 天自动清理会被反复推迟。
        try db.execute(
          sql: """
            UPDATE tasks SET deleted_at_ms = ?, updated_at_ms = ?
            WHERE id = ? AND deleted_at_ms IS NULL
            """,
          arguments: [now, now, taskID.rawValue]
        )
        // 影响 0 行 = 它已经在回收站里，或已经被 30 天清理掉。两者都不是
        // 「这次删掉了」，不能算进返回值：调用方看到的就是几行消失、计数却没变。
        if db.changesCount > 0 { moved.append(taskID) }
      }
      return moved
    }
  }

  @discardableResult
  public func restoreFromTrash(taskIDs: Set<TaskID>) throws -> [TaskID] {
    guard !taskIDs.isEmpty else { throw RepositoryFailure.invalidInput }
    let now = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    return try database.write { db in
      var restored: [TaskID] = []
      for taskID in taskIDs.sorted(by: { $0.rawValue < $1.rawValue }) {
        // 恢复后 `updated_at_ms` 记成此刻：刚捞回来的东西出现在列表最前面，
        // 用户一眼就能确认「它回来了」。`created_at_ms`（保存时间）不动，
        // 所以「最近」的口径不会被恢复动作污染。
        try db.execute(
          sql: """
            UPDATE tasks SET deleted_at_ms = NULL, updated_at_ms = ?
            WHERE id = ? AND deleted_at_ms IS NOT NULL
            """,
          arguments: [now, taskID.rawValue]
        )
        // 同上：已经不在回收站里的 id 改不动任何行，不能算成「已恢复」。
        if db.changesCount > 0 { restored.append(taskID) }
      }
      return restored
    }
  }

  public func purgeTrash(olderThanDays: Int) throws -> Int {
    guard olderThanDays >= 0 else { throw RepositoryFailure.invalidInput }
    let cutoff = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
      - Int64(olderThanDays) * 86_400_000
    let expired: [TaskID] = try database.read { db in
      try String.fetchAll(
        db,
        sql: "SELECT id FROM tasks WHERE deleted_at_ms IS NOT NULL AND deleted_at_ms <= ?",
        arguments: [cutoff]
      ).compactMap(TaskID.init)
    }
    guard !expired.isEmpty else { return 0 }
    // 复用 `deleteTasks` 而不是另写一条 DELETE：媒体文件的清理、关联表的
    // CASCADE、孤儿标签的回收全挂在那条路径上。这里另起一条，磁盘上就会
    // 慢慢堆起一批没人认领的视频文件，而且没有任何清扫器会再发现它们。
    return try deleteTasks(taskIDs: Set(expired)).deletedTaskIDs.count
  }

  public func trashCount() throws -> Int {
    try database.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tasks WHERE deleted_at_ms IS NOT NULL") ?? 0
    }
  }

  public func attachMedia(_ command: AttachMediaCommand) throws {
    let asset = command.asset
    guard asset.transcriptionStatus == .none else {
      throw RepositoryFailure.invalidStateTransition
    }
    guard asset.byteSize > 0,
          asset.contentSHA256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
          !asset.relativePath.isEmpty,
          asset.relativePath.range(of: #"^[a-f0-9]{64}\.(mp4|mov)$"#, options: .regularExpression) != nil
    else { throw RepositoryFailure.invalidInput }
    try database.write { db in
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [asset.taskID.rawValue]) == 1 else {
        throw RepositoryFailure.notFound
      }
      if let snapshotID = asset.snapshotID {
        guard try Int.fetchOne(
          db,
          sql: "SELECT 1 FROM content_snapshots WHERE task_id = ? AND id = ?",
          arguments: [asset.taskID.rawValue, snapshotID.rawValue]
        ) == 1 else { throw RepositoryFailure.notFound }
      }
      // Idempotent on (task_id, content_sha256): keep the durable identity and
      // transcription state, while repairing the current local-file location.
      if try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM media_assets WHERE task_id = ? AND content_sha256 = ?",
        arguments: [asset.taskID.rawValue, asset.contentSHA256]
      ) == 1 {
        try db.execute(
          sql: """
            UPDATE media_assets
            SET snapshot_id = ?,
                relative_path = ?,
                file_bookmark = ?,
                byte_size = ?,
                duration_seconds = ?,
                platform = ?,
                author = ?,
                created_at_ms = MAX(created_at_ms, ?)
            WHERE task_id = ? AND content_sha256 = ?
            """,
          // 重新保存同一个文件（比如清理后又下载回来）算一次新的保存：保存时间往后推，
          // 「转写后清理」才不会按老时间把刚要回来的视频再删掉。只往后推，不往前改。
          arguments: [
            asset.snapshotID?.rawValue,
            asset.relativePath,
            asset.fileBookmark,
            asset.byteSize,
            asset.durationSeconds,
            asset.platform,
            asset.author,
            asset.createdAtMilliseconds,
            asset.taskID.rawValue,
            asset.contentSHA256,
          ]
        )
        guard db.changesCount == 1 else { throw RepositoryFailure.unavailable }
        return
      }
      try db.execute(
        sql: """
          INSERT INTO media_assets (
            id, task_id, snapshot_id, relative_path, file_bookmark, content_sha256, byte_size,
            duration_seconds, platform, author, transcription_status, created_at_ms
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          asset.id,
          asset.taskID.rawValue,
          asset.snapshotID?.rawValue,
          asset.relativePath,
          asset.fileBookmark,
          asset.contentSHA256,
          asset.byteSize,
          asset.durationSeconds,
          asset.platform,
          asset.author,
          asset.transcriptionStatus.rawValue,
          asset.createdAtMilliseconds,
        ]
      )
    }
  }

  /// 该任务名下**全部**媒体资产。删除任务时必须用它而不是 `mediaAsset(taskID:)`：
  /// 后者只取最新一条，其余文件会变成没人能发现的孤儿。
  /// `Media/` 目录治理用的只读清单。
  ///
  /// 按「最近用到」升序返回：容量淘汰照这个顺序从头删，孤儿扫描只用到路径集合。
  /// 库里没有单独的「最后播放时间」列，取资产落库时间和条目更新时间里较晚的那个
  /// 当近似——打开、改标题、加标签、重新转写都会推 `tasks.updated_at_ms`。
  public func mediaStorageInventory() throws -> [MediaStorageEntry] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT m.id AS id, m.task_id AS task_id, m.relative_path AS relative_path,
          m.byte_size AS byte_size,
          (m.file_bookmark IS NOT NULL) AS uses_bookmark,
          MAX(m.created_at_ms, t.updated_at_ms) AS last_used_ms,
          m.created_at_ms AS created_at_ms,
          (m.transcription_status = 'completed' OR EXISTS (
            SELECT 1 FROM content_snapshots s
            WHERE s.task_id = m.task_id AND s.source_kind = 'local_transcription'
          )) AS is_transcribed,
          (EXISTS (
            SELECT 1 FROM media_transcription_evidence e
            WHERE e.media_id = m.id AND e.completed_at_ms >= m.created_at_ms
          ) OR EXISTS (
            SELECT 1 FROM content_snapshots s
            WHERE s.task_id = m.task_id AND s.source_kind = 'local_transcription'
              AND s.captured_at_ms >= m.created_at_ms
          )) AS transcribed_after_saving
        FROM media_assets m
        INNER JOIN tasks t ON t.id = m.task_id
        ORDER BY last_used_ms ASC, m.id ASC
        """).map { row in
        MediaStorageEntry(
          mediaID: row["id"],
          taskID: requiredID(row["task_id"]),
          relativePath: row["relative_path"],
          usesUserSelectedFile: (row["uses_bookmark"] as Int? ?? 0) != 0,
          byteSize: row["byte_size"],
          lastUsedMilliseconds: row["last_used_ms"],
          createdAtMilliseconds: row["created_at_ms"],
          isTranscribed: (row["is_transcribed"] as Int? ?? 0) != 0,
          transcribedAfterSaving: (row["transcribed_after_saving"] as Int? ?? 0) != 0
        )
      }
    }
  }

  public func mediaAssets(taskID: TaskID) throws -> [MediaAsset] {
    try database.read { db in
      try Row.fetchAll(
        db,
        sql: """
          SELECT * FROM media_assets
          WHERE task_id = ?
          ORDER BY created_at_ms DESC, id DESC
          """,
        arguments: [taskID.rawValue]
      ).compactMap { try? mediaAsset($0) }
    }
  }

  public func mediaAsset(taskID: TaskID) throws -> MediaAsset? {
    try database.read { db in
      guard let row = try Row.fetchOne(
        db,
        sql: """
          SELECT * FROM media_assets
          WHERE task_id = ?
          ORDER BY created_at_ms DESC, id DESC
          LIMIT 1
          """,
        arguments: [taskID.rawValue]
      ) else { return nil }
      return try mediaAsset(row)
    }
  }

  public func beginMediaTranscription(
    taskID: TaskID,
    mediaID: String
  ) throws -> TranscriptionAttemptToken {
    guard validUUID(mediaID) else { throw RepositoryFailure.invalidInput }
    return try database.write { db in
      guard try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM media_assets WHERE id = ? AND task_id = ?",
        arguments: [mediaID, taskID.rawValue]
      ) == 1 else { throw RepositoryFailure.notFound }
      let currentMaximum = try latestTranscriptionGeneration(db: db, taskID: taskID)
      guard currentMaximum < Int64.max else { throw RepositoryFailure.invalidStateTransition }
      let attempt = TranscriptionAttemptToken(mediaID: mediaID, generation: currentMaximum + 1)
      try db.execute(
        sql: """
          UPDATE media_assets
          SET transcription_status = 'pending',
              transcription_attempt_id = ?,
              transcription_attempt_generation = ?
          WHERE id = ? AND task_id = ?
          """,
        arguments: [attempt.id, attempt.generation, mediaID, taskID.rawValue]
      )
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
      return attempt
    }
  }

  public func updateMediaTranscriptionStatus(
    taskID: TaskID,
    attempt: TranscriptionAttemptToken,
    status: TranscriptionStatusMutation
  ) throws -> TranscriptionStatusUpdateResult {
    guard validUUID(attempt.id), validUUID(attempt.mediaID), attempt.generation > 0 else {
      throw RepositoryFailure.invalidInput
    }
    return try database.write { db in
      guard try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM media_assets WHERE id = ? AND task_id = ?",
        arguments: [attempt.mediaID, taskID.rawValue]
      ) == 1 else { throw RepositoryFailure.notFound }
      guard try latestTranscriptionGeneration(db: db, taskID: taskID) == attempt.generation else {
        return .stale
      }
      try db.execute(
        sql: """
          UPDATE media_assets
          SET transcription_status = ?
          WHERE id = ? AND task_id = ?
            AND transcription_attempt_id = ?
            AND transcription_attempt_generation = ?
            AND transcription_status IN ('pending', 'running')
          """,
        arguments: [status.rawValue, attempt.mediaID, taskID.rawValue, attempt.id, attempt.generation]
      )
      return db.changesCount == 1 ? .applied : .stale
    }
  }

  public func completeMediaTranscription(_ command: CompleteMediaTranscriptionCommand) throws -> CompleteMediaTranscriptionResult {
    let document = command.document
    guard document.origin == .localTranscription,
          ["speech_analyzer_local", "openai_compatible_audio_transcriptions"].contains(document.method) else {
      throw RepositoryFailure.invalidInput
    }
    do { try CapturedDocumentValidator.validate(document) }
    catch { throw RepositoryFailure.invalidInput }
    let canonical: CanonicalURL
    do { canonical = try CanonicalURL(document.url) }
    catch { throw RepositoryFailure.invalidInput }
    guard let envelopeCreated = milliseconds(document.createdAt), let captured = milliseconds(document.capturedAt) else {
      throw RepositoryFailure.invalidInput
    }
    let evidence = command.evidence, attempt = command.attempt
    guard validUUID(attempt.id),
          validUUID(attempt.mediaID),
          attempt.generation > 0,
          validUUID(evidence.id),
          validFact(evidence.source, maximum: 64),
          validFact(evidence.engine, maximum: 128),
          validOptionalFact(evidence.provider, maximum: 128),
          validOptionalFact(evidence.model, maximum: 256),
          validOptionalFact(evidence.localeIdentifier, minimum: 2, maximum: 64),
          validOptionalFact(evidence.language, minimum: 2, maximum: 32),
          evidence.completedAtMilliseconds == command.receivedAtMilliseconds
    else { throw RepositoryFailure.invalidInput }
    let bodyDigest = fingerprinter.bodySHA256(document.text)

    return try database.write { db in
      guard let storedCanonical: String = try String.fetchOne(
        db,
        sql: "SELECT canonical_url FROM tasks WHERE id = ?",
        arguments: [command.taskID.rawValue]
      ), storedCanonical == canonical.value else { throw RepositoryFailure.notFound }
      guard let media = try Row.fetchOne(
        db,
        sql: "SELECT id, transcription_status, transcription_attempt_id, transcription_attempt_generation FROM media_assets WHERE id = ? AND task_id = ?",
        arguments: [attempt.mediaID, command.taskID.rawValue]
      ) else { throw RepositoryFailure.notFound }
      let mediaID: String = media["id"]
      let currentAttemptID: String? = media["transcription_attempt_id"]
      let currentAttemptGeneration: Int64? = media["transcription_attempt_generation"]
      let currentStatus: String = media["transcription_status"]

      if currentAttemptID == attempt.id,
         currentAttemptGeneration == attempt.generation,
         let replaySnapshotRaw: String = try String.fetchOne(
           db,
           sql: "SELECT snapshot_id FROM media_transcription_evidence WHERE media_id = ? AND attempt_id = ? AND attempt_generation = ?",
           arguments: [mediaID, attempt.id, attempt.generation]
         ) {
        return .replay(AcceptCaptureResult(
          taskID: command.taskID,
          snapshotID: requiredID(replaySnapshotRaw),
          taskWasCreated: false,
          snapshotWasCreated: false,
          deliveryWasReplayed: true
        ))
      }

      guard currentAttemptID == attempt.id,
            currentAttemptGeneration == attempt.generation,
            try latestTranscriptionGeneration(db: db, taskID: command.taskID) == attempt.generation,
            [TranscriptionStatus.pending.rawValue, TranscriptionStatus.running.rawValue].contains(currentStatus)
      else {
        return .stale
      }

      let snapshotID: ContentSnapshotID
      let snapshotWasCreated: Bool
      if let existing = try Row.fetchOne(
        db,
        sql: "SELECT id FROM content_snapshots WHERE task_id = ? AND body_sha256 = ?",
        arguments: [command.taskID.rawValue, bodyDigest]
      ) {
        snapshotID = requiredID(existing["id"])
        snapshotWasCreated = false
      } else {
        snapshotID = ContentSnapshotID()
        snapshotWasCreated = true
        let sequence = (try Int.fetchOne(
          db,
          sql: "SELECT MAX(sequence) FROM content_snapshots WHERE task_id = ?",
          arguments: [command.taskID.rawValue]
        ) ?? 0) + 1
        try db.execute(sql: """
          INSERT INTO content_snapshots (
            id, task_id, sequence, envelope_created_at_ms, captured_at_ms, source_kind, source_url, title,
            platform, capture_method, completeness, body_text, character_count, body_sha256, source_label,
            used_cookie, used_cookie_v2
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?, 0, ?)
          """, arguments: [snapshotID.rawValue, command.taskID.rawValue, sequence, envelopeCreated, captured,
            document.origin.rawValue, document.url, document.title, document.platform, document.method,
            document.completeness, Data(document.text.utf8), document.characterCount, bodyDigest, document.sourceLabel,
            document.usedCookie ? 1 : 0])
      }

      try db.execute(
        sql: """
          INSERT INTO media_transcription_evidence (
            id, media_id, task_id, snapshot_id, attempt_id, attempt_generation, source, engine,
            provider, model, locale_identifier, language, completed_at_ms
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          evidence.id,
          mediaID,
          command.taskID.rawValue,
          snapshotID.rawValue,
          attempt.id,
          attempt.generation,
          evidence.source,
          evidence.engine,
          evidence.provider,
          evidence.model,
          evidence.localeIdentifier,
          evidence.language,
          evidence.completedAtMilliseconds,
        ]
      )

      // Fault-injection seam proves snapshot + evidence + status share this transaction.
      try database.dependencies.beforeTerminalCommit()
      try db.execute(
        sql: "UPDATE media_assets SET transcription_status = 'completed' WHERE id = ? AND task_id = ? AND transcription_attempt_id = ? AND transcription_attempt_generation = ? AND transcription_status IN ('pending', 'running')",
        arguments: [mediaID, command.taskID.rawValue, attempt.id, attempt.generation]
      )
      guard db.changesCount == 1 else { throw RepositoryFailure.invalidStateTransition }
      try db.execute(
        sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [command.receivedAtMilliseconds, command.taskID.rawValue]
      )
      return .accepted(AcceptCaptureResult(
        taskID: command.taskID,
        snapshotID: snapshotID,
        taskWasCreated: false,
        snapshotWasCreated: snapshotWasCreated,
        deliveryWasReplayed: false
      ))
    }
  }

  public func beginTaskTranscription(
    taskID: TaskID,
    createdAtMilliseconds: Int64
  ) throws -> TaskTranscriptionAttemptToken {
    try database.write { db in
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
        throw RepositoryFailure.notFound
      }
      let maximum = try latestTranscriptionGeneration(db: db, taskID: taskID)
      guard maximum < Int64.max else { throw RepositoryFailure.invalidStateTransition }
      let attempt = TaskTranscriptionAttemptToken(taskID: taskID, generation: maximum + 1)
      try db.execute(sql: """
        INSERT INTO task_transcription_attempts (
          id, task_id, generation, status, created_at_ms, updated_at_ms
        ) VALUES (?, ?, ?, 'pending', ?, ?)
        """, arguments: [attempt.id, taskID.rawValue, attempt.generation, createdAtMilliseconds, createdAtMilliseconds])
      return attempt
    }
  }

  public func updateTaskTranscriptionStatus(
    taskID: TaskID,
    attempt: TaskTranscriptionAttemptToken,
    status: TaskTranscriptionStatusMutation,
    updatedAtMilliseconds: Int64
  ) throws -> TranscriptionStatusUpdateResult {
    guard attempt.taskID == taskID, validUUID(attempt.id), attempt.generation > 0 else {
      throw RepositoryFailure.invalidInput
    }
    return try database.write { db in
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
        throw RepositoryFailure.notFound
      }
      guard try latestTranscriptionGeneration(db: db, taskID: taskID) == attempt.generation else {
        return .stale
      }
      try db.execute(sql: """
        UPDATE task_transcription_attempts
        SET status = ?, updated_at_ms = ?
        WHERE id = ? AND task_id = ? AND generation = ?
          AND status IN ('pending', 'running')
        """, arguments: [
          status.rawValue, updatedAtMilliseconds, attempt.id, taskID.rawValue,
          attempt.generation,
        ])
      return db.changesCount == 1 ? .applied : .stale
    }
  }

  public func completeTaskTranscription(
    _ command: CompleteTaskTranscriptionCommand
  ) throws -> CompleteTaskTranscriptionResult {
    let document = command.document
    // `openai_compatible_chat_tidy` is a text-in/text-out pass over an existing
    // transcript; it persists through the same task-transcription seam but is
    // not a valid media (audio) transcription method.
    guard document.origin == .localTranscription,
          ["speech_analyzer_local", "openai_compatible_audio_transcriptions",
           "openai_compatible_chat_tidy"].contains(document.method) else {
      throw RepositoryFailure.invalidInput
    }
    do { try CapturedDocumentValidator.validate(document) }
    catch { throw RepositoryFailure.invalidInput }
    let canonical: CanonicalURL
    do { canonical = try CanonicalURL(document.url) }
    catch { throw RepositoryFailure.invalidInput }
    guard let envelopeCreated = milliseconds(document.createdAt), let captured = milliseconds(document.capturedAt) else {
      throw RepositoryFailure.invalidInput
    }
    let evidence = command.evidence, attempt = command.attempt
    guard attempt.taskID == command.taskID,
          validUUID(attempt.id), attempt.generation > 0,
          validUUID(evidence.id),
          validFact(evidence.source, maximum: 64),
          validFact(evidence.engine, maximum: 128),
          validOptionalFact(evidence.provider, maximum: 128),
          validOptionalFact(evidence.model, maximum: 256),
          validOptionalFact(evidence.localeIdentifier, minimum: 2, maximum: 64),
          validOptionalFact(evidence.language, minimum: 2, maximum: 32),
          evidence.completedAtMilliseconds == command.receivedAtMilliseconds
    else { throw RepositoryFailure.invalidInput }
    let bodyDigest = fingerprinter.bodySHA256(document.text)

    return try database.write { db in
      guard let storedCanonical: String = try String.fetchOne(
        db,
        sql: "SELECT canonical_url FROM tasks WHERE id = ?",
        arguments: [command.taskID.rawValue]
      ), storedCanonical == canonical.value else { throw RepositoryFailure.notFound }

      if let replaySnapshot: String = try String.fetchOne(
        db,
        sql: "SELECT snapshot_id FROM task_transcription_evidence WHERE attempt_id = ? AND task_id = ? AND attempt_generation = ?",
        arguments: [attempt.id, command.taskID.rawValue, attempt.generation]
      ) {
        return .replay(.init(
          taskID: command.taskID,
          snapshotID: requiredID(replaySnapshot),
          taskWasCreated: false,
          snapshotWasCreated: false,
          deliveryWasReplayed: true
        ))
      }

      guard let owner = try Row.fetchOne(
        db,
        sql: "SELECT status, generation FROM task_transcription_attempts WHERE id = ? AND task_id = ?",
        arguments: [attempt.id, command.taskID.rawValue]
      ) else { return .stale }
      let ownerStatus: String = owner["status"]
      let ownerGeneration: Int64 = owner["generation"]
      let latestGeneration = try latestTranscriptionGeneration(db: db, taskID: command.taskID)
      guard ownerGeneration == attempt.generation,
            latestGeneration == attempt.generation,
            ["pending", "running"].contains(ownerStatus)
      else { return .stale }

      let snapshotID: ContentSnapshotID
      let snapshotWasCreated: Bool
      if let existing: String = try String.fetchOne(
        db,
        sql: "SELECT id FROM content_snapshots WHERE task_id = ? AND body_sha256 = ?",
        arguments: [command.taskID.rawValue, bodyDigest]
      ) {
        snapshotID = requiredID(existing)
        snapshotWasCreated = false
      } else {
        snapshotID = ContentSnapshotID()
        snapshotWasCreated = true
        let sequence = (try Int.fetchOne(
          db,
          sql: "SELECT MAX(sequence) FROM content_snapshots WHERE task_id = ?",
          arguments: [command.taskID.rawValue]
        ) ?? 0) + 1
        try db.execute(sql: """
          INSERT INTO content_snapshots (
            id, task_id, sequence, envelope_created_at_ms, captured_at_ms, source_kind, source_url, title,
            platform, capture_method, completeness, body_text, character_count, body_sha256, source_label,
            used_cookie, used_cookie_v2
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?, 0, ?)
          """, arguments: [
            snapshotID.rawValue, command.taskID.rawValue, sequence, envelopeCreated, captured,
            document.origin.rawValue, document.url, document.title, document.platform, document.method,
            document.completeness, Data(document.text.utf8), document.characterCount, bodyDigest, document.sourceLabel,
            document.usedCookie ? 1 : 0,
          ])
      }

      try db.execute(sql: """
        INSERT INTO task_transcription_evidence (
          id, attempt_id, task_id, attempt_generation, snapshot_id, source, engine,
          provider, model, locale_identifier, language, completed_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [
          evidence.id, attempt.id, command.taskID.rawValue, attempt.generation, snapshotID.rawValue,
          evidence.source, evidence.engine, evidence.provider, evidence.model,
          evidence.localeIdentifier, evidence.language, evidence.completedAtMilliseconds,
        ])
      try database.dependencies.beforeTerminalCommit()
      try db.execute(sql: """
        UPDATE task_transcription_attempts
        SET status = 'completed', updated_at_ms = ?, completed_at_ms = ?
        WHERE id = ? AND task_id = ? AND generation = ? AND status IN ('pending', 'running')
        """, arguments: [
          command.receivedAtMilliseconds, command.receivedAtMilliseconds,
          attempt.id, command.taskID.rawValue, attempt.generation,
        ])
      guard db.changesCount == 1 else { throw RepositoryFailure.invalidStateTransition }
      try db.execute(
        sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [command.receivedAtMilliseconds, command.taskID.rawValue]
      )
      return .accepted(.init(
        taskID: command.taskID,
        snapshotID: snapshotID,
        taskWasCreated: false,
        snapshotWasCreated: snapshotWasCreated,
        deliveryWasReplayed: false
      ))
    }
  }

  /// Paths for files that become unreferenced after a task delete. Caller
  /// unlinks files only when no remaining row uses the same content hash.
  public func mediaRelativePaths(taskID: TaskID) throws -> [String] {
    try database.read { db in
      try String.fetchAll(
        db,
        sql: "SELECT relative_path FROM media_assets WHERE task_id = ?",
        arguments: [taskID.rawValue]
      )
    }
  }

  public func updateSnapshotBodyText(
    taskID: TaskID,
    snapshotID: ContentSnapshotID,
    bodyText: String,
    updatedAtMilliseconds: Int64
  ) throws {
    let bodyDigest = fingerprinter.bodySHA256(bodyText)
    try database.write { db in
      // 只改正文与其派生列（字数、指纹），不动身份、序号或来源标记。
      try db.execute(sql: """
        UPDATE content_snapshots SET body_text = CAST(? AS TEXT), character_count = ?, body_sha256 = ?
        WHERE id = ? AND task_id = ?
        """, arguments: [
          Data(bodyText.utf8), bodyText.unicodeScalars.count, bodyDigest,
          snapshotID.rawValue, taskID.rawValue,
        ])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
      try db.execute(
        sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [updatedAtMilliseconds, taskID.rawValue]
      )
    }
  }

  /// 「过去的空每日笔记」：今天以外、正文仍是占位句（或空）、标题仍是日期、没打标签的每日笔记。
  ///
  /// 2026-10-01 走查：「笔记 7」里 5 条是点了「今天的笔记」却一个字没写的空壳，标题是日期、
  /// 正文是「在这里写下你的想法…」。只在显示层藏起来，数据不删——列表（historyPage）和
  /// 侧栏计数（navigationCounts 的笔记 / 全部 / 自有 / 形式）用同一条判定，点进去条数对得上。
  /// 今天那条不藏：它是刚打开、正准备写的。打过标签的不藏：标签计数里还数着它。
  /// 今天的日期按调用时的本地日历算，每次查询现算，跨午夜不会把今天的藏掉。
  static func hiddenEmptyDailyNoteSQL(tableAlias alias: String, now: Date = Date()) -> String {
    let prefix = "\(CanonicalURL.noteScheme):daily-"
    let today = (try? UserNoteDocument.dailyURL(for: now).value) ?? ""
    let placeholder = UserNoteDocument.placeholderBody.replacingOccurrences(of: "'", with: "''")
    return """
      (\(alias).content_kind = '\(TaskClassificationSQL.noteKind)'
        AND \(alias).canonical_url LIKE '\(prefix)%'
        AND \(alias).canonical_url <> '\(today)'
        AND NOT EXISTS (SELECT 1 FROM task_tags htt WHERE htt.task_id = \(alias).id)
        AND COALESCE((
          SELECT TRIM(CAST(hs.body_text AS TEXT), ' ' || char(9) || char(10) || char(13)) IN ('', '\(placeholder)')
            AND hs.title = substr(\(alias).canonical_url, \(prefix.count + 1))
          FROM content_snapshots hs
          WHERE hs.task_id = \(alias).id
          ORDER BY hs.sequence DESC LIMIT 1
        ), 0) = 1)
      """
  }

  /// 笔记的最新 snapshot：标题和正文都挂在它上面。
  ///
  /// 复用同一段子查询，避免「跳转按最新那条、反链按第一条」这种各查各的漂移。
  private static let latestNoteSnapshotJoin = """
    FROM tasks t
    INNER JOIN content_snapshots s ON s.task_id = t.id
      AND s.sequence = (SELECT MAX(sequence) FROM content_snapshots x WHERE x.task_id = t.id)
    WHERE t.deleted_at_ms IS NULL
      AND t.content_kind = '\(TaskClassificationSQL.noteKind)'
    """

  // MARK: - 工作台

  /// 一件创作的汇总查询。
  ///
  /// 素材数和正文长度直接在 SQL 里算：首页要靠它们推断阶段，
  /// 逐条回查会让列表变成 N+1。
  private static let pieceSelect = """
    SELECT p.id AS id, p.spark AS spark, p.stage AS stage, p.note_task_id AS note_task_id,
      p.created_at_ms AS created_at_ms, p.updated_at_ms AS updated_at_ms,
      p.finished_at_ms AS finished_at_ms,
      COALESCE(s.title, '') AS title,
      (SELECT COUNT(*) FROM piece_materials m WHERE m.piece_id = p.id) AS material_count,
      -- 占位符不算字数。它是提示不是内容,算进去会让「7 字」这种数字
      -- 出现在一个字都没写的稿子上,阶段推断也会跟着偏。
      --
      -- 用字面量而不是绑定参数:这段 SQL 有两个调用点、参数顺序各不相同,
      -- 多一个占位符要在两处都对齐,漏一个就是一次运行期错位。
      CASE WHEN s.body_text = '\(PieceDraftDocument.placeholderBody)' THEN 0
           ELSE COALESCE(length(s.body_text), 0) END AS body_length
    FROM pieces p
    LEFT JOIN content_snapshots s ON s.task_id = p.note_task_id
      AND s.sequence = (SELECT MAX(sequence) FROM content_snapshots x WHERE x.task_id = p.note_task_id)
    """

  private func pieceSummary(_ row: Row) -> PieceSummary {
    let id: PieceID = requiredID(row["id"])
    let noteID: TaskID = requiredID(row["note_task_id"])
    let spark: String = row["spark"] ?? ""
    let title: String = row["title"] ?? ""
    let materialCount: Int = row["material_count"] ?? 0
    let bodyLength: Int = row["body_length"] ?? 0
    let finished: Int64? = row["finished_at_ms"]
    // stage 为 NULL 表示「跟着推断走」——手动覆盖过才会有值。
    let stored: String? = row["stage"]
    let stage = stored.flatMap(PieceStage.init(rawValue:)) ?? PieceStage.inferred(
      materialCount: materialCount, bodyLength: bodyLength, isFinished: finished != nil
    )
    return PieceSummary(
      id: id,
      spark: spark,
      // 标题还是灵感原句时不重复显示；标题空着也回退到灵感。
      title: title.isEmpty ? spark : title,
      stage: finished != nil ? .done : stage,
      noteTaskID: noteID,
      materialCount: materialCount,
      bodyLength: bodyLength,
      createdAtMilliseconds: row["created_at_ms"] ?? 0,
      updatedAtMilliseconds: row["updated_at_ms"] ?? 0,
      finishedAtMilliseconds: finished
    )
  }

  public func createPiece(
    id: PieceID, spark: String, noteTaskID: TaskID, createdAtMilliseconds: Int64
  ) throws {
    let trimmed = spark.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw RepositoryFailure.invalidInput }
    try database.write { db in
      try db.execute(sql: """
        INSERT INTO pieces (id, spark, stage, note_task_id, created_at_ms, updated_at_ms, finished_at_ms)
        VALUES (?, ?, NULL, ?, ?, ?, NULL)
        """, arguments: [id.rawValue, trimmed, noteTaskID.rawValue, createdAtMilliseconds, createdAtMilliseconds])
    }
  }

  public func pieces() throws -> [PieceSummary] {
    try database.read { db in
      // 进行中的排前面，各自按最近动过排——搁置几天的那件不会掉到看不见的地方。
      try Row.fetchAll(db, sql: """
        \(Self.pieceSelect)
        ORDER BY (p.finished_at_ms IS NOT NULL), p.updated_at_ms DESC
        """).map(pieceSummary)
    }
  }

  public func piece(id: PieceID) throws -> PieceSummary? {
    try database.read { db in
      try Row.fetchOne(db, sql: "\(Self.pieceSelect) WHERE p.id = ?", arguments: [id.rawValue])
        .map(pieceSummary)
    }
  }

  /// 这条 task 是不是某件创作的稿子。
  ///
  /// 存稿这条路上每保存一次就要问一遍,所以不能用「取全部创作再在内存里找」——
  /// 那是把一次索引查找换成一次全表扫描加一轮 `PieceSummary` 构造,
  /// 而自动保存每隔几秒就会踩一次。
  public func piece(noteTaskID: TaskID) throws -> PieceSummary? {
    try database.read { db in
      try Row.fetchOne(
        db,
        sql: "\(Self.pieceSelect) WHERE p.note_task_id = ? LIMIT 1",
        arguments: [noteTaskID.rawValue]
      ).map(pieceSummary)
    }
  }

  public func recordPieceEvent(_ event: PieceEvent) throws {
    try database.write { db in
      try db.execute(sql: """
        INSERT INTO piece_events (id, piece_id, kind, detail, created_at_ms)
        VALUES (?, ?, ?, ?, ?)
        """, arguments: [
          event.id.uuidString.lowercased(), event.pieceID.rawValue,
          event.kind.rawValue,
          // 截断而不是拒绝:这条记录是顺带产生的,写作路径不该因为稿子太长而失败。
          // 上限的理由见 `PieceEvent.detailCharacterLimit`——这张表按
          // 「稿子长度 × 保存次数」增长,是本机库里唯一需要封顶的。
          String(event.detail.prefix(PieceEvent.detailCharacterLimit)),
          event.createdAtMilliseconds,
        ])
    }
  }

  public func pieceEvents(of id: PieceID) throws -> [PieceEvent] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT id, piece_id, kind, detail, created_at_ms
        FROM piece_events WHERE piece_id = ? ORDER BY created_at_ms
        """, arguments: [id.rawValue]).compactMap { row in
        guard let uuid = UUID(uuidString: row["id"]),
              let kind = PieceEvent.Kind(rawValue: row["kind"]) else { return nil }
        let pieceID: PieceID = requiredID(row["piece_id"])
        return PieceEvent(
          id: uuid, pieceID: pieceID, kind: kind,
          detail: row["detail"] ?? "", createdAtMilliseconds: row["created_at_ms"] ?? 0
        )
      }
    }
  }

  /// 某件创作最近一条某类事件。
  ///
  /// 存在的理由是 `pieceEvents(of:)` 会把这件创作的**每一版全文**都读进内存
  /// （起草和修订的 `detail` 都是整篇稿子），而调用方多数时候只要最后一条。
  /// 挂在自动保存路径上的那次判断尤其不能用全量读。
  public func lastPieceEvent(of id: PieceID, kind: PieceEvent.Kind) throws -> PieceEvent? {
    try database.read { db in
      guard let row = try Row.fetchOne(db, sql: """
        SELECT id, piece_id, kind, detail, created_at_ms
        FROM piece_events
        WHERE piece_id = ? AND kind = ?
        ORDER BY created_at_ms DESC, id DESC
        LIMIT 1
        """, arguments: [id.rawValue, kind.rawValue])
      else { return nil }
      guard let uuid = UUID(uuidString: row["id"]) else { return nil }
      return PieceEvent(
        id: uuid, pieceID: requiredID(row["piece_id"]), kind: kind,
        detail: row["detail"] ?? "", createdAtMilliseconds: row["created_at_ms"] ?? 0
      )
    }
  }

  public func draftRevisionPairs(limit: Int) throws -> [DraftRevisionPair] {
    try database.read { db in
      // 每件创作取**最后一次** AI 产出,以及它之后你改成的那一版。
      //
      // 取最后一次而不是全部:同一件创作可能重跑好几次起草,中间那些
      // 你根本没看过就重跑了,拿它们做配对只会引入噪声。
      //
      // 「有没有修订」必须在 SQL 里判掉,不能取回来再在 Swift 里丢。
      // LIMIT 数的是行,一旦让没配对的行占了名额,「最近 30 次起草里有 20 次
      // 没改过」就会让这个方法只返回 10 对——调用方据此显示「还需要 N 篇改过
      // 的稿子」,而库里其实早就够了,提炼按钮永远点不亮。
      //
      // 两处 JOIN 都按 id 精确定位而不是按时间相等:同一毫秒内落两条 drafted
      // 会让「时间相等」匹配到多行,一次起草凭空变成两对。
      let rows = try Row.fetchAll(db, sql: """
        WITH last_draft AS (
          SELECT dg.piece_id AS piece_id,
                 dg.detail AS generated,
                 dg.created_at_ms AS generated_at
          FROM piece_events dg
          WHERE dg.kind = ?
            AND dg.id = (
              SELECT id FROM piece_events
              WHERE piece_id = dg.piece_id AND kind = ?
              ORDER BY created_at_ms DESC, id DESC
              LIMIT 1
            )
        )
        SELECT d.generated AS generated, d.generated_at AS generated_at,
               r.detail AS revised, r.created_at_ms AS revised_at
        FROM last_draft d
        JOIN piece_events r ON r.id = (
          SELECT id FROM piece_events
          WHERE piece_id = d.piece_id AND kind = ? AND created_at_ms > d.generated_at
            AND length(detail) > 0
          ORDER BY created_at_ms DESC, id DESC
          LIMIT 1
        )
        ORDER BY d.generated_at DESC
        LIMIT ?
        """, arguments: [
          PieceEvent.Kind.drafted.rawValue, PieceEvent.Kind.drafted.rawValue,
          PieceEvent.Kind.revised.rawValue, max(0, limit),
        ])
      return rows.map { row in
        DraftRevisionPair(
          generated: row["generated"] ?? "", revised: row["revised"] ?? "",
          generatedAtMilliseconds: row["generated_at"] ?? 0,
          revisedAtMilliseconds: row["revised_at"] ?? 0
        )
      }
    }
  }

  public func finishPiece(id: PieceID, finishedAtMilliseconds: Int64) throws -> TaskID {
    try database.write { db in
      let row = try Row.fetchOne(db, sql: """
        SELECT p.note_task_id AS task_id, COALESCE(s.title, '') AS title
        FROM pieces p
        LEFT JOIN content_snapshots s ON s.task_id = p.note_task_id
          AND s.sequence = (SELECT MAX(sequence) FROM content_snapshots x WHERE x.task_id = p.note_task_id)
        WHERE p.id = ?
        """, arguments: [id.rawValue])
      guard let row else { throw RepositoryFailure.notFound }
      let taskID: TaskID = requiredID(row["task_id"])

      // 原地换身份,不新建一条。
      //
      // 复制成品的话,输出里改了字、创作里还是旧的,两份很快就对不上;
      // 而「这篇成了」说的本来就是同一个东西的状态变化。
      let workURL = try CanonicalURL.work().value
      try db.execute(
        sql: "UPDATE tasks SET canonical_url = ?, updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [workURL, finishedAtMilliseconds, taskID.rawValue]
      )
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
      // 换了 canonical_url 就换了内容类型：稿件在这一刻变成成品，派生列要同步，
      // 否则它会继续以稿件身份被各处排除。
      try TaskClassificationSQL.refreshClassification(db, taskID: taskID.rawValue)
      // snapshot 的来源标记也要跟着变,否则详情页仍按稿件渲染。
      try db.execute(sql: """
        UPDATE content_snapshots
        SET source_kind = ?, source_url = ?, source_label = ?, platform = ?
        WHERE task_id = ?
        """, arguments: [
          CapturedDocument.Origin.work.rawValue, workURL, "我的作品",
          HistoryPlatformDisplay.workHost, taskID.rawValue,
        ])
      try db.execute(sql: """
        UPDATE pieces SET stage = ?, finished_at_ms = ?, updated_at_ms = MAX(updated_at_ms, ?)
        WHERE id = ?
        """, arguments: [
          PieceStage.done.rawValue, finishedAtMilliseconds, finishedAtMilliseconds, id.rawValue,
        ])
      return taskID
    }
  }

  public func setPieceStage(_ stage: PieceStage?, for id: PieceID, updatedAtMilliseconds: Int64) throws {
    try database.write { db in
      // NULL 代表「回到自动推断」；`done` 同时落一个完成时间，首页据此把它沉下去。
      let raw = stage?.rawValue
      let finished = stage == .done ? updatedAtMilliseconds : nil
      try db.execute(sql: """
        UPDATE pieces SET stage = ?, finished_at_ms = ?, updated_at_ms = MAX(updated_at_ms, ?)
        WHERE id = ?
        """, arguments: [raw, finished, updatedAtMilliseconds, id.rawValue])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  public func addMaterial(taskID: TaskID, to pieceID: PieceID, addedAtMilliseconds: Int64) throws {
    try database.write { db in
      // 重复加入不报错：用户从两个地方各点了一次是常事，静默保持一份就好。
      try db.execute(sql: """
        INSERT OR IGNORE INTO piece_materials (piece_id, task_id, added_at_ms) VALUES (?, ?, ?)
        """, arguments: [pieceID.rawValue, taskID.rawValue, addedAtMilliseconds])
      try db.execute(
        sql: "UPDATE pieces SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [addedAtMilliseconds, pieceID.rawValue]
      )
    }
  }

  public func removeMaterial(taskID: TaskID, from pieceID: PieceID) throws {
    try database.write { db in
      try db.execute(
        sql: "DELETE FROM piece_materials WHERE piece_id = ? AND task_id = ?",
        arguments: [pieceID.rawValue, taskID.rawValue]
      )
    }
  }

  public func materials(of pieceID: PieceID) throws -> [PieceMaterial] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT m.task_id AS task_id, m.added_at_ms AS added_at_ms,
          t.canonical_url AS canonical_url, COALESCE(s.title, '') AS title
        FROM piece_materials m
        LEFT JOIN tasks t ON t.id = m.task_id
        LEFT JOIN content_snapshots s ON s.task_id = t.id
          AND s.sequence = (SELECT MAX(sequence) FROM content_snapshots x WHERE x.task_id = t.id)
        WHERE m.piece_id = ?
        ORDER BY m.added_at_ms
        """, arguments: [pieceID.rawValue]).map { row in
        let id: TaskID = requiredID(row["task_id"])
        let canonical: String? = row["canonical_url"]
        let title: String = row["title"] ?? ""
        // canonical_url 为 null 说明原记录已经不在了——外键是 CASCADE，
        // 正常删除会连这行一起删；留这个分支是为了万一出现悬挂引用时
        // 显示「已不在」，而不是画一行空白。
        let host = canonical.map {
          $0.hasPrefix(HistoryPlatformDisplay.noteURLPrefix)
            ? HistoryPlatformDisplay.noteHost
            : (URLComponents(string: $0)?.host ?? "")
        } ?? ""
        return PieceMaterial(
          id: id,
          title: title.isEmpty ? (canonical ?? "已不在") : title,
          host: host,
          addedAtMilliseconds: row["added_at_ms"] ?? 0,
          isAvailable: canonical != nil
        )
      }
    }
  }

  public func deletePiece(id: PieceID) throws {
    try database.write { db in
      // 只删这件创作本身。正文那条笔记留着——它是用户写的东西，
      // 「不做这篇了」不等于「把稿子扔了」。
      try db.execute(sql: "DELETE FROM pieces WHERE id = ?", arguments: [id.rawValue])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  // MARK: - 每日选题板

  public func recallMaterials(lane: TopicRecall.Lane, now: Int64) throws -> [PieceMaterial] {
    let range = TopicRecall.range(for: lane.window, now: now)
    return try database.read { db in
      // 放进回收站的不当素材：用户刚把它扔掉，第二天选题板又拿它来出题，
      // 是那种「系统没在听」的体验。
      var conditions = ["t.deleted_at_ms IS NULL", "t.updated_at_ms BETWEEN ? AND ?"]
      var arguments: [DatabaseValueConvertible] = [range.from, range.through]

      // 稿件和成品都不能当素材：它们是这套系统自己的产物，喂回去只会让模型
      // 越来越像它自己写的东西。
      //
      // 成品必须和稿件一起排除，否则规则会自相矛盾：`finishPiece` 是把稿子那条
      // task **原地**转成成品，同一条内容在「做完」前后换个前缀就从排除变成召回。
      //
      // 笔记留着——那是用户自己想的东西，正是最该参与碰撞的素材。
      //
      // 前缀取自 `HistoryPlatformDisplay`，和历史列表判定笔记/稿件/成品用的是
      // 同一组常量；这里原来用 `CanonicalURL.draftScheme` 手工拼冒号，值虽相同
      // 却是第二个来源，改一处漏一处的经典形状。
      //
      // 判定改读 `tasks.content_kind`（Migration021 物化的列）：同一组前缀规则，
      // 换成索引可用的等值比较，不再对每行跑两次前缀 LIKE。
      conditions.append("t.content_kind NOT IN (?, ?)")
      arguments.append(TaskClassificationSQL.draftKind)
      arguments.append(TaskClassificationSQL.workKind)

      if !lane.tags.isEmpty {
        let placeholders = lane.tags.map { _ in "?" }.joined(separator: ", ")
        // 标签的大小写不敏感靠参数侧统一小写达成（`normalized_name` 本就是小写）。
        // 这里曾经写成 `IN (...) COLLATE NOCASE`——那个 COLLATE 作用在 IN 的布尔
        // 结果上，一个字都没管到，只是看着像做了。
        conditions.append("""
          EXISTS (
            SELECT 1 FROM task_tags tt
            JOIN tags g ON g.id = tt.tag_id
            WHERE tt.task_id = t.id AND g.normalized_name IN (\(placeholders))
          )
          """)
        arguments.append(contentsOf: lane.tags.map { $0.lowercased() })
      }
      arguments.append(max(0, lane.limit))

      return try Row.fetchAll(db, sql: """
        SELECT t.id AS task_id, t.updated_at_ms AS added_at_ms,
          t.canonical_url AS canonical_url, COALESCE(s.title, '') AS title
        FROM tasks t
        LEFT JOIN content_snapshots s ON s.task_id = t.id
          AND s.sequence = (SELECT MAX(sequence) FROM content_snapshots x WHERE x.task_id = t.id)
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY t.updated_at_ms DESC
        LIMIT ?
        """, arguments: StatementArguments(arguments)).map { row in
        let id: TaskID = requiredID(row["task_id"])
        let canonical: String? = row["canonical_url"]
        let title: String = row["title"] ?? ""
        let host = canonical.map {
          $0.hasPrefix(HistoryPlatformDisplay.noteURLPrefix)
            ? HistoryPlatformDisplay.noteHost
            : (URLComponents(string: $0)?.host ?? "")
        } ?? ""
        return PieceMaterial(
          id: id,
          title: title.isEmpty ? (canonical ?? "已不在") : title,
          host: host,
          addedAtMilliseconds: row["added_at_ms"] ?? 0,
          isAvailable: canonical != nil
        )
      }
    }
  }

  public func insertTopicCandidates(_ candidates: [TopicCandidate]) throws {
    guard !candidates.isEmpty else { return }
    try database.write { db in
      for candidate in candidates {
        try db.execute(sql: """
          INSERT INTO topic_candidates
            (id, day_start_ms, title, summary, is_out_of_bounds, verdict, created_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?)
          """, arguments: [
            candidate.id.uuidString.lowercased(),
            candidate.dayStartMilliseconds,
            String(candidate.title.prefix(500)),
            // 截断而不是拒绝：模型偶尔无视字数要求，那时该被处理的是数据，
            // 不该让用户看到「今天没出选题」。
            String(candidate.summary.prefix(400)),
            candidate.isOutOfBounds ? 1 : 0,
            candidate.verdict.rawValue,
            candidate.createdAtMilliseconds,
          ])
        for taskID in candidate.materialTaskIDs {
          // 素材可能在生成过程中被删了。这条关联进不去不该让整批候选失败——
          // 候选本身还是有用的，只是少了一份出处。
          //
          // 只放行外键失败这一种。`OR IGNORE` 管的是主键重复，管不到外键；
          // 而早先整句套 `try?` 会把「磁盘满」「表不存在」一并吞掉——那两种
          // 是这一批候选真的没存进去，却和「少了一份出处」长得一模一样。
          do {
            try db.execute(sql: """
              INSERT OR IGNORE INTO topic_candidate_materials (candidate_id, task_id)
              VALUES (?, ?)
              """, arguments: [candidate.id.uuidString.lowercased(), taskID.rawValue])
          } catch let error as DatabaseError
            where error.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY {
            // 比的是 extendedResultCode:`resultCode` 给的是 primary code
            // （外键失败时是笼统的 SQLITE_CONSTRAINT），拿它比对永远不成立，
            // 素材被删就会把整批候选一起带走。
            continue
          }
        }
      }
    }
  }

  public func topicCandidates(dayStartMilliseconds: Int64) throws -> [TopicCandidate] {
    try database.read { db in
      try fetchCandidates(db, sql: """
        SELECT * FROM topic_candidates WHERE day_start_ms = ? ORDER BY created_at_ms
        """, arguments: [dayStartMilliseconds])
    }
  }

  public func recentTopicCandidates(limit: Int) throws -> [TopicCandidate] {
    try database.read { db in
      try fetchCandidates(db, sql: """
        SELECT * FROM topic_candidates
        ORDER BY day_start_ms DESC, created_at_ms
        LIMIT ?
        """, arguments: [max(0, limit)])
    }
  }

  // MARK: - 爆款实验室

  public func hitPredictions() throws -> [HitPrediction] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT * FROM hit_predictions ORDER BY predicted_at_ms DESC
        """).compactMap(Self.hitPrediction(from:))
    }
  }

  public func hitPrediction(of pieceID: PieceID) throws -> HitPrediction? {
    try database.read { db in
      try Row.fetchOne(db, sql: "SELECT * FROM hit_predictions WHERE piece_id = ?",
                       arguments: [pieceID.rawValue]).flatMap(Self.hitPrediction(from:))
    }
  }

  public func insertHitPrediction(_ prediction: HitPrediction) throws {
    try database.write { db in
      try db.execute(sql: """
        INSERT INTO hit_predictions
          (id, piece_id, predicted, reasoning, predicted_at_ms, actual, actual_at_ms, review)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [
          prediction.id.uuidString.lowercased(),
          prediction.pieceID.rawValue,
          prediction.predicted.rawValue,
          String(prediction.reasoning.prefix(2000)),
          prediction.predictedAtMilliseconds,
          prediction.actual?.rawValue,
          prediction.actualAtMilliseconds,
          String(prediction.review.prefix(2000)),
        ])
    }
  }

  public func settleHitPrediction(
    id: UUID, actual: HitPrediction.Tier, review: String, settledAtMilliseconds: Int64
  ) throws {
    try database.write { db in
      // 只写实际结果和复盘。predicted 和 reasoning 碰都不碰——
      // 一旦能改，人会不自觉地往结果的方向修，然后得出「我判断挺准的」
      // 这个毫无价值的结论。整个校准循环靠的就是这个「不可改」。
      try db.execute(sql: """
        UPDATE hit_predictions SET actual = ?, actual_at_ms = ?, review = ? WHERE id = ?
        """, arguments: [
          actual.rawValue, settledAtMilliseconds,
          String(review.prefix(2000)), id.uuidString.lowercased(),
        ])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  private static func hitPrediction(from row: Row) -> HitPrediction? {
    guard let uuid = UUID(uuidString: row["id"]),
          let pieceID = PieceID(row["piece_id"] as String? ?? ""),
          let predicted = HitPrediction.Tier(rawValue: row["predicted"] ?? "")
    else { return nil }
    return HitPrediction(
      id: uuid,
      pieceID: pieceID,
      predicted: predicted,
      reasoning: row["reasoning"] ?? "",
      predictedAtMilliseconds: row["predicted_at_ms"] ?? 0,
      actual: (row["actual"] as String?).flatMap(HitPrediction.Tier.init(rawValue:)),
      actualAtMilliseconds: row["actual_at_ms"],
      review: row["review"] ?? ""
    )
  }

  // MARK: - 方法库

  public func writingMethods() throws -> [WritingMethod] {
    try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT id, body, origin, is_enabled, created_at_ms
        FROM writing_methods ORDER BY created_at_ms
        """).compactMap { row -> WritingMethod? in
        guard let uuid = UUID(uuidString: row["id"]),
              let origin = WritingMethod.Origin(rawValue: row["origin"] ?? "")
        else { return nil }
        return WritingMethod(
          id: uuid,
          body: row["body"] ?? "",
          origin: origin,
          isEnabled: (row["is_enabled"] as Int? ?? 1) == 1,
          createdAtMilliseconds: row["created_at_ms"] ?? 0
        )
      }
    }
  }

  public func insertWritingMethod(_ method: WritingMethod) throws {
    try database.write { db in
      try db.execute(sql: """
        INSERT INTO writing_methods (id, body, origin, is_enabled, created_at_ms)
        VALUES (?, ?, ?, ?, ?)
        """, arguments: [
          method.id.uuidString.lowercased(),
          String(method.body.prefix(1000)),
          method.origin.rawValue,
          method.isEnabled ? 1 : 0,
          method.createdAtMilliseconds,
        ])
    }
  }

  public func setWritingMethodEnabled(_ isEnabled: Bool, for id: UUID) throws {
    try database.write { db in
      try db.execute(sql: "UPDATE writing_methods SET is_enabled = ? WHERE id = ?",
                     arguments: [isEnabled ? 1 : 0, id.uuidString.lowercased()])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  public func deleteWritingMethod(id: UUID) throws {
    try database.write { db in
      try db.execute(sql: "DELETE FROM writing_methods WHERE id = ?",
                     arguments: [id.uuidString.lowercased()])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  public func setTopicVerdict(_ verdict: TopicCandidate.Verdict, for id: UUID) throws {
    try database.write { db in
      try db.execute(sql: "UPDATE topic_candidates SET verdict = ? WHERE id = ?",
                     arguments: [verdict.rawValue, id.uuidString.lowercased()])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
    }
  }

  private func fetchCandidates(
    _ db: Database, sql: String, arguments: StatementArguments
  ) throws -> [TopicCandidate] {
    let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
    return try rows.compactMap { row -> TopicCandidate? in
      guard let uuid = UUID(uuidString: row["id"]),
            let verdict = TopicCandidate.Verdict(rawValue: row["verdict"] ?? "")
      else { return nil }
      let materials = try String.fetchAll(db, sql: """
        SELECT task_id FROM topic_candidate_materials WHERE candidate_id = ?
        """, arguments: [row["id"] as String? ?? ""]).compactMap { TaskID($0) }
      return TopicCandidate(
        id: uuid,
        dayStartMilliseconds: row["day_start_ms"] ?? 0,
        title: row["title"] ?? "",
        summary: row["summary"] ?? "",
        materialTaskIDs: materials,
        isOutOfBounds: (row["is_out_of_bounds"] as Int? ?? 0) == 1,
        verdict: verdict,
        createdAtMilliseconds: row["created_at_ms"] ?? 0
      )
    }
  }

  public func noteID(matchingTitle title: String) throws -> TaskID? {
    let normalized = WikiLink.normalizedTitle(title)
    guard !normalized.isEmpty else { return nil }
    return try database.read { db in
      // 大小写与首尾空白不参与匹配：要求人记住当初标题的大小写会让链接经常断掉。
      // 同名多条时取最近更新的那条——那是用户刚写过、最可能指的那一条。
      let row = try Row.fetchOne(db, sql: """
        SELECT t.id AS id
        \(Self.latestNoteSnapshotJoin)
          AND lower(trim(COALESCE(s.title, ''))) = ?
        ORDER BY t.updated_at_ms DESC
        LIMIT 1
        """, arguments: [normalized])
      guard let row else { return nil }
      let id: TaskID = requiredID(row["id"])
      return id
    }
  }

  public func noteTitles() throws -> [String] {
    try database.read { db in
      try String.fetchAll(db, sql: """
        SELECT COALESCE(s.title, '') AS title
        \(Self.latestNoteSnapshotJoin)
          AND COALESCE(s.title, '') <> ''
        ORDER BY t.updated_at_ms DESC
        """)
    }
  }

  public func notesLinking(toTitle title: String) throws -> [NoteBacklink] {
    let normalized = WikiLink.normalizedTitle(title)
    guard !normalized.isEmpty else { return [] }
    // SQL 只做粗筛：把正文里出现过 `[[…标题…]]` 的行捞出来，是否真的是一条
    // 指向本篇的链接，交给 WikiLink 用同一套解析判定。让 SQL 去理解链接语法
    // 会立刻和编辑器、跳转两处的口径分家。
    let rows = try database.read { db in
      try Row.fetchAll(db, sql: """
        SELECT t.id AS id, COALESCE(s.title, '') AS title, s.body_text AS body_text
        \(Self.latestNoteSnapshotJoin)
          AND lower(COALESCE(s.body_text, '')) LIKE ? ESCAPE '\\'
        ORDER BY t.updated_at_ms DESC
        """, arguments: ["%[[%\(escapedLikePattern(normalized))%]]%"])
    }
    return rows.compactMap { row -> NoteBacklink? in
      let body: String = row["body_text"] ?? ""
      let links = WikiLink.targets(in: body).map(WikiLink.normalizedTitle)
      guard links.contains(normalized) else { return nil }
      let id: TaskID = requiredID(row["id"])
      let title: String = row["title"] ?? ""
      return NoteBacklink(id: id, title: title.isEmpty ? UserNoteDocument.untitledTitle : title)
    }
  }

  public func alignArchiveTaskTime(taskID: TaskID, originalMilliseconds: Int64) throws {
    try database.write { db in
      // 只往前挪：已经是原始时间（或更早）的不动；之后的总结等会照常把 updated_at 推到当下。
      try db.execute(
        sql: """
          UPDATE tasks
          SET created_at_ms = MIN(created_at_ms, ?), updated_at_ms = MIN(updated_at_ms, ?)
          WHERE id = ? AND created_at_ms > ?
          """,
        arguments: [originalMilliseconds, originalMilliseconds, taskID.rawValue, originalMilliseconds]
      )
    }
  }

  public func updateTaskTitle(
    taskID: TaskID,
    title: String,
    updatedAtMilliseconds: Int64
  ) throws {
    try database.write { db in
      // 标题挂在 snapshot 上而不是 tasks 上——列表读的也是最新那一条的 title，
      // 所以改名要落到 MAX(sequence) 这条，否则列表看不到变化。
      try db.execute(sql: """
        UPDATE content_snapshots SET title = ?
        WHERE task_id = ?
          AND sequence = (SELECT MAX(sequence) FROM content_snapshots WHERE task_id = ?)
        """, arguments: [title, taskID.rawValue, taskID.rawValue])
      guard db.changesCount == 1 else { throw RepositoryFailure.notFound }
      try db.execute(
        sql: "UPDATE tasks SET updated_at_ms = MAX(updated_at_ms, ?) WHERE id = ?",
        arguments: [updatedAtMilliseconds, taskID.rawValue]
      )
    }
  }

  public func isMediaContentReferenced(contentSHA256: String) throws -> Bool {
    try database.read { db in
      (try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM media_assets WHERE content_sha256 = ? LIMIT 1",
        arguments: [contentSHA256]
      ) ?? 0) == 1
    }
  }

  private func replayResult(deliveryKey: String, contractVersion: Int, payloadDigest: String) throws -> AcceptCaptureResult? {
    try database.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT capture_contract_version, payload_sha256, task_id, snapshot_id FROM capture_deliveries WHERE delivery_key = ?", arguments: [deliveryKey]) else { return nil }
      let existing: String = row["payload_sha256"]
      let existingVersion: Int = row["capture_contract_version"]
      guard existing == payloadDigest, existingVersion == contractVersion else { throw RepositoryFailure.captureIdempotencyConflict }
      return AcceptCaptureResult(taskID: requiredID(row["task_id"]), snapshotID: requiredID(row["snapshot_id"]), taskWasCreated: false, snapshotWasCreated: false, deliveryWasReplayed: true)
    }
  }

  private func assignTags(
    _ candidates: [HistoryTag],
    to taskID: TaskID,
    db: Database,
    createdAtMilliseconds: Int64
  ) throws {
    guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
      throw RepositoryFailure.notFound
    }
    var assigned = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM task_tags WHERE task_id = ?", arguments: [taskID.rawValue]) ?? 0
    for candidate in candidates {
      let tagID: Int64
      if let existing = try Int64.fetchOne(db, sql: "SELECT id FROM tags WHERE normalized_name = ? COLLATE NOCASE", arguments: [candidate.normalizedName]) {
        tagID = existing
      } else {
        try db.execute(
          sql: "INSERT INTO tags (normalized_name, display_name, created_at_ms) VALUES (?, ?, ?)",
          arguments: [candidate.normalizedName, candidate.name, createdAtMilliseconds]
        )
        tagID = db.lastInsertedRowID
      }
      let alreadyAssigned = try Int.fetchOne(
        db,
        sql: "SELECT 1 FROM task_tags WHERE task_id = ? AND tag_id = ?",
        arguments: [taskID.rawValue, tagID]
      ) == 1
      guard !alreadyAssigned else { continue }
      guard assigned < HistoryTagNormalizer.maximumTagsPerTask else { break }
      try db.execute(
        sql: "INSERT INTO task_tags (task_id, tag_id, created_at_ms) VALUES (?, ?, ?)",
        arguments: [taskID.rawValue, tagID, createdAtMilliseconds]
      )
      assigned += 1
    }
  }

  private func existingRun(_ command: CreateRunCommand) throws -> CreateRunResult? {
    try database.read { db in
      guard let row = try Row.fetchOne(db, sql: "SELECT * FROM runs WHERE idempotency_key = ?", arguments: [command.idempotencyKey]) else { return nil }
      guard runMatches(row, command) else { throw RepositoryFailure.runIdempotencyConflict }
      return CreateRunResult(runID: requiredID(row["id"]), wasCreated: false)
    }
  }

  private func runMatches(_ row: Row, _ command: CreateRunCommand) -> Bool {
    let task: String = row["task_id"], snapshot: String = row["snapshot_id"], kind: String = row["kind"]
    let rerun: String? = row["rerun_of_run_id"], language: String? = row["target_language"]
    return task == command.taskID.rawValue && snapshot == command.snapshotID.rawValue && kind == command.kind.rawValue && rerun == command.rerunOfRunID?.rawValue && language == command.targetLanguage
  }

  /// 笔记在列表里的预览。
  ///
  /// 跳过与标题重复的那个一级标题行：标题就在预览正上方，再念一遍是白占一行。
  /// 其余 Markdown 记号保留——`- ` 这样的符号本身就说明了「这条是个清单」。
  static func notePreview(from body: String, title: String?) -> String? {
    var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    while let first = lines.first {
      let trimmed = first.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { lines.removeFirst(); continue }
      guard trimmed.hasPrefix("# ") else { break }
      let heading = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
      guard heading == title?.trimmingCharacters(in: .whitespaces) else { break }
      lines.removeFirst()
    }
    let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    return joined.isEmpty ? nil : String(joined.prefix(240))
  }

  private static let creatorSelectSQL = """
    c.id, c.platform, c.author_id, c.profile_url, c.display_name, c.avatar_url, c.pinned_rank,
    c.created_at_ms, c.updated_at_ms,
    (
      -- 最近一条作品存进来的时间：「全部博主」页「按最近保存」排序用（2026-10-12 走查 #34）。
      -- 放进回收站的作品不算，和下面的条数同一口径。
      SELECT MAX(wt.created_at_ms)
      FROM creator_works w
      INNER JOIN tasks wt ON wt.id = w.task_id AND wt.deleted_at_ms IS NULL
      WHERE w.creator_id = c.id
    ) AS last_saved_at_ms,
    (
      -- 放进回收站的作品不计入「已保存 N 篇」：博主卡上的数字必须和点进去
      -- 看到的列表一致。
      SELECT COUNT(*)
      FROM creator_works w
      INNER JOIN tasks wt ON wt.id = w.task_id AND wt.deleted_at_ms IS NULL
      WHERE w.creator_id = c.id
    ) AS saved_work_count
    """

  private func attachCreatorWorkLocked(db: Database, creatorID: CreatorID, taskID: TaskID) throws {
    guard try Int.fetchOne(db, sql: "SELECT 1 FROM creators WHERE id = ?", arguments: [creatorID.rawValue]) == 1 else {
      throw RepositoryFailure.notFound
    }
    guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
      throw RepositoryFailure.notFound
    }
    if let existing: String = try String.fetchOne(
      db,
      sql: "SELECT creator_id FROM creator_works WHERE task_id = ?",
      arguments: [taskID.rawValue]
    ) {
      if existing == creatorID.rawValue { return }
      throw RepositoryFailure.invalidInput
    }
    try db.execute(
      sql: "INSERT INTO creator_works (creator_id, task_id) VALUES (?, ?)",
      arguments: [creatorID.rawValue, taskID.rawValue]
    )
  }

  private func loadCreatorSummary(db: Database, platform: String, authorID: String) throws -> CreatorSummary? {
    try loadCreatorSummaries(
      db: db,
      sql: """
        SELECT \(Self.creatorSelectSQL)
        FROM creators c
        WHERE c.platform = ? AND c.author_id = ?
        """,
      arguments: [platform, authorID]
    ).first
  }

  private func loadCreatorSummaries(db: Database, sql: String, arguments: StatementArguments) throws -> [CreatorSummary] {
    try Row.fetchAll(db, sql: sql, arguments: arguments).compactMap(makeCreatorSummary)
  }

  private func makeCreatorSummary(_ row: Row) -> CreatorSummary? {
    let rawID: String = row["id"]
    let platform: String = row["platform"]
    let authorID: String = row["author_id"]
    guard let id = CreatorID(rawID),
          let identity = CreatorIdentity(platform: platform, authorID: authorID)
    else { return nil }
    let name: String? = row["display_name"]
    let avatar: String? = row["avatar_url"]
    let rank: Int? = row["pinned_rank"]
    let saved: Int = row["saved_work_count"] ?? 0
    let profileURL: String = row["profile_url"]
    return .init(
      id: id,
      identity: identity,
      profileURL: profileURL,
      displayName: name,
      avatarURL: avatar,
      pinnedRank: rank,
      savedWorkCount: saved,
      createdAtMilliseconds: row["created_at_ms"],
      updatedAtMilliseconds: row["updated_at_ms"],
      lastSavedAtMilliseconds: row["last_saved_at_ms"] as Int64?
    )
  }

  private func historyRow(_ row: Row) throws -> HistoryRowProjection {
    let canonical: String = row["canonical_url"]
    let kindRaw: String? = row["kind"], statusRaw: String? = row["status"]
    let previewData: Data? = row["artifact_preview_utf8"]
    var preview = previewData.map { boundedPreview(from: $0, scalarLimit: 240) }
    let sourceBody: Data? = row["source_body_utf8"]
    let frontmatter = sourceBody.map { MarkdownNoteFrontmatter.parse(boundedPreview(from: $0, scalarLimit: 8_192)) }
    // 笔记没有总结产物，列表行于是只剩一个标题和一个日期，看不出里面写了什么。
    // 拿正文开头补上——那正是想在列表里看到的东西。
    if preview == nil, canonical.hasPrefix(HistoryPlatformDisplay.noteURLPrefix), let sourceBody {
      preview = Self.notePreview(
        from: boundedPreview(from: sourceBody, scalarLimit: 1_024),
        title: row["title"]
      )
    }
    let hasTranscript = (row["has_transcript"] as Int64? ?? 0) == 1
    let hasMedia = (row["has_media"] as Int64? ?? 0) == 1
    // 转写过的就不算失败了（先失败、后来换方式转好了的）。
    let transcriptionFailed: Bool? = !hasTranscript && (row["transcription_failed"] as Int64? ?? 0) == 1 ? true : nil
    let hasSummary = (row["has_summary"] as Int64? ?? 0) == 1
    let hasMindMap = (row["has_mind_map"] as Int64? ?? 0) == 1
    let isFavorite = (row["is_favorite"] as Int64? ?? 0) == 1
    // 笔记的 URL 是 `linkdigest-note:<uuid>`，没有 host 段，URLComponents 给回
    // 空串——列表行于是拿空串去查图标，落进「用首字母画个徽标」的兜底，画出来
    // 是个看不懂的方块。这里和导航计数用的是同一个 host 口径。
    let host: String = if canonical.hasPrefix(HistoryPlatformDisplay.noteURLPrefix) {
      HistoryPlatformDisplay.noteHost
    } else if canonical.hasPrefix(HistoryPlatformDisplay.draftURLPrefix) {
      HistoryPlatformDisplay.draftHost
    } else if canonical.hasPrefix(HistoryPlatformDisplay.workURLPrefix) {
      HistoryPlatformDisplay.workHost
    } else {
      URLComponents(string: canonical)?.host ?? ""
    }
    let sourcePreview = frontmatter.flatMap { MarkdownNoteFrontmatter.directorySourcePreview(fromBody: $0.body) }
    let tagNames = (row["tag_names"] as String?)?.split(separator: "\u{1F}").map(String.init)
    return HistoryRowProjection(taskID: requiredID(row["id"]), title: row["title"], canonicalURL: canonical, host: host, sourceLabel: row["source_label"] ?? "", latestRunKind: kindRaw.flatMap(RunKind.init), latestRunStatus: statusRaw.flatMap(RunStatus.init), latestModel: row["model"], updatedAtMilliseconds: row["updated_at_ms"], createdAtMilliseconds: row["created_at_ms"], latestRunAtMilliseconds: row["latest_run_at_ms"], usageCost: try usage(row), artifactPreview: preview, sourcePreview: sourcePreview, author: frontmatter?.author, published: frontmatter?.published, hasTranscript: hasTranscript, hasMedia: hasMedia, transcriptionFailed: transcriptionFailed, hasSummary: hasSummary, hasMindMap: hasMindMap, isFavorite: isFavorite, coverURL: frontmatter?.previewCoverURL, likes: frontmatter?.likes, comments: frontmatter?.comments, shares: frontmatter?.shares, collects: frontmatter?.collects, views: frontmatter?.views, tagNames: tagNames)
  }

  private func detail(db: Database, taskID: TaskID) throws -> HistoryDetailProjection {
    guard let taskRow = try Row.fetchOne(db, sql: "SELECT * FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) else { throw RepositoryFailure.notFound }
    let task = HistoryTask(id: requiredID(taskRow["id"]), canonicalURL: taskRow["canonical_url"], canonicalizationVersion: taskRow["canonicalization_version"], createdAtMilliseconds: taskRow["created_at_ms"], updatedAtMilliseconds: taskRow["updated_at_ms"])
    var snapshots = try Row.fetchAll(db, sql: "SELECT *, CAST(body_text AS BLOB) AS body_utf8 FROM content_snapshots WHERE task_id = ? ORDER BY sequence", arguments: [taskID.rawValue]).map(snapshot)
    if let effectiveID = try effectiveSnapshotID(db: db, taskID: taskID),
       let index = snapshots.firstIndex(where: { $0.id == effectiveID }),
       index != snapshots.indices.last {
      snapshots.append(snapshots.remove(at: index))
    }
    let rows = try Row.fetchAll(db, sql: "SELECT r.*, a.id AS artifact_id, a.content_format, a.completeness AS artifact_completeness, CAST(a.body_text AS BLOB) AS artifact_body_utf8, a.created_at_ms AS artifact_created_at_ms, a.updated_at_ms AS artifact_updated_at_ms FROM runs r LEFT JOIN artifacts a ON a.run_id = r.id WHERE r.task_id = ? ORDER BY r.created_at_ms, r.id", arguments: [taskID.rawValue])
    // 同一链接重抓后可能有多份媒体（作者换过视频）。转写归属要看到全部媒体，
    // 只取最新一条会让「新视频 + 旧转写」拼在一起；`media` 仍是最新一条。
    let mediaAssets = try Row.fetchAll(
      db,
      sql: """
        SELECT * FROM media_assets
        WHERE task_id = ?
        ORDER BY created_at_ms DESC, id DESC
        """,
      arguments: [taskID.rawValue]
    ).compactMap { try? mediaAsset($0) }
    // V2 capture_deliveries always ingested a MediaDescriptor. Ephemeral URLs
    // are never stored; this flag is the durable "this task had session media"
    // fact used by history UI after the in-memory descriptor is replaced.
    let hadMediaDescriptor = try Bool.fetchOne(
      db,
      sql: """
        SELECT EXISTS(
          SELECT 1 FROM capture_deliveries
          WHERE task_id = ? AND capture_contract_version = 2
        )
        """,
      arguments: [taskID.rawValue]
    ) ?? false
    let isFavorite = (taskRow["is_favorite"] as Int64? ?? 0) == 1
    return HistoryDetailProjection(
      task: task,
      snapshots: snapshots,
      runs: try rows.map(runDetail),
      tags: try tags(db: db, taskID: taskID),
      media: mediaAssets.first,
      mediaAssets: mediaAssets,
      hadMediaDescriptor: hadMediaDescriptor,
      isFavorite: isFavorite
    )
  }

  private func mediaAsset(_ row: Row) throws -> MediaAsset {
    let statusRaw: String = row["transcription_status"]
    guard let status = TranscriptionStatus(rawValue: statusRaw) else {
      throw RepositoryFailure.integrityCheckFailed
    }
    let snapshotRaw: String? = row["snapshot_id"]
    return MediaAsset(
      id: row["id"],
      taskID: requiredID(row["task_id"]),
      snapshotID: snapshotRaw.flatMap { ContentSnapshotID($0) },
      relativePath: row["relative_path"],
      fileBookmark: row["file_bookmark"],
      contentSHA256: row["content_sha256"],
      byteSize: row["byte_size"],
      durationSeconds: row["duration_seconds"],
      platform: row["platform"],
      author: row["author"],
      transcriptionStatus: status,
      createdAtMilliseconds: row["created_at_ms"]
    )
  }

  private func tags(db: Database, taskID: TaskID) throws -> [HistoryTag] {
    try Row.fetchAll(db, sql: """
      SELECT tag.display_name, tag.normalized_name
      FROM task_tags tt
      INNER JOIN tags tag ON tag.id = tt.tag_id
      WHERE tt.task_id = ?
      ORDER BY tag.normalized_name COLLATE NOCASE, tag.id
      """, arguments: [taskID.rawValue]).compactMap(tag)
  }

  private func tag(_ row: Row) -> HistoryTag? {
    guard
      let display: String = row["display_name"],
      let normalized: String = row["normalized_name"],
      let normalizedValue = HistoryTagNormalizer.normalized(display),
      normalizedValue.normalizedName == normalized
    else {
      return nil
    }
    return normalizedValue
  }

  private func snapshot(_ row: Row) -> ContentSnapshot {
    let bodyData: Data = row["body_utf8"]
    let body = String(decoding: bodyData, as: UTF8.self)
    let usedCookieV1: Int = row["used_cookie"]
    let usedCookieV2: Int = row["used_cookie_v2"]
    return ContentSnapshot(id: requiredID(row["id"]), taskID: requiredID(row["task_id"]), sequence: row["sequence"], envelopeCreatedAtMilliseconds: row["envelope_created_at_ms"], capturedAtMilliseconds: row["captured_at_ms"], sourceKind: row["source_kind"], sourceURL: row["source_url"], title: row["title"], platform: row["platform"], captureMethod: row["capture_method"], completeness: row["completeness"], bodyText: body, characterCount: row["character_count"], bodySHA256: row["body_sha256"], sourceLabel: row["source_label"], usedCookie: usedCookieV1 != 0 || usedCookieV2 != 0)
  }

  private func runDetail(_ row: Row) throws -> HistoryDetailProjection.RunDetail {
    let retryableInt: Int? = row["failure_retryable"]
    let run = HistoryRun(id: requiredID(row["id"]), taskID: requiredID(row["task_id"]), snapshotID: requiredID(row["snapshot_id"]), idempotencyKey: row["idempotency_key"], rerunOfRunID: optionalID(row["rerun_of_run_id"]), kind: RunKind(rawValue: row["kind"])!, targetLanguage: row["target_language"], status: RunStatus(rawValue: row["status"])!, providerProfileID: row["provider_profile_id"], providerKind: row["provider_kind"], providerBaseURL: row["provider_base_url"], providerAPIMode: row["provider_api_mode"], model: row["model"], createdAtMilliseconds: row["created_at_ms"], startedAtMilliseconds: row["started_at_ms"], finishedAtMilliseconds: row["finished_at_ms"], failureCode: row["failure_code"], failureRetryable: retryableInt.map { $0 != 0 }, usageCost: try usage(row))
    let artifact: HistoryArtifact?
    if let raw: String = row["artifact_id"] {
      let bodyData: Data = row["artifact_body_utf8"]
      guard let body = String(data: bodyData, encoding: .utf8) else { throw RepositoryFailure.integrityCheckFailed }
      artifact = HistoryArtifact(id: requiredID(raw), runID: run.id, contentFormat: ArtifactContentFormat(rawValue: row["content_format"])!, completeness: ArtifactCompleteness(rawValue: row["artifact_completeness"])!, bodyText: body, createdAtMilliseconds: row["artifact_created_at_ms"], updatedAtMilliseconds: row["artifact_updated_at_ms"])
    } else { artifact = nil }
    return .init(run: run, artifact: artifact)
  }

  private func usage(_ row: Row) throws -> RunUsageCost {
    try RunUsageCost.validated(inputTokens: row["input_tokens"], outputTokens: row["output_tokens"], totalTokens: row["total_tokens"], costAmountMicros: row["cost_amount_micros"], costCurrencyCode: row["cost_currency_code"])
  }

  private func effectiveSnapshotID(db: Database, taskID: TaskID) throws -> ContentSnapshotID? {
    let raw: String? = try String.fetchOne(
      db,
      sql: """
        SELECT COALESCE(
          (
            SELECT combined.snapshot_id
            FROM (
              SELECT snapshot_id, attempt_generation, id
              FROM task_transcription_evidence
              WHERE task_id = ?
              UNION ALL
              SELECT snapshot_id, attempt_generation, id
              FROM media_transcription_evidence
              WHERE task_id = ?
            ) combined
            ORDER BY combined.attempt_generation DESC, combined.id DESC
            LIMIT 1
          ),
          (
            SELECT id
            FROM content_snapshots
            WHERE task_id = ?
            ORDER BY sequence DESC
            LIMIT 1
          )
        )
        """,
      arguments: [taskID.rawValue, taskID.rawValue, taskID.rawValue]
    )
    return raw.flatMap(ContentSnapshotID.init)
  }

  /// One task-wide owner sequence shared by durable-media and transient V2
  /// transcription, so neither path can complete late over the other.
  private func latestTranscriptionGeneration(db: Database, taskID: TaskID) throws -> Int64 {
    try Int64.fetchOne(db, sql: """
      SELECT MAX(generation) FROM (
        SELECT transcription_attempt_generation AS generation FROM media_assets WHERE task_id = ?
        UNION ALL
        SELECT attempt_generation AS generation FROM media_transcription_evidence WHERE task_id = ?
        UNION ALL
        SELECT generation FROM task_transcription_attempts WHERE task_id = ?
        UNION ALL
        SELECT attempt_generation AS generation FROM task_transcription_evidence WHERE task_id = ?
      )
      """, arguments: [taskID.rawValue, taskID.rawValue, taskID.rawValue, taskID.rawValue]) ?? 0
  }

  private func milliseconds(_ string: String) -> Int64? {
    let standard = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter(); fractional.formatOptions.insert(.withFractionalSeconds)
    guard let date = standard.date(from: string) ?? fractional.date(from: string) else { return nil }
    return Int64((date.timeIntervalSince1970 * 1_000).rounded())
  }
}

private func boundedPreview(from data: Data, scalarLimit: Int) -> String {
  var length = data.count
  while length > 0 {
    if let prefix = String(data: data.prefix(length), encoding: .utf8) {
      return String(prefix.unicodeScalars.prefix(scalarLimit))
    }
    length -= 1
  }
  return ""
}

/// 把用户输入包成一个 FTS5 短语。
///
/// trigram 索引上的短语匹配就是子串匹配，所以整串引起来即可；内部的双引号按
/// FTS5 的规矩翻倍转义。不引号的话 `-` `*` `:` 这些会被当成查询语法，用户搜
/// 「a-b」会变成「a NOT b」这种他完全没想要的东西。
func ftsSubstringPhrase(_ value: String) -> String {
  "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
}

private func escapedLikePattern(_ value: String) -> String {
  value
    .replacingOccurrences(of: "\\", with: "\\\\")
    .replacingOccurrences(of: "%", with: "\\%")
    .replacingOccurrences(of: "_", with: "\\_")
}

private func requiredID<ID: HistoryIdentifier>(_ raw: String) -> ID { ID(raw)! }
private func optionalID<ID: HistoryIdentifier>(_ raw: String?) -> ID? { raw.flatMap(ID.init) }
private func validUUID(_ raw: String) -> Bool {
  UUID(uuidString: raw)?.uuidString.lowercased() == raw
}
private func validFact(_ value: String, minimum: Int = 1, maximum: Int) -> Bool {
  let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
  return trimmed == value && (minimum ... maximum).contains(value.count)
}
private func validOptionalFact(_ value: String?, minimum: Int = 1, maximum: Int) -> Bool {
  value.map { validFact($0, minimum: minimum, maximum: maximum) } ?? true
}

// MARK: - Mind maps

extension GRDBHistoryRepository: MindMapStoring {
  public func saveMindMap(_ record: TaskMindMapRecord) throws {
    let outlineJSON: String
    do {
      outlineJSON = String(decoding: try JSONEncoder().encode(record.outline), as: UTF8.self)
    } catch { throw RepositoryFailure.invalidInput }
    guard !record.themeID.isEmpty, record.themeID.count <= 64 else {
      throw RepositoryFailure.invalidInput
    }
    try database.write { db in
      guard let storedTask: String = try String.fetchOne(
        db, sql: "SELECT id FROM tasks WHERE id = ?", arguments: [record.taskID.rawValue]
      ), storedTask == record.taskID.rawValue else { throw RepositoryFailure.invalidInput }
      try db.execute(
        sql: """
          INSERT INTO task_mind_maps
            (task_id, outline_json, theme_id, user_edited, provider, model,
             prompt_tokens, completion_tokens, total_tokens, created_at_ms, updated_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(task_id) DO UPDATE SET
            outline_json = excluded.outline_json,
            theme_id = excluded.theme_id,
            user_edited = excluded.user_edited,
            provider = excluded.provider,
            model = excluded.model,
            prompt_tokens = excluded.prompt_tokens,
            completion_tokens = excluded.completion_tokens,
            total_tokens = excluded.total_tokens,
            updated_at_ms = excluded.updated_at_ms
          """,
        arguments: [
          record.taskID.rawValue, outlineJSON, record.themeID, record.userEdited ? 1 : 0,
          record.provider, record.model, record.promptTokens, record.completionTokens,
          record.totalTokens, record.createdAtMilliseconds, record.updatedAtMilliseconds,
        ]
      )
    }
  }

  public func loadMindMap(taskID: TaskID) throws -> TaskMindMapRecord? {
    try database.read { db in
      guard let row = try Row.fetchOne(
        db, sql: "SELECT * FROM task_mind_maps WHERE task_id = ?", arguments: [taskID.rawValue]
      ) else { return nil }
      let outlineJSON: String = row["outline_json"]
      guard let outline = try? JSONDecoder().decode(
        MindMapOutline.self, from: Data(outlineJSON.utf8)
      ) else { return nil }
      return TaskMindMapRecord(
        taskID: taskID,
        outline: outline,
        themeID: row["theme_id"],
        userEdited: (row["user_edited"] as Int64? ?? 0) == 1,
        provider: row["provider"],
        model: row["model"],
        promptTokens: (row["prompt_tokens"] as Int64?).map(Int.init),
        completionTokens: (row["completion_tokens"] as Int64?).map(Int.init),
        totalTokens: (row["total_tokens"] as Int64?).map(Int.init),
        createdAtMilliseconds: row["created_at_ms"],
        updatedAtMilliseconds: row["updated_at_ms"]
      )
    }
  }

  public func deleteMindMap(taskID: TaskID) throws {
    try database.write { db in
      try db.execute(sql: "DELETE FROM task_mind_maps WHERE task_id = ?", arguments: [taskID.rawValue])
    }
  }
}

// MARK: - Token ledger

extension GRDBHistoryRepository: TokenUsageRecording {
  public func appendTokenUsage(_ usage: TaskTokenUsage) throws {
    guard !usage.operation.isEmpty, usage.operation.count <= 64 else {
      throw RepositoryFailure.invalidInput
    }
    try database.write { db in
      guard let storedTask: String = try String.fetchOne(
        db, sql: "SELECT id FROM tasks WHERE id = ?", arguments: [usage.taskID.rawValue]
      ), storedTask == usage.taskID.rawValue else { throw RepositoryFailure.invalidInput }
      try db.execute(
        sql: """
          INSERT INTO task_token_usages
            (id, task_id, operation, prompt_tokens, completion_tokens, total_tokens, created_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          UUID().uuidString.lowercased(), usage.taskID.rawValue, usage.operation,
          usage.promptTokens, usage.completionTokens, usage.totalTokens,
          usage.createdAtMilliseconds,
        ]
      )
    }
  }

  public func ledgerTokenTotals(taskID: TaskID) throws -> TaskTokenTotals {
    try database.read { db in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT COALESCE(SUM(prompt_tokens), 0) AS p,
                 COALESCE(SUM(completion_tokens), 0) AS c,
                 COALESCE(SUM(total_tokens), 0) AS t
          FROM task_token_usages WHERE task_id = ?
          """,
        arguments: [taskID.rawValue]
      )
      return TaskTokenTotals(
        promptTokens: Int(row?["p"] as Int64? ?? 0),
        completionTokens: Int(row?["c"] as Int64? ?? 0),
        totalTokens: Int(row?["t"] as Int64? ?? 0)
      )
    }
  }
}

// MARK: - Annotations (excerpts + note)

extension GRDBHistoryRepository: AnnotationStoring {
  public func saveNote(taskID: TaskID, body: String, updatedAtMilliseconds: Int64) throws {
    try database.write { db in
      guard let stored: String = try String.fetchOne(
        db, sql: "SELECT id FROM tasks WHERE id = ?", arguments: [taskID.rawValue]
      ), stored == taskID.rawValue else { throw RepositoryFailure.invalidInput }
      if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        try db.execute(sql: "DELETE FROM task_notes WHERE task_id = ?", arguments: [taskID.rawValue])
      } else {
        try db.execute(
          sql: """
            INSERT INTO task_notes (task_id, body, updated_at_ms) VALUES (?, ?, ?)
            ON CONFLICT(task_id) DO UPDATE SET body = excluded.body, updated_at_ms = excluded.updated_at_ms
            """,
          arguments: [taskID.rawValue, body, updatedAtMilliseconds]
        )
      }
    }
  }

  public func loadNote(taskID: TaskID) throws -> String? {
    try database.read { db in
      try String.fetchOne(db, sql: "SELECT body FROM task_notes WHERE task_id = ?", arguments: [taskID.rawValue])
    }
  }

  public func addExcerpt(_ excerpt: TaskExcerpt) throws {
    let text = excerpt.excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count <= 4_000 else { throw RepositoryFailure.invalidInput }
    try database.write { db in
      guard let stored: String = try String.fetchOne(
        db, sql: "SELECT id FROM tasks WHERE id = ?", arguments: [excerpt.taskID.rawValue]
      ), stored == excerpt.taskID.rawValue else { throw RepositoryFailure.invalidInput }
      try db.execute(
        sql: "INSERT INTO task_excerpts (id, task_id, excerpt, created_at_ms) VALUES (?, ?, ?, ?)",
        arguments: [excerpt.id, excerpt.taskID.rawValue, text, excerpt.createdAtMilliseconds]
      )
    }
  }

  public func listExcerpts(taskID: TaskID) throws -> [TaskExcerpt] {
    try database.read { db in
      try Row.fetchAll(
        db,
        sql: "SELECT * FROM task_excerpts WHERE task_id = ? ORDER BY created_at_ms, id",
        arguments: [taskID.rawValue]
      ).map { row in
        TaskExcerpt(
          id: row["id"], taskID: taskID, excerpt: row["excerpt"],
          createdAtMilliseconds: row["created_at_ms"]
        )
      }
    }
  }

  public func deleteExcerpt(id: String, taskID: TaskID) throws {
    try database.write { db in
      try db.execute(
        sql: "DELETE FROM task_excerpts WHERE id = ? AND task_id = ?",
        arguments: [id, taskID.rawValue]
      )
    }
  }
}

// MARK: - Reformat (整理排版产物)

extension GRDBHistoryRepository: ReformatStoring {
  public func saveReformat(_ record: TaskReformatRecord) throws {
    guard !record.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw RepositoryFailure.invalidInput
    }
    try database.write { db in
      guard let storedTask: String = try String.fetchOne(
        db, sql: "SELECT id FROM tasks WHERE id = ?", arguments: [record.taskID.rawValue]
      ), storedTask == record.taskID.rawValue else { throw RepositoryFailure.invalidInput }
      try db.execute(
        sql: """
          INSERT INTO task_reformats
            (task_id, body_text, user_edited, is_partial, provider, model,
             prompt_tokens, completion_tokens, total_tokens, created_at_ms, updated_at_ms)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(task_id) DO UPDATE SET
            body_text = excluded.body_text,
            user_edited = excluded.user_edited,
            is_partial = excluded.is_partial,
            provider = excluded.provider,
            model = excluded.model,
            prompt_tokens = excluded.prompt_tokens,
            completion_tokens = excluded.completion_tokens,
            total_tokens = excluded.total_tokens,
            updated_at_ms = excluded.updated_at_ms
          """,
        arguments: [
          record.taskID.rawValue, record.bodyText, record.userEdited ? 1 : 0,
          record.isPartial ? 1 : 0, record.provider, record.model,
          record.promptTokens, record.completionTokens, record.totalTokens,
          record.createdAtMilliseconds, record.updatedAtMilliseconds,
        ]
      )
    }
  }

  public func loadReformat(taskID: TaskID) throws -> TaskReformatRecord? {
    try database.read { db in
      guard let row = try Row.fetchOne(
        db, sql: "SELECT * FROM task_reformats WHERE task_id = ?", arguments: [taskID.rawValue]
      ) else { return nil }
      return TaskReformatRecord(
        taskID: taskID,
        bodyText: row["body_text"],
        userEdited: (row["user_edited"] as Int64? ?? 0) == 1,
        isPartial: (row["is_partial"] as Int64? ?? 0) == 1,
        provider: row["provider"],
        model: row["model"],
        promptTokens: (row["prompt_tokens"] as Int64?).map(Int.init),
        completionTokens: (row["completion_tokens"] as Int64?).map(Int.init),
        totalTokens: (row["total_tokens"] as Int64?).map(Int.init),
        createdAtMilliseconds: row["created_at_ms"],
        updatedAtMilliseconds: row["updated_at_ms"]
      )
    }
  }

  public func deleteReformat(taskID: TaskID) throws {
    try database.write { db in
      try db.execute(sql: "DELETE FROM task_reformats WHERE task_id = ?", arguments: [taskID.rawValue])
    }
  }
}

// MARK: - Transcript paragraph timing

extension GRDBHistoryRepository: TranscriptParagraphStoring {
  public func saveTranscriptParagraphs(_ paragraphs: [TranscriptParagraph], snapshotID: String) throws {
    try database.write { db in
      guard let stored: String = try String.fetchOne(
        db, sql: "SELECT id FROM content_snapshots WHERE id = ?", arguments: [snapshotID]
      ), stored == snapshotID else { throw RepositoryFailure.invalidInput }
      // 覆盖式：先清空再写。重新转写同一条时，旧分段必须整批消失，否则新稿短了
      // 就会拖着一截对不上的尾巴。
      try db.execute(sql: "DELETE FROM transcript_paragraphs WHERE snapshot_id = ?", arguments: [snapshotID])
      for (ordinal, paragraph) in paragraphs.enumerated() {
        try db.execute(
          sql: """
            INSERT INTO transcript_paragraphs (snapshot_id, ordinal, start_ms, end_ms, text)
            VALUES (?, ?, ?, ?, ?)
            """,
          arguments: [snapshotID, ordinal, paragraph.startMilliseconds, paragraph.endMilliseconds, paragraph.text]
        )
      }
    }
  }

  public func loadTranscriptParagraphs(snapshotID: String) throws -> [TranscriptParagraph] {
    try database.read { db in
      try Row.fetchAll(
        db,
        sql: "SELECT start_ms, end_ms, text FROM transcript_paragraphs WHERE snapshot_id = ? ORDER BY ordinal",
        arguments: [snapshotID]
      ).map { row in
        TranscriptParagraph(
          startMilliseconds: row["start_ms"],
          endMilliseconds: row["end_ms"],
          text: row["text"]
        )
      }
    }
  }

  public func deleteTranscriptParagraphs(snapshotID: String) throws {
    try database.write { db in
      try db.execute(sql: "DELETE FROM transcript_paragraphs WHERE snapshot_id = ?", arguments: [snapshotID])
    }
  }
}

// MARK: - 阅读进度

/// 「这篇读到哪了」从 UserDefaults 搬进库（Migration023）。
///
/// 搬家的三个理由都在 Migration023 的注释里；这里只补一条实现上的选择：
/// 写入用 UPSERT 而不是先查后写。阅读位置是滚动时高频写的东西，两步操作在
/// 多窗口下会互相覆盖，而 UPSERT 是单条语句、原子的。
extension GRDBHistoryRepository: ReadingProgressStoring {
  public func readingPosition(taskID: TaskID) throws -> Double? {
    try database.read { db in
      try Double.fetchOne(
        db,
        sql: "SELECT position FROM reading_progress WHERE task_id = ?",
        arguments: [taskID.rawValue]
      )
    }
  }

  public func saveReadingPosition(_ position: Double, taskID: TaskID, updatedAtMilliseconds: Int64) throws {
    let clamped = min(max(position, 0), 1)
    try database.write { db in
      // 外键指向 tasks：记录不在了就没有「读到哪」可言，静默跳过而不是报错——
      // 这条路径是滚动时触发的，报错会变成一串没人处理的噪音。
      guard try Int.fetchOne(db, sql: "SELECT 1 FROM tasks WHERE id = ?", arguments: [taskID.rawValue]) == 1 else {
        return
      }
      try db.execute(
        sql: """
          INSERT INTO reading_progress (task_id, position, updated_at_ms)
          VALUES (?, ?, ?)
          ON CONFLICT(task_id) DO UPDATE SET
            position = excluded.position,
            updated_at_ms = excluded.updated_at_ms
          """,
        arguments: [taskID.rawValue, clamped, updatedAtMilliseconds]
      )
    }
  }

  public func libraryAuditRecords() throws -> [LibraryAuditRecord] {
    try database.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT
            t.id,
            t.canonical_url,
            COALESCE(t.normalized_host, '') AS host,
            t.created_at_ms,
            COALESCE(t.is_favorite, 0) AS is_favorite,
            COALESCE(cs.title, '') AS title,
            COALESCE(cs.body_sha256, '') AS body_sha256,
            COALESCE(cs.character_count, length(COALESCE(cs.body_text, ''))) AS character_count,
            COALESCE(cs.completeness, '') AS completeness,
            COALESCE(substr(cs.body_text, 1, 420), '') AS body_head,
            EXISTS(
              SELECT 1 FROM runs r
              JOIN artifacts a ON a.run_id = r.id
              WHERE r.task_id = t.id AND r.kind = 'summarize' AND r.status = 'completed'
            ) AS has_summary,
            EXISTS(
              SELECT 1 FROM content_snapshots ts
              WHERE ts.task_id = t.id AND ts.capture_method IN ('local_speech_transcription', 'online_audio_transcription', 'live_audio_transcription')
            ) AS has_transcript,
            EXISTS(
              SELECT 1 FROM task_notes tn
              WHERE tn.task_id = t.id AND trim(COALESCE(tn.body, '')) != ''
            ) AS has_note,
            (SELECT ma.content_sha256 FROM media_assets ma WHERE ma.task_id = t.id ORDER BY ma.created_at_ms DESC LIMIT 1) AS media_sha256,
            EXISTS(SELECT 1 FROM media_assets ma WHERE ma.task_id = t.id) AS has_media,
            (SELECT COUNT(*) FROM task_tags tt WHERE tt.task_id = t.id) AS tag_count
          FROM tasks t
          LEFT JOIN content_snapshots cs ON cs.id = (
            SELECT cs2.id FROM content_snapshots cs2
            WHERE cs2.task_id = t.id
            ORDER BY cs2.sequence DESC, cs2.captured_at_ms DESC
            LIMIT 1
          )
          WHERE t.deleted_at_ms IS NULL
            AND t.canonical_url NOT LIKE 'linkdigest-draft:%'
          ORDER BY t.created_at_ms DESC
          """
      )
      return rows.compactMap { row -> LibraryAuditRecord? in
        guard let rawID: String = row["id"], let taskID = TaskID(rawID) else { return nil }
        let url: String = row["canonical_url"] ?? ""
        let rawHost: String = row["host"] ?? ""
        let resolvedHost = rawHost.isEmpty ? (URL(string: url)?.host ?? "") : rawHost
        let mediaSHA: String? = row["media_sha256"]
        return LibraryAuditRecord(
          taskID: taskID,
          canonicalURL: url,
          host: resolvedHost,
          title: row["title"] ?? "",
          bodySHA256: row["body_sha256"] ?? "",
          characterCount: row["character_count"] ?? 0,
          completeness: row["completeness"] ?? "",
          bodyHead: row["body_head"] ?? "",
          createdAtMilliseconds: row["created_at_ms"] ?? 0,
          isFavorite: (row["is_favorite"] as Int? ?? 0) != 0,
          hasSummary: (row["has_summary"] as Int? ?? 0) != 0,
          hasTranscript: (row["has_transcript"] as Int? ?? 0) != 0,
          hasNote: (row["has_note"] as Int? ?? 0) != 0,
          mediaSHA256: mediaSHA?.isEmpty == false ? mediaSHA : nil,
          hasMedia: (row["has_media"] as Int? ?? 0) != 0,
          tagCount: row["tag_count"] ?? 0
        )
      }
    }
  }
}
