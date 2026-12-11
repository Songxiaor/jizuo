import Foundation
import LinkDigestAdapters
import LinkDigestCore
import SwiftUI

/// 内置 AI 对单组疑似重复的复核建议。
struct DuplicateAIReview: Equatable, Sendable {
  let groupID: String
  let isDuplicate: Bool
  let recommendedKeepID: TaskID?
  let reason: String
}

/// 纯函数：组装发给内置模型的精简查重上下文并解析 JSON 复核结果（不发敏感内容与全文）。
enum DuplicateAIReviewCodec {
  static let systemPrompt = """
    你是本地知识库去重助手。用户会给你若干组疑似重复的记录（仅含标题、来源、字数、已有资产和开头片段）。
    请判断每一组是否真的属于重复抓取或搬运重复，并推荐保留信息更完整、价值更高的一条（优先保留有笔记、有总结、有转写、有视频、正文更长的）。
    严格只输出 JSON，不要输出任何额外解释或代码块围栏：
    {"reviews":[{"group_id":"原样返回","is_duplicate":true,"keep_id":"推荐保留的task_id","reason":"15字以内简短理由"}]}
    """

  static func userContent(groups: [DuplicateGroup]) -> String? {
    let payloadGroups: [[String: Any]] = groups.prefix(25).compactMap { group in
      let safeItems = group.items.filter { !SensitiveContent.looksSensitive($0.title + "\n" + $0.bodyHead) }
      guard safeItems.count > 1 else { return nil }
      return [
        "group_id": group.id,
        "detected_by": group.reason.displayText,
        "items": safeItems.map { item -> [String: Any] in
          [
            "task_id": item.taskID.rawValue,
            "title": String(item.title.prefix(80)),
            "host": item.host,
            "chars": item.characterCount,
            "badges": item.assetBadges,
            "excerpt": String(item.bodyHead.replacingOccurrences(of: "\n", with: " ").prefix(90)),
          ]
        },
      ]
    }
    guard !payloadGroups.isEmpty,
          let data = try? JSONSerialization.data(withJSONObject: ["groups": payloadGroups], options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8)
    else { return nil }
    return text
  }

