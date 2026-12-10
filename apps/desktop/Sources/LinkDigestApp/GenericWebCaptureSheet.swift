import AppKit
import CryptoKit
import Foundation
import LinkDigestAdapters
import LinkDigestCore
import SwiftUI
import WebKit

/// App 内置泛网页登录与视频流采集控制器。
///
/// 使用一个独立于系统浏览器的持久 `WKWebsiteDataStore`，供用户直接在汲作内登录任意
/// 私域课、付费专栏或直播站（如星橙知道、小鹅通、企业知识库等）；登录后实时嗅探页面
/// 加载的 MP4 / HLS / FLV 流，直接转入桌面端下载入库或后台 `ffmpeg` 直播录制。
@MainActor
final class GenericWebCaptureController: ObservableObject {
  enum StreamKind: String, Equatable, Sendable {
    case hls
    case flv
    case directFile

    var badge: String {
      switch self {
      case .hls: "HLS"
      case .flv: "FLV"
      case .directFile: "MP4"
      }
    }

    var isRecordableLive: Bool {
      self == .hls || self == .flv
    }
  }

  struct DetectedStream: Identifiable, Equatable, Sendable {
    let id: String
    let kind: StreamKind
    let url: String
    let label: String
    let mimeType: String
  }

  struct ProbeSnapshot: Equatable, Sendable {
    let pageURL: String
    let title: String
    let streams: [DetectedStream]
    let hasWebRTC: Bool
  }

  private static let dataStoreIDKey = "genericWebCapture.dataStoreID"

  @Published var isPresented = false
  @Published var addressText = ""
  @Published private(set) var currentURL: URL?
  @Published private(set) var pageTitle = ""
  @Published private(set) var isLoading = false
  @Published private(set) var canGoBack = false
  @Published private(set) var detectedStreams: [DetectedStream] = []
  @Published var selectedStreamID: String?
  @Published private(set) var hasWebRTC = false
  @Published private(set) var isWorking = false
  @Published private(set) var statusMessage: String?
  @Published private(set) var errorMessage: String?

  let dataStore: WKWebsiteDataStore
  weak var webView: WKWebView?
  private var probeTask: Task<Void, Never>?

  /// 回调：把内置窗口抓到的网页 + 可选媒体描述送进既有入库管线（含自动下载与转写）。
  var onSaveCapture: (@MainActor (CaptureEnvelopeV2?, CapturedDocument) async throws -> Void)?
  /// 回调：把内置窗口嗅探到的 HLS/FLV 流直接转交 `LiveRecordingController` 后台录制。
  var onStartLiveRecording: (@MainActor (LiveRecordingRequest) -> CaptureReceiver.LiveRecordingAcceptance)?

  init(defaults: UserDefaults = .standard) {
    let uuid: UUID
    if let raw = defaults.string(forKey: Self.dataStoreIDKey), let existing = UUID(uuidString: raw) {
      uuid = existing
    } else {
      uuid = UUID()
      defaults.set(uuid.uuidString, forKey: Self.dataStoreIDKey)
    }
    dataStore = WKWebsiteDataStore(forIdentifier: uuid)
  }

  var selectedStream: DetectedStream? {
    if let selectedStreamID, let match = detectedStreams.first(where: { $0.id == selectedStreamID }) {
      return match
    }
    return detectedStreams.first
  }

