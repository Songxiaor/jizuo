import LinkDigestCore
import SwiftUI

/// AI 助手接入页：三张卡——开关与权限、连接助手、状态。
///
/// 原来是「1. 启用 / 2. 权限 / 3. 复制连接说明 / 4. 连接结果」四个编号小标题裸露在
/// 卡片外，开关用的是方形勾选框（其它页全是拨杆），「已开启 · 仅限本机当前用户」
/// 在勾选框下、启用状态、服务状态三处各印一遍。现在开关统一拨杆，状态只在
/// 「状态」卡出现一次，说明收进 ⓘ。
struct MCPSettingsView: View {
  @Environment(\.appTheme) private var theme
  @ObservedObject var model: MCPController
  var semanticSearch: SemanticSearchService? = nil
  var onOpenSemanticSearch: (() -> Void)? = nil
  /// 复制失败的提示（成功只让按钮临时亮「已复制」）。几秒后自己收掉。
  @State private var copyNotice = ""
  /// 刚复制成功的那个按钮；1.5 秒后恢复。设置窗口里没有主窗口那颗全局药丸，所以反馈放在按钮上。
  @State private var copiedKey: String?
  @State private var copyResetTask: Task<Void, Never>?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var showsAdvanced = false

  var body: some View {
    SettingsPlainPage {
      SettingsPageHeader(
        title: "AI 助手",
        symbol: "link",  // 和侧栏「AI 助手」同一个图标
        caption: "让 Claude Code 等助手读写你的内容",
        fill: theme.accent
      )

      SettingsRowGroup {
        SettingsRow(
          title: "允许连接",
          caption: model.enabled ? "本机助手可以读写你的内容" : "关着的时候，任何助手都连不上。",
          details: "这台 Mac 上同一账户运行的助手能读写你的内容。只把连接配置交给信任的助手：它读到的正文可能发给它自己用的模型。关掉后新的调用会被拒绝，已提交的保存和转写仍会做完。"
        ) {
          Toggle("", isOn: $model.enabled)
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("允许连接")
            .accessibilityIdentifier("mcp-enabled")
        }
        SettingsRow(
          title: "收集整理",
          caption: "存作品、建笔记、整理标签与合并清理重复"
        ) {
          Toggle("", isOn: $model.allowsChanges)
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("收集整理")
            .accessibilityIdentifier("mcp-allow-changes")
        }
        SettingsRow(
          title: "转写总结",
          caption: "总结用你的模型，可能花钱",
          details: "下载模型、发送内容前，汲作仍会先问你。"
        ) {
          Toggle("", isOn: $model.allowsProcessing)
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("转写总结")
            .accessibilityIdentifier("mcp-allow-processing")
        }
      }

      SettingsCard(
        title: "连接助手",
        summary: "复制说明发给助手，照着连",
        details: "适用于能连本机服务的助手；只能填网址的云端助手连不上。汲作挪了位置要重新复制一次说明。\n能做：搜索、增量拉取和批量精读内容，新建独立笔记、写批注，保存链接与博主作品，扫描并安全合并重复/废页进回收站，以及本机转写、总结、翻译、标签和合集整理。",
        summaryPlacement: .aboveControl,
        controlWidth: .full,
        control: {
          VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            if !copyNotice.isEmpty {
              SettingsInlineNotice(message: copyNotice, tone: .danger)
                .transition(DesignTokens.Transition.reveal(edge: .top, reduceMotion: reduceMotion))
            }
            if !model.helperAvailable {
              SettingsInlineNotice(
                message: "这一版\(ProductDisplay.name)没带连接程序，助手连不上。换完整版安装包重装即可，已存的内容不受影响。",
                tone: .warning
              )
            }
            DisclosureGroup("高级选项", isExpanded: $showsAdvanced) {
              VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                Text("复制原始配置，或重启服务")
                  .themedFont(.subheadline)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DesignTokens.Space.sm) {
                  advancedButtons
                }
              }
              .padding(.top, DesignTokens.Space.sm)
            }
            .themedFont(.subheadline)
          }
          .animation(reduceMotion ? nil : DesignTokens.Motion.quick, value: copyNotice.isEmpty)
        },
        titleAccessory: {
          copyInstructionsButton
        }
      )

      SettingsRowGroup {
        SettingsRow(
          title: "服务状态",
          details: "服务是否在运行"
        ) {
          Text(enableStatusLine)
            .themedFont(.body)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityIdentifier("mcp-status")
        }
        SettingsRow(
          title: "最近使用",
          details: "只记功能和时间，不记内容"
        ) {
          Text(model.lastCall)
            .themedFont(.body)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityIdentifier("mcp-last-call")
        }
      }

      if let onOpenSemanticSearch {
        let isSemanticReady = semanticSearch?.isReady == true
        let isSemanticWorking = semanticSearch?.isEnabled == true && !isSemanticReady
        SettingsCard(
          title: "语义搜索增强",
          summary: isSemanticReady
            ? "「按意思搜」已开启，AI 助手搜索会自动带出意思相近的内容"
            : "开启「按意思搜」后，AI 助手搜索会自动带出意思相近的内容",
          details: "本机免费运行，不外发内容；同时支持跨平台查重识别高度相似的搬运内容。",
          summaryPlacement: .aboveControl,
          controlWidth: .full,
          control: { EmptyView() },
          titleAccessory: {
            HStack(spacing: DesignTokens.Space.sm) {
              if isSemanticReady {
                Text("已开启")
                  .themedFont(.caption, weight: .semibold)
                  .foregroundStyle(theme.success)
                  .padding(.horizontal, 7)
                  .padding(.vertical, 2)
                  .background(theme.success.opacity(0.14), in: Capsule())
              } else if isSemanticWorking {
                Text("准备中")
                  .themedFont(.caption, weight: .medium)
                  .foregroundStyle(.secondary)
              }
              Button(isSemanticReady ? "查看设置" : (isSemanticWorking ? "查看进度" : "去开启"), action: onOpenSemanticSearch)
                .buttonStyle(.appNormal)
                .accessibilityIdentifier("mcp-open-semantic-search")
            }
          }
        )
      }
    }
  }

  private var enableStatusLine: String {
    if !model.enabled { return "未开启" }
    if !model.helperAvailable { return "已开启 · 但这一版没带连接程序" }
    return model.status
  }

  private var copyInstructionsButton: some View {
    Button(copiedKey == "instructions" ? "已复制" : "复制说明") {
      copy(model.agentInstructions, key: "instructions")
    }
      .contentTransition(.opacity)
      .animation(copyLabelAnimation, value: copiedKey)
      .buttonStyle(.appProminent(theme.accent))
      .disabled(!model.enabled || !model.helperAvailable)
      .accessibilityIdentifier("mcp-copy-instructions")
  }

  @ViewBuilder private var advancedButtons: some View {
    Button(copiedKey == "config" ? "已复制" : "复制配置") {
      copy(model.connectionJSON, key: "config")
    }
      .contentTransition(.opacity)
      .animation(copyLabelAnimation, value: copiedKey)
      .buttonStyle(.appQuiet)
      .disabled(!model.helperAvailable)
    Button("重启服务") { model.restart() }
      .buttonStyle(.appQuiet)
      .disabled(!model.enabled)
  }

  private var copyLabelAnimation: Animation {
    DesignTokens.Motion.resolved(DesignTokens.Motion.quick, reduceMotion: reduceMotion)
  }

  private func copy(_ value: String, key: String) {
    NSPasteboard.general.clearContents()
    let ok = NSPasteboard.general.setString(value, forType: .string)
    copyResetTask?.cancel()
    copiedKey = ok ? key : nil
    copyNotice = ok ? "" : "没复制上，请再点一次。"
    copyResetTask = Task {
      try? await Task.sleep(for: ok ? .milliseconds(1_500) : .seconds(4))
      guard !Task.isCancelled else { return }
      copiedKey = nil
      copyNotice = ""
    }
  }
}