  static func parse(_ raw: String, validGroups: [DuplicateGroup]) -> [String: DuplicateAIReview] {
    let cleaned = raw
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: #"^```(?:json)?\s*"#, with: "", options: .regularExpression)
      .replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
    guard let start = cleaned.firstIndex(of: "{"),
          let end = cleaned.lastIndex(of: "}"),
          start < end,
          let data = String(cleaned[start...end]).data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = root["reviews"] as? [[String: Any]]
    else { return [:] }

    let groupByID = Dictionary(uniqueKeysWithValues: validGroups.map { ($0.id, $0) })
    var output: [String: DuplicateAIReview] = [:]
    for row in list {
      guard let groupID = row["group_id"] as? String,
            let group = groupByID[groupID],
            let isDuplicate = row["is_duplicate"] as? Bool
      else { continue }
      let rawKeep = (row["keep_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let validKeep = rawKeep.flatMap(TaskID.init).flatMap { id in
        group.items.contains(where: { $0.taskID == id }) ? id : nil
      }
      let reason = ((row["reason"] as? String) ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .prefix(60)
      output[groupID] = DuplicateAIReview(
        groupID: groupID,
        isDuplicate: isDuplicate,
        recommendedKeepID: validKeep,
        reason: String(reason)
      )
    }
    return output
  }
}

/// 资料库重复与废页清理控制器（UI 面板驱动；底层与 MCP 共用 `LibraryDuplicateAudit` 和 `mergeDuplicates`）。
@MainActor
final class LibraryCleanupController: ObservableObject {
  @Published var isPresented = false
  @Published private(set) var isScanning = false
  @Published private(set) var isReviewingWithAI = false
  @Published private(set) var isExecuting = false
  @Published private(set) var report: LibraryAuditReport?
  @Published var selectedGroupIDs: Set<String> = []
  @Published var chosenKeepByGroup: [String: TaskID] = [:]
  @Published var selectedJunkIDs: Set<TaskID> = []
  @Published private(set) var aiReviews: [String: DuplicateAIReview] = [:]
  @Published private(set) var statusMessage: String?
  @Published private(set) var errorMessage: String?

  private var history: HistoryApplicationService?
  private weak var historyModel: HistoryViewModel?
  private var configurationService: ProviderConfigurationService?
  private var textProvider: OpenAICompatibleProvider?

  func configure(
    history: HistoryApplicationService,
    historyModel: HistoryViewModel,
    configurationService: ProviderConfigurationService,
    textProvider: OpenAICompatibleProvider
  ) {
    self.history = history
    self.historyModel = historyModel
    self.configurationService = configurationService
    self.textProvider = textProvider
  }

  var canRunAIReview: Bool {
    configurationService != nil && textProvider != nil
      && (report?.duplicateGroups.isEmpty == false)
      && !isReviewingWithAI && !isScanning && !isExecuting
  }

  var totalSelectedRemovals: Int {
    guard let report else { return 0 }
    let dupCount = report.duplicateGroups
      .filter { selectedGroupIDs.contains($0.id) }
      .reduce(0) { $0 + max(0, $1.items.count - 1) }
    return dupCount + selectedJunkIDs.count
  }

  func openAndScan() {
    statusMessage = nil
    errorMessage = nil
    isPresented = true
    Task { await scan() }
  }

  func scan() async {
    guard let history else {
      errorMessage = "资料库尚未就绪，请稍后再试。"
      return
    }
    isScanning = true
    errorMessage = nil
    aiReviews = [:]
    defer { isScanning = false }

    do {
      let records = try await Task.detached(priority: .userInitiated) {
        try history.libraryAuditRecords()
      }.value
      let semanticPairs: [(TaskID, TaskID, Double)]
      if let semantic = historyModel?.semanticSearch, semantic.isReady {
        semanticPairs = await semantic.highSimilarityPairs(threshold: 0.92, limit: 40)
      } else {
        semanticPairs = []
      }
      let nextReport = await Task.detached(priority: .userInitiated) {
        LibraryDuplicateAudit.analyze(records: records, semanticPairs: semanticPairs)
      }.value
      report = nextReport
      chosenKeepByGroup = Dictionary(uniqueKeysWithValues: nextReport.duplicateGroups.map { ($0.id, $0.recommendedKeepID) })
      // 高置信重复（链接/媒体/正文完全一致）默认勾选；同标题与语义相似默认也勾选，由用户预览确认或点 AI 复核。
      selectedGroupIDs = Set(nextReport.duplicateGroups.map(\.id))
      selectedJunkIDs = Set(nextReport.junkItems.map(\.id))
    } catch {
      errorMessage = "扫描失败：\(error.localizedDescription)"
    }
  }

  func reviewWithBuiltInAI() async {
    guard let report, !report.duplicateGroups.isEmpty else { return }
    guard let configurationService, let textProvider else {
      errorMessage = "未配置内置模型，请先到「设置 → 模型服务」添加模型。"
      return
    }
    guard let userContent = DuplicateAIReviewCodec.userContent(groups: report.duplicateGroups) else {
      errorMessage = "没有可供 AI 复核的非敏感重复组。"
      return
    }

    isReviewingWithAI = true
    errorMessage = nil
    statusMessage = nil
    defer { isReviewingWithAI = false }

    do {
      guard let credentials = try await configurationService.loadCredentials() else {
        errorMessage = "未配置内置模型，请先到「设置 → 模型服务」添加模型。"
        return
      }
      let response = try await textProvider.completeStructured(
        profile: credentials.profile,
        apiKey: credentials.apiKey,
        model: credentials.profile.model,
        systemPrompt: DuplicateAIReviewCodec.systemPrompt,
        userContent: userContent
      )
      let parsed = DuplicateAIReviewCodec.parse(response.content, validGroups: report.duplicateGroups)
      guard !parsed.isEmpty else {
        errorMessage = "模型返回结果无法解析，请稍后重试或手动勾选。"
        return
      }
      aiReviews = parsed
      var uncheckedCount = 0
      for (groupID, review) in parsed {
        if !review.isDuplicate {
          if selectedGroupIDs.remove(groupID) != nil { uncheckedCount += 1 }
        } else {
          selectedGroupIDs.insert(groupID)
          if let keep = review.recommendedKeepID {
            chosenKeepByGroup[groupID] = keep
          }
        }
      }
      statusMessage = uncheckedCount > 0
        ? "AI 复核完成：已自动取消勾选 \(uncheckedCount) 组疑似误判，请确认后清理。"
        : "AI 复核完成：已核对全部候选组并更新保留建议。"
    } catch {
      errorMessage = "内置 AI 复核失败：请确认已在「设置 → 模型服务」配置好可用模型。"
    }
  }

  func executeSelectedCleanup() async {
    guard let history, let report, totalSelectedRemovals > 0 else { return }
    isExecuting = true
    errorMessage = nil
    statusMessage = nil
    defer { isExecuting = false }

    let now = Int64(Date().timeIntervalSince1970 * 1_000)
    var mergedGroups = 0
    var trashedTotal = 0

    do {
      for group in report.duplicateGroups where selectedGroupIDs.contains(group.id) {
        let keepID = chosenKeepByGroup[group.id] ?? group.recommendedKeepID
        let removeIDs = group.items.map(\.taskID).filter { $0 != keepID }
        guard !removeIDs.isEmpty else { continue }
        let res = try history.mergeDuplicates(keepID: keepID, removeIDs: removeIDs, nowMilliseconds: now)
        mergedGroups += 1
        trashedTotal += res.trashedIDs.count
      }

      if !selectedJunkIDs.isEmpty {
        let trashed = try history.moveToTrash(taskIDs: selectedJunkIDs)
        trashedTotal += trashed.count
      }

      historyModel?.reload()
      await scan()
      statusMessage = "清理完成：已合并 \(mergedGroups) 组重复、共 \(trashedTotal) 条安全移入回收站（30 天内可随时恢复）。"
    } catch {
      errorMessage = "清理过程中出错：\(error.localizedDescription)"
    }
  }
}

/// App 内「重复与废页清理」面板。
struct LibraryCleanupSheet: View {
  @ObservedObject var controller: LibraryCleanupController
  var onOpenTask: ((TaskID) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.appTheme) private var appTheme

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
      headerBar
      if let error = controller.errorMessage {
        Text(error)
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.danger)
      } else if let status = controller.statusMessage {
        Text(status)
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.success)
      }
      contentArea
      footerBar
    }
    .padding(DesignTokens.Space.lg)
    .frame(width: 740, height: 580)
  }

  private var headerBar: some View {
    HStack(alignment: .center, spacing: DesignTokens.Space.sm) {
      VStack(alignment: .leading, spacing: 2) {
        Text("重复与废页清理")
          .font(.system(size: 19, weight: .semibold))
        if let report = controller.report {
          Text("已扫描 \(report.scannedCount) 条资料 · 发现 \(report.duplicateGroups.count) 组重复、\(report.junkItems.count) 条疑似废页")
            .themedFont(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("扫描重复链接、同文件视频、同来源同名条目与抓废的登录页")
            .themedFont(.caption)
            .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 0)
      Button {
        Task { await controller.scan() }
      } label: {
        Label("重新扫描", systemImage: "arrow.clockwise")
      }
      .controlSize(.small)
      .disabled(controller.isScanning || controller.isExecuting)

      if controller.report?.duplicateGroups.isEmpty == false {
        Button {
          Task { await controller.reviewWithBuiltInAI() }
        } label: {
          if controller.isReviewingWithAI {
            Label("AI 复核中…", systemImage: "sparkles")
          } else {
            Label("AI 复核重复", systemImage: "sparkles")
          }
        }
        .controlSize(.small)
        .disabled(!controller.canRunAIReview)
        .help("用已配置的内置模型检查每组是否真重复并给出保留建议（只发标题和片段，不自动删除）")
        .accessibilityIdentifier("library-cleanup-ai-review")
      }
    }
  }

  @ViewBuilder private var contentArea: some View {
    if controller.isScanning {
      VStack(spacing: 10) {
        ProgressView()
        Text("正在扫描资料库…").themedFont(.callout).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let report = controller.report, report.duplicateGroups.isEmpty && report.junkItems.isEmpty {
      VStack(spacing: 10) {
        Image(systemName: "checkmark.seal.fill")
          .font(.system(size: 32))
          .foregroundStyle(appTheme.success)
        Text("资料库很干净")
          .font(.system(size: 15, weight: .semibold))
        Text("没有发现重复抓取的条目或登录墙/报错空壳。")
          .themedFont(.callout)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let report = controller.report {
      ScrollView {
        VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
          if !report.duplicateGroups.isEmpty {
            Text("重复条目（\(report.duplicateGroups.count) 组）")
              .themedFont(.subheadline, weight: .semibold)
              .foregroundStyle(.secondary)
            ForEach(report.duplicateGroups) { group in
              duplicateGroupCard(group)
            }
          }
          if !report.junkItems.isEmpty {
            Text("疑似废页（\(report.junkItems.count) 条）")
              .themedFont(.subheadline, weight: .semibold)
              .foregroundStyle(.secondary)
              .padding(.top, report.duplicateGroups.isEmpty ? 0 : 6)
            ForEach(report.junkItems) { junk in
              junkRow(junk)
            }
          }
        }
        .padding(.vertical, 2)
      }
    } else {
      Spacer()
    }
  }

  private func duplicateGroupCard(_ group: DuplicateGroup) -> some View {
    let isChecked = controller.selectedGroupIDs.contains(group.id)
    let keepID = controller.chosenKeepByGroup[group.id] ?? group.recommendedKeepID
    let review = controller.aiReviews[group.id]
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Toggle("", isOn: Binding(
          get: { isChecked },
          set: { enabled in
            if enabled { controller.selectedGroupIDs.insert(group.id) }
            else { controller.selectedGroupIDs.remove(group.id) }
          }
        ))
        .labelsHidden()
        .toggleStyle(.checkbox)

        Text(group.reason.displayText)
          .themedFont(.caption, weight: .semibold)
          .padding(.horizontal, 8)
          .padding(.vertical, 2)
          .background(appTheme.accent.opacity(0.10), in: Capsule())
          .foregroundStyle(appTheme.accent)

        if let sim = group.similarity {
          Text("相似度 \(Int((sim * 100).rounded()))%")
            .themedFont(.caption2)
            .foregroundStyle(.secondary)
        }

        if let review {
          Text(review.isDuplicate ? "AI 确认重复：\(review.reason)" : "AI 认为非重复：\(review.reason)")
            .themedFont(.caption)
            .foregroundStyle(review.isDuplicate ? appTheme.success : appTheme.warning)
            .lineLimit(1)
        }
        Spacer(minLength: 0)
      }

      ForEach(group.items) { item in
        let isKeeper = item.taskID == keepID
        HStack(spacing: 8) {
          Button {
            controller.chosenKeepByGroup[group.id] = item.taskID
          } label: {
            Image(systemName: isKeeper ? "largecircle.fill.circle" : "circle")
              .foregroundStyle(isKeeper ? appTheme.accent : Color.secondary)
          }
          .buttonStyle(.plain)
          .help(isKeeper ? "将保留这一条为主条" : "点此改留这一条为主条")

          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text(item.title.isEmpty ? "无标题" : item.title)
                .themedFont(.callout, weight: isKeeper ? .semibold : .regular)
                .lineLimit(1)
              Text(isKeeper ? "保留" : "合并进回收站")
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background((isKeeper ? appTheme.success : appTheme.warning).opacity(0.12), in: Capsule())
                .foregroundStyle(isKeeper ? appTheme.success : appTheme.warning)
            }
            HStack(spacing: 6) {
              Text(HistoryPlatformDisplay.shortName(forHost: item.host))
              Text("·")
              Text("\(item.characterCount) 字")
              if !item.assetBadges.isEmpty {
                Text("·")
                Text(item.assetBadges.joined(separator: " / "))
              }
            }
            .themedFont(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
          }
          Spacer(minLength: 0)
          if let onOpenTask {
            Button {
              onOpenTask(item.taskID)
              dismiss()
            } label: {
              Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.borderless)
            .help("在主窗口查看这条记录")
          }
        }
        .padding(.leading, 22)
      }
    }
    .padding(10)
    .background(appTheme.card, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
    .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg).stroke(appTheme.hairline, lineWidth: 1))
  }

  private func junkRow(_ junk: JunkCandidate) -> some View {
    let isChecked = controller.selectedJunkIDs.contains(junk.id)
    return HStack(spacing: 10) {
      Toggle("", isOn: Binding(
        get: { isChecked },
        set: { enabled in
          if enabled { controller.selectedJunkIDs.insert(junk.id) }
          else { controller.selectedJunkIDs.remove(junk.id) }
        }
      ))
      .labelsHidden()
      .toggleStyle(.checkbox)

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(junk.record.title.isEmpty ? "无标题" : junk.record.title)
            .themedFont(.callout, weight: .medium)
            .lineLimit(1)
          Text(junk.reason.displayText)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(appTheme.warning.opacity(0.12), in: Capsule())
            .foregroundStyle(appTheme.warning)
        }
        Text("\(junk.record.host) · \(junk.record.characterCount) 字 · \(junk.record.bodyHead.replacingOccurrences(of: "\n", with: " "))")
          .themedFont(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      if let onOpenTask {
        Button {
          onOpenTask(junk.record.taskID)
          dismiss()
        } label: {
          Image(systemName: "arrow.up.right.square")
        }
        .buttonStyle(.borderless)
        .help("在主窗口查看这条记录")
      }
    }
    .padding(10)
    .background(appTheme.card, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
    .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg).stroke(appTheme.hairline, lineWidth: 1))
  }

  private var footerBar: some View {
    HStack(spacing: DesignTokens.Space.md) {
      Text("合并会保留所有标签、合集与笔记，副条与废页只移入回收站（30 天可恢复）。")
        .themedFont(.caption)
        .foregroundStyle(.secondary)
      Spacer(minLength: 0)
      Button("关闭") { dismiss() }
        .keyboardShortcut(.cancelAction)
      Button(controller.isExecuting ? "正在清理…" : "一键清理（\(controller.totalSelectedRemovals) 条）") {
        Task { await controller.executeSelectedCleanup() }
      }
      .buttonStyle(.borderedProminent)
      .tint(appTheme.accent)
      .disabled(controller.totalSelectedRemovals == 0 || controller.isExecuting || controller.isScanning)
      .accessibilityIdentifier("library-cleanup-execute")
    }
  }
}