  func open(url rawURL: String? = nil) {
    statusMessage = nil
    errorMessage = nil
    if let rawURL, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      addressText = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
      if let parsed = Self.normalizedNavigationURL(addressText) {
        currentURL = parsed
        detectedStreams = []
        selectedStreamID = nil
        hasWebRTC = false
        webView?.load(URLRequest(url: parsed))
      }
    }
    isPresented = true
  }

  func navigateToAddress() {
    errorMessage = nil
    statusMessage = nil
    guard let url = Self.normalizedNavigationURL(addressText) else {
      errorMessage = "请输入有效的 http 或 https 网页链接。"
      return
    }
    addressText = url.absoluteString
    currentURL = url
    detectedStreams = []
    selectedStreamID = nil
    hasWebRTC = false
    webView?.load(URLRequest(url: url))
  }

  func goBack() {
    webView?.goBack()
  }

  func reload() {
    errorMessage = nil
    webView?.reload()
  }

  func updateNavigationState(url: URL?, title: String?, isLoading: Bool, canGoBack: Bool) {
    if let url, url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" {
      currentURL = url
      addressText = url.absoluteString
    }
    if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      pageTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    self.isLoading = isLoading
    self.canGoBack = canGoBack
  }

  func startAutoProbeLoop() {
    probeTask?.cancel()
    probeTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(2.5))
        guard !Task.isCancelled, let self, self.isPresented else { break }
        await self.probeCurrentPage(silent: true)
      }
    }
  }

  func stopAutoProbeLoop() {
    probeTask?.cancel()
    probeTask = nil
  }

  func probeCurrentPage(silent: Bool = false) async {
    guard let webView else { return }
    do {
      let raw = try await webView.evaluateJavaScript(Self.probeScript)
      guard let json = raw as? String else { return }
      let fallbackURL = webView.url?.absoluteString ?? currentURL?.absoluteString ?? addressText
      let snapshot = Self.parseProbeJSON(json, fallbackURL: fallbackURL)
      if !snapshot.title.isEmpty { pageTitle = snapshot.title }
      detectedStreams = snapshot.streams
      hasWebRTC = snapshot.hasWebRTC
      if let selected = selectedStreamID, !snapshot.streams.contains(where: { $0.id == selected }) {
        selectedStreamID = snapshot.streams.first?.id
      } else if selectedStreamID == nil {
        selectedStreamID = snapshot.streams.first?.id
      }
      if !silent {
        if snapshot.streams.isEmpty {
          statusMessage = snapshot.hasWebRTC
            ? "当前画面走 WebRTC 实时流，请点击播放器里的「线路切换 / 兼容线路」。"
            : "暂未发现可下载视频流；若视频尚未起播，请先点播放后再点刷新。"
        } else {
          statusMessage = "已识别 \(snapshot.streams.count) 条视频流。"
        }
      }
    } catch {
      if !silent { errorMessage = "页面探测失败，请等待页面加载完成后重试。" }
    }
  }

  func startLiveRecordingFromSelectedStream() {
    errorMessage = nil
    statusMessage = nil
    guard let onStartLiveRecording else {
      errorMessage = "当前无法启动直播录制，请重启汲作后重试。"
      return
    }
    let pageURLString = webView?.url?.absoluteString ?? currentURL?.absoluteString ?? addressText
    guard let request = Self.makeLiveRecordingRequest(
      pageURL: pageURLString,
      title: pageTitle,
      streams: detectedStreams,
      selectedID: selectedStream?.id
    ) else {
      errorMessage = "当前没有可录制的 HTTPS 页面或 HLS/FLV 视频流。"
      return
    }
    switch onStartLiveRecording(request) {
    case .accepted:
      statusMessage = "已转入汲作后台录制，可关闭此窗口，顶栏会实时显示进度。"
    case let .rejected(code):
      errorMessage = Self.liveRejectionMessage(code)
    }
  }

  func saveCurrentPageWithMedia() async {
    guard !isWorking else { return }
    errorMessage = nil
    statusMessage = nil
    guard let webView, let onSaveCapture else {
      errorMessage = "当前页面尚未就绪。"
      return
    }
    let pageURLString = webView.url?.absoluteString ?? currentURL?.absoluteString ?? addressText
    guard let pageURL = URL(string: pageURLString),
          let scheme = pageURL.scheme?.lowercased(),
          scheme == "https" || scheme == "http"
    else {
      errorMessage = "当前页面地址无效，无法保存。"
      return
    }

    isWorking = true
    defer { isWorking = false }

    await probeCurrentPage(silent: true)

    let extracted = await extractPageText(from: webView, fallbackTitle: pageTitle)
    let resolvedTitle = extracted.title.isEmpty ? (pageTitle.isEmpty ? (pageURL.host ?? "网页内容") : pageTitle) : extracted.title
    let resolvedBody = extracted.text.isEmpty ? "# \(resolvedTitle)" : extracted.text
    let now = ISO8601DateFormatter().string(from: Date())
    let requestID = UUID().uuidString.lowercased()

    let stream = selectedStream
    let descriptor: MediaDescriptor? = {
      guard let stream,
            let streamURL = URL(string: stream.url),
            streamURL.scheme?.lowercased() == "https",
            stream.kind == .directFile || stream.kind == .hls
      else { return nil }
      return MediaDescriptor(
        kind: stream.kind == .directFile ? .directFile : .hls,
        pageURL: pageURLString,
        canonicalURL: pageURLString,
        platform: "generic",
        ephemeralPlaybackURL: stream.url,
        mimeType: stream.mimeType,
        transcriptionCapability: stream.kind == .directFile ? .supported : .conditional,
        candidateCount: max(1, detectedStreams.count),
        selectionReason: .singleCandidate,
        playbackState: .playing
      )
    }()

    let document = CapturedDocument(
      requestID: requestID,
      createdAt: now,
      origin: .browserCapture,
      url: pageURLString,
      title: resolvedTitle,
      platform: "generic",
      method: "rendered_dom",
      text: resolvedBody,
      completeness: extracted.text.count >= 200 ? "full_article" : "visible_only",
      capturedAt: now,
      sourceLabel: "内置登录窗口",
      usedCookie: true
    )

    let envelope: CaptureEnvelopeV2? = descriptor.map { media in
      CaptureEnvelopeV2(
        requestId: requestID,
        createdAt: now,
        source: .init(kind: "browser_capture", url: pageURLString, title: resolvedTitle, platform: "generic"),
        capture: .init(
          method: "rendered_dom",
          text: resolvedBody,
          characterCount: resolvedBody.unicodeScalars.count,
          completeness: extracted.text.count >= 200 ? "full_article" : "visible_only",
          capturedAt: now
        ),
        evidence: .init(sourceLabel: "内置登录窗口", usedCookie: true),
        media: media
      )
    }

    do {
      try await onSaveCapture(envelope, document)
      statusMessage = descriptor != nil
        ? "已保存到汲作，正在按设置自动下载视频并准备转写。"
        : "已保存当前网页正文到汲作。"
    } catch {
      errorMessage = "保存失败：\(error.localizedDescription)"
    }
  }

  func clearSession() async {
    let types = WKWebsiteDataStore.allWebsiteDataTypes()
    await dataStore.removeData(ofTypes: types, modifiedSince: .distantPast)
    detectedStreams = []
    selectedStreamID = nil
    hasWebRTC = false
    statusMessage = "已清除本窗口的所有登录态与站点数据。"
  }

  // MARK: - 纯逻辑辅助（可直接单测）

  static func normalizedNavigationURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let extracted = ExplicitWebLinkInput.singleURL(from: trimmed) {
      return extracted
    }
    let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
    guard let url = URL(string: candidate),
          let scheme = url.scheme?.lowercased(),
          scheme == "https" || scheme == "http",
          let host = url.host,
          host.contains(".")
    else { return nil }
    return url
  }

  static func parseProbeJSON(_ json: String, fallbackURL: String) -> ProbeSnapshot {
    guard let data = json.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
      return ProbeSnapshot(pageURL: fallbackURL, title: "", streams: [], hasWebRTC: false)
    }
    let pageURL = (object["pageURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackURL
    let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let rawURLs = (object["urls"] as? [String]) ?? []
    let hasWebRTC = (object["hasWebRTC"] as? Bool) ?? false

    // 倒序去重：最近加载 / 刚刚切线路的流排最前。
    var seen = Set<String>()
    var streams: [DetectedStream] = []
    var hlsCount = 0
    var flvCount = 0
    var mp4Count = 0
    for raw in rawURLs.reversed() {
      let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard cleaned.count <= 8_192,
            let url = URL(string: cleaned),
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            url.user == nil,
            url.password == nil,
            seen.insert(cleaned).inserted
      else { continue }
      let path = url.path.lowercased()
      let fileName = url.lastPathComponent
      if path.hasSuffix(".m3u8") {
        hlsCount += 1
        streams.append(.init(
          id: cleaned,
          kind: .hls,
          url: cleaned,
          label: streamDisplayLabel(prefix: "HLS", index: hlsCount, fileName: fileName),
          mimeType: "application/vnd.apple.mpegurl"
        ))
      } else if path.hasSuffix(".flv") {
        flvCount += 1
        streams.append(.init(
          id: cleaned,
          kind: .flv,
          url: cleaned,
          label: streamDisplayLabel(prefix: "FLV", index: flvCount, fileName: fileName),
          mimeType: "video/x-flv"
        ))
      } else if path.hasSuffix(".mp4") || path.hasSuffix(".mov") || path.hasSuffix(".m4v") {
        mp4Count += 1
        streams.append(.init(
          id: cleaned,
          kind: .directFile,
          url: cleaned,
          label: streamDisplayLabel(prefix: "MP4", index: mp4Count, fileName: fileName),
          mimeType: path.hasSuffix(".mov") ? "video/quicktime" : "video/mp4"
        ))
      }
    }
    return ProbeSnapshot(
      pageURL: pageURL,
      title: title,
      streams: streams,
      hasWebRTC: hasWebRTC && streams.isEmpty
    )
  }

  static func makeLiveRecordingRequest(
    pageURL: String,
    title: String,
    streams: [DetectedStream],
    selectedID: String?
  ) -> LiveRecordingRequest? {
    guard let parsedPage = URL(string: pageURL),
          parsedPage.scheme?.lowercased() == "https",
          let host = parsedPage.host?.lowercased(),
          !host.isEmpty
    else { return nil }

    let recordable = streams.filter(\.kind.isRecordableLive)
    guard !recordable.isEmpty else { return nil }

    // 把用户选中的流放在最前面，保证对应到 `.origin` 槽位。
    let ordered: [DetectedStream]
    if let selectedID, let picked = recordable.first(where: { $0.id == selectedID }) {
      ordered = [picked] + recordable.filter { $0.id != selectedID }
    } else {
      ordered = recordable
    }

    let slots: [LiveQuality] = [.origin, .hd, .sd, .ld]
    var hlsIndex = 0
    var flvIndex = 0
    var variants: [LiveStreamVariant] = []
    for item in ordered {
      let container: LiveStreamContainer = item.kind == .hls ? .hls : .flv
      let idx = container == .hls ? hlsIndex : flvIndex
      guard idx < slots.count else { continue }
      if container == .hls { hlsIndex += 1 } else { flvIndex += 1 }
      variants.append(LiveStreamVariant(
        quality: slots[idx],
        container: container,
        url: item.url,
        label: String(item.label.prefix(32))
      ))
    }
    guard !variants.isEmpty else { return nil }

    let referer = VideoMediaDownloader.originReferer(from: pageURL)?.referer ?? "https://\(host)/"
    let digest = SHA256.hash(data: Data(pageURL.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    let slug = host.replacingOccurrences(of: "www.", with: "")
      .unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
      .reduce(into: "") { $0.append($1) }
      .prefix(20)
    let roomID = "web-\(slug)-\(digest)"

    return LiveRecordingRequest(
      requestId: UUID().uuidString.lowercased(),
      createdAt: ISO8601DateFormatter().string(from: Date()),
      platform: .generic,
      pageURL: pageURL,
      roomID: String(roomID.prefix(64)),
      title: title.isEmpty ? nil : String(title.prefix(200)),
      quality: .origin,
      variants: variants,
      referer: referer,
      userAgent: LiveRecordingRequest.defaultUserAgent
    )
  }

  private static func streamDisplayLabel(prefix: String, index: Int, fileName: String) -> String {
    let stem = fileName
      .replacingOccurrences(of: #"\.(?:m3u8|flv|mp4|mov|m4v)$"#, with: "", options: [.regularExpression, .caseInsensitive])
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !stem.isEmpty && stem.count <= 16 {
      return "\(prefix) · \(stem)"
    }
    return "\(prefix) 线路 \(index)"
  }

  private static func liveRejectionMessage(_ code: String) -> String {
    switch code {
    case "LIVE_FFMPEG_NOT_FOUND": "找不到录制组件（ffmpeg），请确认已安装后重试。"
    case "LIVE_ALREADY_RECORDING": "这个直播间已经在录制中了，请查看顶栏录制进度。"
    case "LIVE_DISK_UNAVAILABLE": "磁盘可用空间不足（至少需要 2 GB），请清理空间后重试。"
    default: "未能开始录制（\(code)），请刷新流后重试。"
    }
  }

  private func extractPageText(from webView: WKWebView, fallbackTitle: String) async -> (title: String, text: String) {
    let script = """
      (() => {
        const title = (document.title || '').trim();
        const raw = (document.body && document.body.innerText) ? document.body.innerText : '';
        const text = raw.replace(/\\n{3,}/g, '\\n\\n').trim().slice(0, 120000);
        return JSON.stringify({ title, text });
      })()
      """
    guard let raw = (try? await webView.evaluateJavaScript(script)) as? String,
          let data = raw.data(using: .utf8),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
      return (fallbackTitle, "")
    }
    return (
      (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackTitle,
      (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    )
  }

  /// 三层只读页面流嗅探脚本（与扩展 `generic-live.ts` 同口径：Performance Resource + DOM/ShadowDOM + 播放器/Vue 内存状态）。
  static let probeScript = #"""
  (() => {
    const STREAM_RE = /^https?:\/\/[^\s"'<>]+?\.(?:m3u8|flv|mp4|mov|m4v)(?:[?#][^\s"'<>]*)?$/i;
    const urls = [];
    const runtimeRoots = [];
    let hasWebRTC = false;

    const pushVue = (el) => {
      if (!el) return;
      if (el.player && typeof el.player === 'object') runtimeRoots.push(el.player);
      let vm = el.__vue__;
      for (let hop = 0; vm && typeof vm === 'object' && hop < 6; hop++) {
        runtimeRoots.push(vm);
        try {
          if (vm.$data && typeof vm.$data === 'object') runtimeRoots.push(vm.$data);
          if (vm.details && typeof vm.details === 'object') runtimeRoots.push(vm.details);
          if (vm.player && typeof vm.player === 'object') runtimeRoots.push(vm.player);
          vm = vm.$parent;
        } catch { break; }
      }
      let comp = el.__vueParentComponent;
      for (let hop = 0; comp && typeof comp === 'object' && hop < 6; hop++) {
        try {
          if (comp.setupState && typeof comp.setupState === 'object') runtimeRoots.push(comp.setupState);
          if (comp.data && typeof comp.data === 'object') runtimeRoots.push(comp.data);
          if (comp.props && typeof comp.props === 'object') runtimeRoots.push(comp.props);
          if (comp.proxy && typeof comp.proxy === 'object') runtimeRoots.push(comp.proxy);
          comp = comp.parent;
        } catch { break; }
      }
    };

    const scanDoc = (doc) => {
      const win = doc.defaultView;
      try {
        const entries = win?.performance?.getEntriesByType?.('resource') || [];
        for (const e of entries) {
          if (typeof e?.name === 'string' && STREAM_RE.test(e.name)) urls.push(e.name);
        }
      } catch {}
      try {
        const vjs = win?.videojs;
        if (typeof vjs?.getAllPlayers === 'function') {
          for (const p of vjs.getAllPlayers() || []) runtimeRoots.push(p);
        }
        if (vjs?.players && typeof vjs.players === 'object') {
          for (const p of Object.values(vjs.players)) runtimeRoots.push(p);
        }
      } catch {}
      const visit = (root) => {
        for (const v of root.querySelectorAll('video')) {
          const src = v.currentSrc || v.src || v.getAttribute('src') || '';
          if (src && STREAM_RE.test(src)) urls.push(src);
          for (const s of v.querySelectorAll('source')) {
            const ss = s.getAttribute('src') || '';
            if (ss && STREAM_RE.test(ss)) urls.push(ss);
          }
          try { if (v.srcObject != null) hasWebRTC = true; } catch {}
          let cur = v;
          for (let d = 0; cur && d < 12; d++) { pushVue(cur); cur = cur.parentElement; }
        }
        for (const sel of ['#player-container-id', "[id*='player']", 'uni-page', '#app']) {
          try { for (const el of root.querySelectorAll(sel)) pushVue(el); } catch {}
        }
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      };
      visit(doc);
      for (const f of doc.querySelectorAll('iframe')) {
        try { if (f.contentDocument && f.contentDocument !== doc) scanDoc(f.contentDocument); } catch {}
      }
    };

    scanDoc(document);

    const seen = new WeakSet();
    const queue = runtimeRoots.filter((r) => r && typeof r === 'object').map((r) => ({ v: r, d: 0 }));
    const runtimeURLs = [];
    let visited = 0;
    const skip = new Set(['$el','$root','$children','$slots','$scopedSlots','$vnode','_vnode','vnode','subTree','window','document','parentNode','parentElement','ownerDocument','view','style','classList']);
    while (queue.length && visited < 1200) {
      const { v, d } = queue.shift();
      if (typeof v === 'string') {
        const t = v.trim();
        if (t.length <= 8192 && STREAM_RE.test(t)) runtimeURLs.push(t);
        continue;
      }
      if (!v || typeof v !== 'object' || seen.has(v)) continue;
      if ((typeof Node !== 'undefined' && v instanceof Node) || (typeof Window !== 'undefined' && v instanceof Window)) continue;
      seen.add(v);
      visited++;
      if (d >= 7) continue;
      if (Array.isArray(v)) {
        for (let i = 0; i < Math.min(v.length, 64); i++) {
          try { const it = v[i]; if (typeof it === 'string' || (it && typeof it === 'object')) queue.push({ v: it, d: d + 1 }); } catch {}
        }
        continue;
      }
      let keys;
      try { keys = Object.keys(v); } catch { continue; }
      const pri = keys.filter((k) => /hls|flv|pull|play|stream|source|video|media|multiResolution|transcode|detail|option|url|address|config|data|setupState|proxy|props/i.test(k));
      const ord = pri.length ? [...pri, ...keys.filter((k) => !pri.includes(k))] : keys;
      for (let i = 0; i < Math.min(ord.length, 80); i++) {
        const k = ord[i];
        if (k.startsWith('__') || skip.has(k)) continue;
        try { const nxt = v[k]; if (typeof nxt === 'string' || (nxt && typeof nxt === 'object')) queue.push({ v: nxt, d: d + 1 }); } catch {}
      }
    }

    return JSON.stringify({
      pageURL: location.href,
      title: document.title || '',
      urls: [...runtimeURLs, ...urls],
      hasWebRTC
    });
  })()
  """#
}

/// 内置泛网页登录采集窗口 UI。
struct GenericWebCaptureSheet: View {
  @ObservedObject var controller: GenericWebCaptureController
  @Environment(\.dismiss) private var dismiss
  @Environment(\.appTheme) private var appTheme
  @State private var confirmClear = false

  var body: some View {
    VStack(spacing: 0) {
      topNavigationBar
      Divider()
      captureActionBar
      Divider()
      GenericWebCaptureWebView(controller: controller)
        .frame(minWidth: 920, minHeight: 540)
      Divider()
      footerBar
    }
    .frame(minWidth: 920, idealWidth: 980, minHeight: 680, idealHeight: 720)
    .onAppear {
      controller.startAutoProbeLoop()
    }
    .onDisappear {
      controller.stopAutoProbeLoop()
    }
    .confirmationDialog(
      "清除内置采集窗口的全部登录态？",
      isPresented: $confirmClear,
      titleVisibility: .visible
    ) {
      Button("清除登录态", role: .destructive) {
        Task { await controller.clearSession() }
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("只清除本窗口保存的网站 Cookie 与本地存储，不影响外部浏览器和已保存的资料。")
    }
  }

  private var topNavigationBar: some View {
    HStack(spacing: DesignTokens.Space.sm) {
      Button { controller.goBack() } label: {
        Image(systemName: "chevron.left")
      }
      .buttonStyle(.borderless)
      .disabled(!controller.canGoBack)
      .help("后退")

      Button { controller.reload() } label: {
        Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
      }
      .buttonStyle(.borderless)
      .help("刷新页面")

      TextField("输入需要登录的网页或课程链接（https://…）", text: $controller.addressText)
        .textFieldStyle(.roundedBorder)
        .onSubmit { controller.navigateToAddress() }
        .accessibilityIdentifier("generic-web-capture-url")

      Button("前往") { controller.navigateToAddress() }
        .controlSize(.small)

      Button("完成") { dismiss() }
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier("generic-web-capture-done")
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private var captureActionBar: some View {
    HStack(spacing: DesignTokens.Space.md) {
      if !controller.detectedStreams.isEmpty {
        HStack(spacing: 6) {
          Circle()
            .fill(appTheme.success)
            .frame(width: 7, height: 7)
          Text("已识别 \(controller.detectedStreams.count) 条视频流")
            .themedFont(.subheadline, weight: .medium)
        }

        if controller.detectedStreams.count > 1 {
          Picker("选择视频流", selection: Binding(
            get: { controller.selectedStreamID ?? controller.detectedStreams.first?.id ?? "" },
            set: { controller.selectedStreamID = $0 }
          )) {
            ForEach(controller.detectedStreams) { stream in
              Text(stream.label).tag(stream.id)
            }
          }
          .labelsHidden()
          .frame(maxWidth: 220)
        } else if let only = controller.detectedStreams.first {
          Text(only.label)
            .themedFont(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(appTheme.accent.opacity(0.10), in: Capsule())
            .foregroundStyle(appTheme.accent)
        }
      } else if controller.hasWebRTC {
        Label("检测到 WebRTC 实时流，请点击播放器里的「线路切换 / 兼容线路」", systemImage: "antenna.radiowaves.left.and.right")
          .themedFont(.subheadline)
          .foregroundStyle(appTheme.warning)
      } else {
        Label("在下方登录并打开视频或文章，系统会自动探测视频流", systemImage: "globe")
          .themedFont(.subheadline)
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 0)

      Button {
        Task { await controller.probeCurrentPage(silent: false) }
      } label: {
        Image(systemName: "magnifyingglass")
      }
      .buttonStyle(.borderless)
      .help("重新扫描页面视频流")
      .accessibilityIdentifier("generic-web-capture-probe")

      if let selected = controller.selectedStream, selected.kind.isRecordableLive {
        Button("保存本页") {
          Task { await controller.saveCurrentPageWithMedia() }
        }
        .controlSize(.small)
        .disabled(controller.isWorking)

        Button("后台录制直播") {
          controller.startLiveRecordingFromSelectedStream()
        }
        .buttonStyle(.borderedProminent)
        .tint(appTheme.accent)
        .controlSize(.small)
        .accessibilityIdentifier("generic-web-capture-record")
      } else if controller.selectedStream != nil {
        Button(controller.isWorking ? "正在保存…" : "保存本页与视频") {
          Task { await controller.saveCurrentPageWithMedia() }
        }
        .buttonStyle(.borderedProminent)
        .tint(appTheme.accent)
        .controlSize(.small)
        .disabled(controller.isWorking)
        .accessibilityIdentifier("generic-web-capture-save-media")
      } else {
        Button(controller.isWorking ? "正在保存…" : "保存当前网页") {
          Task { await controller.saveCurrentPageWithMedia() }
        }
        .controlSize(.small)
        .disabled(controller.isWorking || controller.currentURL == nil)
        .accessibilityIdentifier("generic-web-capture-save-page")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .background(appTheme.card)
  }

  private var footerBar: some View {
    HStack(spacing: DesignTokens.Space.md) {
      Button("清除登录态", role: .destructive) { confirmClear = true }
        .buttonStyle(.borderless)
        .themedFont(.caption)
        .accessibilityIdentifier("generic-web-capture-clear")

      if let error = controller.errorMessage {
        Text(error)
          .themedFont(.caption)
          .foregroundStyle(appTheme.danger)
          .lineLimit(1)
      } else if let status = controller.statusMessage {
        Text(status)
          .themedFont(.caption)
          .foregroundStyle(appTheme.success)
          .lineLimit(1)
      }

      Spacer(minLength: 0)

      Text("独立会话仅存于本机，下次打开同站免登")
        .themedFont(.caption2)
        .foregroundStyle(.tertiary)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }
}

private struct GenericWebCaptureWebView: NSViewRepresentable {
  let controller: GenericWebCaptureController

  func makeCoordinator() -> Coordinator {
    Coordinator(controller: controller)
  }

  func makeNSView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = controller.dataStore
    config.mediaTypesRequiringUserActionForPlayback = []
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = LiveRecordingRequest.defaultUserAgent
    webView.navigationDelegate = context.coordinator
    webView.uiDelegate = context.coordinator
    controller.webView = webView
    if let initialURL = controller.currentURL {
      webView.load(URLRequest(url: initialURL))
    }
    return webView
  }

  func updateNSView(_ nsView: WKWebView, context: Context) {
    controller.webView = nsView
  }

  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let controller: GenericWebCaptureController

    init(controller: GenericWebCaptureController) {
      self.controller = controller
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
      controller.updateNavigationState(
        url: webView.url,
        title: webView.title,
        isLoading: true,
        canGoBack: webView.canGoBack
      )
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
      controller.updateNavigationState(
        url: webView.url,
        title: webView.title,
        isLoading: false,
        canGoBack: webView.canGoBack
      )
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(800))
        await controller.probeCurrentPage(silent: true)
      }
    }

    func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError _: Error) {
      controller.updateNavigationState(
        url: webView.url,
        title: webView.title,
        isLoading: false,
        canGoBack: webView.canGoBack
      )
    }

    func webView(
      _ webView: WKWebView,
      createWebViewWith _: WKWebViewConfiguration,
      for navigationAction: WKNavigationAction,
      windowFeatures _: WKWindowFeatures
    ) -> WKWebView? {
      if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
        webView.load(URLRequest(url: url))
      }
      return nil
    }
  }
}
