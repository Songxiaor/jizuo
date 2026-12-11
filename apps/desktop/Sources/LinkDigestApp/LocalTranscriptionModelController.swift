import AppKit
import Foundation
import LinkDigestAdapters
import LinkDigestCore
import SwiftUI

/// 设置页「本机语音转写模型」控制器：管理引擎切换、按需下载进度、取消与删除释放空间。
@MainActor
final class LocalTranscriptionModelController: ObservableObject {
  @Published private(set) var selectedEngine: LocalTranscriptionEngine
  @Published private(set) var installedEngines: Set<LocalTranscriptionEngine> = [.appleSpeech]
  @Published private(set) var diskBytesByEngine: [LocalTranscriptionEngine: Int64] = [:]
  @Published private(set) var downloadingEngine: LocalTranscriptionEngine?
  @Published private(set) var downloadProgress: Double = 0
  @Published private(set) var statusMessage: String?
  @Published private(set) var errorMessage: String?

  private let engineStore: LocalTranscriptionEngineStore
  private let transcriber: CohereLocalVideoTranscriber
  private var downloadTask: Task<Void, Never>?

  init(
    engineStore: LocalTranscriptionEngineStore,
    transcriber: CohereLocalVideoTranscriber
  ) {
    self.engineStore = engineStore
    self.transcriber = transcriber
    self.selectedEngine = engineStore.selectedEngine
    refresh()
  }

  var modelsDirectoryURL: URL {
    transcriber.modelManager.modelsDirectory
  }

  func isInstalled(_ engine: LocalTranscriptionEngine) -> Bool {
    if !engine.requiresDownload { return true }
    return installedEngines.contains(engine)
  }

  func formattedDiskSize(for engine: LocalTranscriptionEngine) -> String? {
    guard let bytes = diskBytesByEngine[engine], bytes > 0 else { return nil }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  func refresh() {
    var installed: Set<LocalTranscriptionEngine> = [.appleSpeech]
    var bytesMap: [LocalTranscriptionEngine: Int64] = [:]
    for engine in LocalTranscriptionEngine.allCases where engine.requiresDownload {
      if transcriber.modelManager.isInstalled(engine) {
        installed.insert(engine)
        bytesMap[engine] = transcriber.modelManager.installedDiskBytes(engine)
      }
    }
    installedEngines = installed
    diskBytesByEngine = bytesMap
    let stored = engineStore.selectedEngine
    if installed.contains(stored) {
      selectedEngine = stored
    } else {
      selectedEngine = .appleSpeech
      engineStore.selectedEngine = .appleSpeech
    }
  }

  func select(_ engine: LocalTranscriptionEngine) {
    errorMessage = nil
    statusMessage = nil
    guard isInstalled(engine) else {
      downloadAndSelect(engine)
      return
    }
    selectedEngine = engine
    engineStore.selectedEngine = engine
    statusMessage = "已切换到「\(engine.displayName)」，之后的本机转写将立即使用它。"
  }

  func downloadAndSelect(_ engine: LocalTranscriptionEngine) {
    guard engine.requiresDownload, downloadingEngine == nil else { return }
    errorMessage = nil
    statusMessage = nil
    downloadingEngine = engine
    downloadProgress = 0

    let transcriber = self.transcriber
    downloadTask = Task { [weak self] in
      do {
        try await transcriber.downloadModel(for: engine) { [weak self] fraction in
          Task { @MainActor in
            guard let self, self.downloadingEngine == engine else { return }
            self.downloadProgress = fraction
          }
        }
        guard let self, !Task.isCancelled else { return }
        self.downloadingEngine = nil
        self.downloadProgress = 1
        self.engineStore.selectedEngine = engine
        self.refresh()
        self.statusMessage = "「\(engine.displayName)」已下载完成并设为默认本机转写引擎。"
      } catch is CancellationError {
        guard let self else { return }
        self.downloadingEngine = nil
        self.downloadProgress = 0
        self.statusMessage = "已取消下载「\(engine.displayName)」。"
        self.refresh()
      } catch {
        guard let self else { return }
        self.downloadingEngine = nil
        self.downloadProgress = 0
        self.errorMessage = "下载「\(engine.displayName)」失败，请检查网络连接（或系统代理）后重试；原转写功能不受影响。"
        self.refresh()
      }
    }
  }

  func cancelDownload() {
    downloadTask?.cancel()
    downloadTask = nil
  }

  func deleteModel(_ engine: LocalTranscriptionEngine) {
    guard engine.requiresDownload else { return }
    if downloadingEngine == engine {
      cancelDownload()
    }
    errorMessage = nil
    statusMessage = nil
    let wasSelected = selectedEngine == engine
    let transcriber = self.transcriber
    Task { [weak self] in
      await transcriber.deleteModel(for: engine)
      guard let self else { return }
      if wasSelected {
        self.engineStore.selectedEngine = .appleSpeech
      }
      self.refresh()
      self.statusMessage = wasSelected
        ? "已删除「\(engine.displayName)」，自动切回「Mac 自带语音识别」。"
        : "已删除「\(engine.displayName)」释放磁盘空间。"
    }
  }
}

/// 设置 → 转写 · 录 中的「本机转写模型（可选下载）」卡片。
struct LocalTranscriptionModelCard: View {
  @Environment(\.appTheme) private var theme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ObservedObject var controller: LocalTranscriptionModelController
  @State private var pendingDeleteEngine: LocalTranscriptionEngine?

