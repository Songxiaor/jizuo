import AppKit
import LinkDigestCore
import SwiftUI

/// 「正在录制」列表。只讲三件事：在录谁、录了多久/多大、现在是什么状态。
/// 停止按钮只对进行中的记录出现；已经完成的可以打开文件或在汲作里找到那条素材。
struct LiveRecordingPanelView: View {
  @ObservedObject var controller: LiveRecordingController
  @ObservedObject private var preferences: LiveRecordingPreferences
  var onOpenTask: ((TaskID) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.appTheme) private var appTheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(controller: LiveRecordingController, onOpenTask: ((TaskID) -> Void)? = nil) {
    self.controller = controller
    _preferences = ObservedObject(wrappedValue: controller.preferences)
    self.onOpenTask = onOpenTask
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
      header
      directoryRow
      if let warning = probeWarning {
        Text(warning)
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.warning)
      }
      if controller.items.isEmpty {
        emptyState
      } else {
        ScrollView {
          VStack(spacing: DesignTokens.Space.sm) {
            ForEach(controller.items) { item in
              row(item)
            }
          }
        }
      }
      HStack {
        Spacer()
        Button("关闭") { dismiss() }
          .keyboardShortcut(.cancelAction)
      }
    }
    .padding(DesignTokens.Space.lg)
    .frame(width: 640, height: 520)
    .onAppear { controller.refreshFreeSpace() }
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.sm) {
      Text("直播录制")
        .font(.system(size: 20, weight: .semibold))
      if controller.activeCount > 0 {
        Text("\(controller.activeCount) 场进行中")
          .themedFont(.callout)
          .motionNumericText(reduceMotion: reduceMotion)
          .animation(DesignTokens.Motion.resolved(DesignTokens.Motion.quick, reduceMotion: reduceMotion), value: controller.activeCount)
          .foregroundStyle(appTheme.secondaryText)
      }
      Spacer()
      Text("在直播或视频网页点浏览器扩展里的「开始录制」")
        .themedFont(.subheadline)
        .foregroundStyle(appTheme.secondaryText)
    }
  }

  private var directoryRow: some View {
    HStack(spacing: DesignTokens.Space.sm) {
      Text("存放位置")
        .themedFont(.callout)
        .foregroundStyle(appTheme.secondaryText)
      Text(preferences.displayPath)
        .font(.system(size: 12, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.middle)
        .help(preferences.recordingDirectory.path)
      Spacer()
      Button("更改…") { chooseDirectory() }
        .controlSize(.small)
      if preferences.customDirectoryPath != nil {
        Button("恢复默认") { preferences.setDirectory(nil) }
          .controlSize(.small)
      }
      Text(freeSpaceText)
        .themedFont(.subheadline)
        .foregroundStyle(appTheme.secondaryText)
    }
  }

  private var emptyState: some View {
    VStack(spacing: DesignTokens.Space.sm) {
      Text("还没有录制")
        .font(.system(size: 15, weight: .medium))
      Text("打开直播或视频网页，点浏览器扩展里的「开始录制」。录制在后台进行，关掉网页不影响。")
        .themedFont(.callout)
        .foregroundStyle(appTheme.secondaryText)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func row(_ item: LiveRecordingController.Item) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: DesignTokens.Space.sm) {
        Text(item.displayName)
          .font(.system(size: 14, weight: .semibold))
          .lineLimit(1)
        phaseBadge(item.phase)
        Spacer()
        Text(Self.duration(item.elapsed))
          .font(.system(size: 12, design: .monospaced))
          .foregroundStyle(appTheme.secondaryText)
        Text(Self.byteCount(item.bytes))
          .font(.system(size: 12, design: .monospaced))
          .foregroundStyle(appTheme.secondaryText)
        if item.phase == .recording, let rate = Self.rateText(item.bytesPerSecond) {
          Text(rate)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(appTheme.secondaryText.opacity(0.85))
        }
      }
      HStack(spacing: DesignTokens.Space.sm) {
        Text("\(item.quality.displayName) · \(item.segmentCount) 段 · 还能录\(Self.remainingTimeText(freeBytes: controller.freeBytes, item: item))")
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.secondaryText)
        if let title = item.title, !title.isEmpty, title != item.displayName {
          Text(title)
            .themedFont(.subheadline)
            .foregroundStyle(appTheme.secondaryText)
            .lineLimit(1)
        }
        Spacer()
        if item.phase == .recording || isActive(item.phase) {
          Button("停止") { controller.stop(item.id) }
            .controlSize(.small)
        }
        if item.phase == .merging {
          Text("正在合成…")
            .themedFont(.subheadline)
            .foregroundStyle(appTheme.secondaryText)
        }
        if item.phase == .completed {
          if let firstTaskID = item.taskIDs.first, let onOpenTask {
            Button("去汲作查看") {
              onOpenTask(firstTaskID)
              dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(appTheme.accent)
            .controlSize(.small)
            .accessibilityIdentifier("live-recording-open-task")
          }
          Button("打开文件") { controller.reveal(item.id) }
            .controlSize(.small)
          if item.isIngesting {
            Text("正在入库…")
              .themedFont(.subheadline)
              .foregroundStyle(appTheme.secondaryText)
          }
          if Self.showsRemoveButton(phase: item.phase, isIngesting: item.isIngesting) {
            Button("移除") { controller.dismiss(item.id) }
              .controlSize(.small)
          }
        }
        if case .failed = item.phase {
          if Self.showsRemoveButton(phase: item.phase, isIngesting: item.isIngesting) {
            Button("移除") { controller.dismiss(item.id) }
              .controlSize(.small)
          }
        }
        if Self.showsSegmentsButton(phase: item.phase, failureMessage: item.failureMessage),
           let directory = item.segmentsDirectory,
           FileManager.default.fileExists(atPath: directory.path) {
          Button("打开分段文件夹") { controller.revealSegments(item.id) }
            .controlSize(.small)
        }
      }
      if let failure = item.failureMessage, !failure.isEmpty {
        Text(failure)
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.danger)
      }
      if let note = item.qualityNote, !note.isEmpty {
        Text(note)
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.warning)
      }
      if item.phase == .completed, let reason = item.stopReason {
        Text(Self.stopReasonText(reason, platform: item.platform))
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.secondaryText)
      }
      if let fileURL = item.fileURL, item.phase == .completed {
        Text(fileURL.path)
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(appTheme.secondaryText)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      if item.phase == .completed, !item.additionalFileURLs.isEmpty {
        Text("共 \(item.additionalFileURLs.count + 1) 个文件（编码不同，分开保存）")
          .font(.system(size: 10.5))
          .foregroundStyle(appTheme.secondaryText)
      }
    }
    .padding(10)
    .background(appTheme.card, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
    .overlay(
      RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
        .stroke(appTheme.hairline, lineWidth: 1)
    )
  }

  private func isActive(_ phase: LiveRecordingPhase) -> Bool {
    if case .reconnecting = phase { return true }
    return phase == .preparing
  }

  /// 找不到 ffprobe 时，只要还有在录的记录就提醒一次：合并阶段的编码分组靠它。
  private var probeWarning: String? {
    LiveRecordingController.probeWarning(
      isProbeAvailable: controller.isProbeAvailable,
      hasActiveRecording: controller.items.contains { item in
        switch item.phase {
        case .recording, .reconnecting, .preparing, .merging: return true
        case .completed, .failed: return false
        }
      }
    )
  }

  private var freeSpaceText: String {
    let quality = controller.items.first(where: { $0.phase == .recording })?.quality
      ?? controller.items.first?.quality
      ?? .origin
    return "剩余空间\(LiveRecordingDiskSpace.estimatedHoursText(freeBytes: controller.freeBytes, quality: quality))"
  }

  static func stopReasonText(_ reason: LiveRecordingStopReason, platform: LiveRecordingPlatform) -> String {
    switch reason {
    case .verificationRequired:
      return "\(platform.displayName)要你先在浏览器里完成验证。打开这个直播间完成验证后，再点一次「开始录制」。已录的部分保留了。"
    default:
      return reason.displayText
    }
  }

  private func phaseBadge(_ phase: LiveRecordingPhase) -> some View {
    let (text, color): (String, Color) = {
      switch phase {
      case .preparing: return ("连接中", appTheme.secondaryText)
      case .recording: return ("录制中", appTheme.danger)
      case let .reconnecting(attempt): return ("重连中 \(attempt)", appTheme.warning)
      case .merging: return ("正在合并", appTheme.secondaryText)
      case .completed: return ("已完成", appTheme.success)
      case .failed: return ("失败", appTheme.danger)
      }
    }()
    return Text(text)
      .font(.system(size: 10.5, weight: .semibold))
      .padding(.horizontal, 7)
      .padding(.vertical, 2)
      .foregroundStyle(color)
      .background(color.opacity(0.12), in: Capsule())
      // 状态换了：色块和字 `instant` 淡过去，不位移。
      .animation(
        DesignTokens.Motion.resolved(DesignTokens.Motion.instant, reduceMotion: reduceMotion),
        value: text)
  }

  private func chooseDirectory() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "用这个文件夹"
    panel.directoryURL = preferences.recordingDirectory
    guard panel.runModal() == .OK, let url = panel.url else { return }
    preferences.setDirectory(url)
  }

  static func duration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
  }

  static func byteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
  }

  static func rateText(_ bytesPerSecond: Double) -> String? {
    guard bytesPerSecond.isFinite, bytesPerSecond >= 1_024 else { return nil }
    if bytesPerSecond >= 1_000_000 {
      return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
    }
    return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
  }

  /// 优先用当前实测码率估算剩余可录时长，没有实测数据时退回清晰度默认估算。
  static func remainingTimeText(freeBytes: Int64, item: LiveRecordingController.Item) -> String {
    guard item.phase == .recording, item.bytesPerSecond >= 64_000 else {
      return LiveRecordingDiskSpace.estimatedHoursText(freeBytes: freeBytes, quality: item.quality)
    }
    let usable = max(0, freeBytes - LiveRecordingDiskSpace.stopFreeBytes)
    let hours = Double(usable) / (item.bytesPerSecond * 3_600)
    if hours < 1 { return "不足 1 小时" }
    return "约 \(Int(hours.rounded(.down))) 小时"
  }

  /// 「移除」只在成品定下来之后出现：入库还没完成时移除，会把入库失败的提示一起弄丢。
  static func showsRemoveButton(phase: LiveRecordingPhase, isIngesting: Bool) -> Bool {
    switch phase {
    case .completed: return !isIngesting
    case .failed: return true
    default: return false
    }
  }

  /// 合并没全成功时（整条失败，或部分成品已入库、剩下的分组还在 .parts），
  /// 给一个能找到分段文件夹的入口，别只留一行路径文字。
  static func showsSegmentsButton(phase: LiveRecordingPhase, failureMessage: String?) -> Bool {
    switch phase {
    case .failed: return true
    case .completed: return failureMessage?.isEmpty == false
    default: return false
    }
  }
}