  var body: some View {
    SettingsCard(
      title: "本机转写模型",
      summary: "默认使用系统自带识别；也可按需下载 Cohere Transcribe 2 提升中英混读与长课准确率",
      details: "模型均采用 Apache 2.0 开源权重，下载到本机后完全离线运行，录音绝不外发。下载后可随时切换，不需要时可一键删除释放磁盘空间。",
      summaryPlacement: .aboveControl,
      controlWidth: .full
    ) {
      VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
        ForEach(Array(LocalTranscriptionEngine.allCases.enumerated()), id: \.element.id) { index, engine in
          if index > 0 {
            Divider()
          }
          engineRow(engine)
        }
        if let error = controller.errorMessage {
          SettingsInlineNotice(message: error, tone: .danger)
            .accessibilityIdentifier("local-asr-error")
        } else if let status = controller.statusMessage {
          SettingsInlineNotice(message: status, tone: .success)
            .accessibilityIdentifier("local-asr-status")
        }
      }
      .animation(reduceMotion ? nil : DesignTokens.Motion.quick, value: controller.downloadingEngine)
    }
    .onAppear { controller.refresh() }
    .confirmationDialog(
      "删除「\(pendingDeleteEngine?.displayName ?? "")」模型文件？",
      isPresented: Binding(
        get: { pendingDeleteEngine != nil },
        set: { if !$0 { pendingDeleteEngine = nil } }
      ),
      titleVisibility: .visible
    ) {
      Button("删除模型", role: .destructive) {
        if let engine = pendingDeleteEngine {
          pendingDeleteEngine = nil
          controller.deleteModel(engine)
        }
      }
      Button("取消", role: .cancel) { pendingDeleteEngine = nil }
    } message: {
      Text("只删除本机模型权重释放空间，不影响已有转写稿；若正在使用，会自动切回「Mac 自带语音识别」，以后随时可重新下载。")
    }
    .accessibilityIdentifier("local-asr-model-card")
  }

  @ViewBuilder
  private func engineRow(_ engine: LocalTranscriptionEngine) -> some View {
    let isSelected = controller.selectedEngine == engine
    let isInstalled = controller.isInstalled(engine)
    let isDownloadingThis = controller.downloadingEngine == engine
    let isBusyOther = controller.downloadingEngine != nil && !isDownloadingThis

    HStack(alignment: .center, spacing: DesignTokens.Space.md) {
      Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(isSelected ? theme.success : .secondary)
        .font(.body)
        .frame(width: 18)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(engine.displayName)
            .themedFont(.subheadline, weight: .semibold)
          Text(engine.shortTag)
            .themedFont(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(theme.badge, in: Capsule())
          if let sizeText = controller.formattedDiskSize(for: engine) {
            Text("已占 \(sizeText)")
              .themedFont(.caption2)
              .foregroundStyle(.secondary)
          }
        }
        Text(engine.summary)
          .themedFont(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      if isDownloadingThis {
        HStack(spacing: 8) {
          ProgressView(value: controller.downloadProgress)
            .frame(width: 84)
          Text("\(Int((controller.downloadProgress * 100).rounded()))%")
            .themedFont(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Button("取消") { controller.cancelDownload() }
            .buttonStyle(.appQuiet)
        }
      } else if isSelected {
        HStack(spacing: 8) {
          Text("使用中")
            .themedFont(.caption, weight: .semibold)
            .foregroundStyle(theme.success)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(theme.success.opacity(0.14), in: Capsule())
          if engine.requiresDownload {
            modelMoreMenu(engine)
          }
        }
      } else if isInstalled {
        HStack(spacing: 8) {
          Button("使用") { controller.select(engine) }
            .buttonStyle(.appNormal)
            .disabled(isBusyOther)
            .accessibilityIdentifier("local-asr-use-\(engine.rawValue)")
          if engine.requiresDownload {
            modelMoreMenu(engine)
          }
        }
      } else {
        Button("下载并启用") { controller.downloadAndSelect(engine) }
          .buttonStyle(.appNormal)
          .disabled(isBusyOther)
          .accessibilityIdentifier("local-asr-download-\(engine.rawValue)")
      }
    }
    .padding(.vertical, 4)
  }

  private func modelMoreMenu(_ engine: LocalTranscriptionEngine) -> some View {
    Menu {
      Button("在访达中查看模型目录") {
        let dir = controller.modelsDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
      }
      Divider()
      Button("删除模型释放空间", role: .destructive) {
        pendingDeleteEngine = engine
      }
    } label: {
      Image(systemName: "ellipsis.circle")
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .help("模型操作")
  }
}