/// 主窗口顶栏常驻的「直播录制中」胶囊：关掉录制弹窗后仍一眼可见进度，点一下直接拉回面板。
struct LiveRecordingToolbarStatusPill: View {
  @ObservedObject var controller: LiveRecordingController
  @Environment(\.appTheme) private var appTheme

  private var activeItems: [LiveRecordingController.Item] {
    controller.items.filter { item in
      switch item.phase {
      case .recording, .reconnecting, .preparing, .merging: return true
      case .completed, .failed: return false
      }
    }
  }

  var body: some View {
    if let first = activeItems.first {
      Button {
        controller.isPanelPresented = true
      } label: {
        HStack(spacing: 6) {
          Circle()
            .fill(first.phase == .merging ? appTheme.accent : appTheme.danger)
            .frame(width: 7, height: 7)
          Text(summaryText(first: first, count: activeItems.count))
            .monospacedDigit()
            .lineLimit(1)
        }
        .themedFont(.callout, weight: .medium)
        .foregroundStyle(first.phase == .merging ? appTheme.accent : appTheme.danger)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
          (first.phase == .merging ? appTheme.accent : appTheme.danger).opacity(0.10),
          in: Capsule()
        )
      }
      .buttonStyle(.plain)
      .help("查看直播录制进度或停止录制")
      .accessibilityLabel("直播录制进行中")
      .accessibilityIdentifier("live-recording-status-pill")
    }
  }

  private func summaryText(first: LiveRecordingController.Item, count: Int) -> String {
    if count > 1 {
      return "录制中 \(count) 场"
    }
    switch first.phase {
    case .merging:
      return "正在合并录播…"
    case .reconnecting:
      return "录播重连中…"
    case .preparing:
      return "录播连接中…"
    case .recording:
      return "录制中 \(LiveRecordingPanelView.duration(first.elapsed)) · \(LiveRecordingPanelView.byteCount(first.bytes))"
    case .completed, .failed:
      return "直播录制"
    }
  }
}
