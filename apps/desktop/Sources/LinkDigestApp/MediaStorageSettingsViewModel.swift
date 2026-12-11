import AppKit
import Combine
import LinkDigestAdapters
import LinkDigestCore

@MainActor
final class MediaStorageSettingsViewModel: ObservableObject {
  enum State: Equatable { case idle, saved, failed(String) }

  @Published private(set) var directoryPath = "默认（\(ProductDisplay.name)自己的文件夹）"
  @Published private(set) var usesCustomDirectory = false
  @Published private(set) var state: State = .idle
  @Published var autoSaveCapturedVideo = false {
    didSet {
      guard autoSaveCapturedVideo != oldValue else { return }
      store.autoSaveCapturedVideo = autoSaveCapturedVideo
      state = .saved
    }
  }
  /// History streaming recovery: auto-refresh vs manual “重新获取播放”.
  @Published var sessionMediaRestoreMode: SessionMediaRestoreMode = .default {
    didSet {
      guard sessionMediaRestoreMode != oldValue else { return }
      store.sessionMediaRestoreMode = sessionMediaRestoreMode
      state = .saved
    }
  }
  /// B 站重新获取时的清晰度偏好上限。
  @Published var bilibiliStreamQuality: BilibiliStreamQualityPreference = .default {
    didSet {
      guard bilibiliStreamQuality != oldValue else { return }
      store.bilibiliStreamQuality = bilibiliStreamQuality
      state = .saved
    }
  }
  @Published var isBilibiliLoginPresented = false
  /// 惰性：`SiteSessionController.bilibili` 会创建一个 WKWebsiteDataStore 分区，
  /// 只在进设置页时才需要；原来随 App 启动在主线程建。
  lazy var bilibiliSession = SiteSessionController.bilibili
  /// Ceiling for 保存到本地, in whole MB.
  ///
  /// 以前用整数 GB，那个粒度下 200 MB 这样的值根本表达不出来——区间收到
  /// 200 MB – 2 GB 之后，MB 才是能覆盖整个区间的单位。
  @Published var downloadLimitMegabytes: Int = LocalMediaStore.defaultDownloadLimitBytes / (1024 * 1024) {
    didSet {
      guard downloadLimitMegabytes != oldValue else { return }
      store.downloadLimitBytes = downloadLimitMegabytes * 1024 * 1024
      state = .saved
    }
  }

  static let minimumLimitMegabytes = LocalMediaStore.minimumDownloadLimitBytes / (1024 * 1024)
  static let maximumLimitMegabytes = LocalMediaStore.maximumDownloadLimitBytes / (1024 * 1024)
  /// 200 MB 一档：整个区间 19 步走完，既不用长按半天，也不会一步跨太多。
  static let limitStepMegabytes = 200

  /// 显示用：到 GB 量级就用 GB，免得出现「1800 MB」这种要心算的数字。
  ///
  /// 小数一律**向下**取，不四舍五入：2000 MB 是 1.95 GB，round 会把它显示成
  /// 「2 GB」，跟真正的顶档 2048 MB 撞成同一个字样，看起来像连按两下没反应。
  /// 宁可显示得保守一点，也不能让两个不同的档位长得一样。
  static func formattedLimit(megabytes: Int) -> String {
    guard megabytes >= 1024 else { return "\(megabytes) MB" }
    let gigabytes = Double(megabytes) / 1024
    let truncated = (gigabytes * 10).rounded(.down) / 10
    return truncated == truncated.rounded()
      ? "\(Int(truncated)) GB"
      : String(format: "%.1f GB", truncated)
  }

  // MARK: - 目录治理

  /// 孤儿扫描的状态机。
  ///
  /// 「扫描」和「删除」是**两步**，中间必须停在一个用户看得见数字的状态上。
  /// 一个按钮直接把文件删掉的设计在这里不能用：这些是用户已经保存到本机的视频，
  /// 删了就没了。
  enum OrphanState: Equatable {
    /// 没接上仓库清单。此时判不了孤儿——「查不到」和「真的一条都没有」长得一样，
    /// 而按后者行事会把整个目录当孤儿删掉。
    case unavailable
    case idle
    case scanning
    case scanned(count: Int, bytes: Int64)
    case deleted(count: Int, bytes: Int64)
    case failed(String)
  }

  @Published private(set) var orphanState: OrphanState = .unavailable
  private var scannedOrphans: [LocalMediaStore.MediaFile] = []

  /// 总容量上限开关。关闭（默认）时不限制，也不会有任何文件被自动删除。
  @Published var totalCapacityEnabled = false {
    didSet {
      guard totalCapacityEnabled != oldValue else { return }
      store.totalCapacityLimitBytes = totalCapacityEnabled
        ? totalCapacityGigabytes * 1024 * 1024 * 1024
        : LocalMediaStore.totalCapacityDisabled
      state = .saved
    }
  }

  @Published var totalCapacityGigabytes = MediaStorageSettingsViewModel.defaultCapacityGigabytes {
    didSet {
      guard totalCapacityGigabytes != oldValue else { return }
      guard totalCapacityEnabled else { return }
      store.totalCapacityLimitBytes = totalCapacityGigabytes * 1024 * 1024 * 1024
      state = .saved
    }
  }

  static let minimumCapacityGigabytes = LocalMediaStore.minimumTotalCapacityBytes / (1024 * 1024 * 1024)
  static let maximumCapacityGigabytes = LocalMediaStore.maximumTotalCapacityBytes / (1024 * 1024 * 1024)
  static let defaultCapacityGigabytes = 20
  static let capacityStepGigabytes = 5

  static func formattedBytes(_ bytes: Int64) -> String {
    let units: [(Double, String)] = [(1024 * 1024 * 1024, "GB"), (1024 * 1024, "MB"), (1024, "KB")]
    for (scale, name) in units where Double(bytes) >= scale {
      return String(format: "%.1f %@", Double(bytes) / scale, name)
    }
    return "\(bytes) B"
  }

  func scanOrphans() {
    guard let mediaStore, let inventory else {
      orphanState = .unavailable
      return
    }
    orphanState = .scanning
    Task { [mediaStore, inventory] in
      let result = await Task.detached { () -> Result<LocalMediaStore.OrphanScan, Error> in
        do {
          let known = Set(try inventory().map(\.relativePath))
          return .success(try mediaStore.scanOrphans(knownRelativePaths: known))
        } catch {
          return .failure(error)
        }
      }.value
      switch result {
      case let .success(scan):
        scannedOrphans = scan.files
        orphanState = .scanned(count: scan.count, bytes: scan.totalBytes)
      case .failure:
        scannedOrphans = []
        orphanState = .failed("没扫完，文件一个没动。稍后再点「扫描」。")
      }
    }
  }

  /// 只删刚才扫出来、并且已经在界面上给用户看过数字的那份清单。
  func deleteScannedOrphans() {
    guard let mediaStore, case .scanned = orphanState, !scannedOrphans.isEmpty else { return }
    let files = scannedOrphans
    Task { [mediaStore] in
      let report = await Task.detached { mediaStore.deleteOrphans(files) }.value
      scannedOrphans = []
      orphanState = .deleted(count: report.deleted.count, bytes: report.deletedBytes)
      if !report.refused.isEmpty {
        state = .failed("有 \(report.refused.count) 个文件没删掉，原样留着。重新扫描就能再试。")
      }
    }
  }

  // MARK: - 转写后清理视频

  enum TranscribedCleanupMode: String, CaseIterable, Hashable {
    case keep, afterTranscription, afterDays

    var title: String {
      switch self {
      case .keep: "一直保留"
      case .afterTranscription: "转写后删"
      case .afterDays: "到期删除"
      }
    }

    var explanation: String {
      switch self {
      case .keep: "默认。转写完视频也一直留在本机。"
      case .afterTranscription: "转写稿存好后就删掉视频文件，最省空间。"
      case .afterDays: "存满天数且已转写才删"
      }
    }
  }

  /// 改规则前先算一遍「现在就会删多少」，有要删的就停在这里等用户确认。
  struct CleanupConfirmation: Equatable {
    let policy: TranscribedVideoCleanupPolicy
    let count: Int
    let bytes: Int64
  }

  @Published private(set) var cleanupMode: TranscribedCleanupMode = .keep
  @Published private(set) var cleanupDays = TranscribedVideoCleanupPolicy.defaultDays
  @Published var pendingCleanupConfirmation: CleanupConfirmation?
  @Published private(set) var cleanupStatus: String?

  static let cleanupDayChoices = Array(TranscribedVideoCleanupPolicy.minimumDays...TranscribedVideoCleanupPolicy.maximumDays)

  private static func policy(mode: TranscribedCleanupMode, days: Int) -> TranscribedVideoCleanupPolicy {
    switch mode {
    case .keep: .keep
    case .afterTranscription: .afterTranscription
    case .afterDays: .afterDays(days)
    }
  }

  func selectCleanupMode(_ mode: TranscribedCleanupMode) {
    guard mode != cleanupMode else { return }
    propose(Self.policy(mode: mode, days: cleanupDays))
  }

  func selectCleanupDays(_ days: Int) {
    let clamped = TranscribedVideoCleanupPolicy.clampedDays(days)
    guard clamped != cleanupDays else { return }
    propose(.afterDays(clamped))
  }

  /// 「保留」和「现在没有要删的」直接生效；否则先弹确认，写明数量和体积。
  private func propose(_ policy: TranscribedVideoCleanupPolicy) {
    guard policy != .keep, let mediaStore else {
      apply(policy)
      return
    }
    Task { [mediaStore] in
      let candidates = await Task.detached { mediaStore.transcribedCleanupCandidates(policy: policy) }.value
      guard let candidates else {
        cleanupStatus = "现在读不到你保存的内容清单，规则没有改。重新打开汲作后再试。"
        return
      }
      if candidates.isEmpty {
        apply(policy)
      } else {
        pendingCleanupConfirmation = .init(
          policy: policy,
          count: candidates.count,
          bytes: candidates.reduce(0) { $0 + $1.byteSize }
        )
      }
    }
  }

  func confirmPendingCleanup() {
    guard let pending = pendingCleanupConfirmation else { return }
    pendingCleanupConfirmation = nil
    apply(pending.policy)
  }

  func cancelPendingCleanup() {
    pendingCleanupConfirmation = nil
  }

  private func apply(_ policy: TranscribedVideoCleanupPolicy) {
    store.transcribedVideoCleanup = policy
    loadCleanupPolicy()
    state = .saved
    cleanupStatus = nil
    guard policy != .keep, let mediaStore else { return }
    Task { [mediaStore] in
      guard let report = await TranscribedVideoCleaner.shared.run(mediaStore: mediaStore) else { return }
      if !report.deleted.isEmpty {
        cleanupStatus = "已清理 \(report.deleted.count) 个视频，释放 \(Self.formattedBytes(report.deletedBytes))。"
      }
      if !report.refused.isEmpty {
        cleanupStatus = (cleanupStatus ?? "") + "有 \(report.refused.count) 个文件没能删掉，原样留着，下次打开汲作会再试。"
      }
    }
  }

  private func loadCleanupPolicy() {
    cleanupDays = store.transcribedCleanupDays
    switch store.transcribedVideoCleanup {
    case .keep: cleanupMode = .keep
    case .afterTranscription: cleanupMode = .afterTranscription
    case let .afterDays(days):
      cleanupMode = .afterDays
      cleanupDays = days
    }
  }

  private let store: UserDefaultsMediaStoragePreferenceStore
  private let mediaStore: LocalMediaStore?
  private let inventory: (@Sendable () throws -> [MediaStorageEntry])?

  /// `mediaStore` / `inventory` 默认为空：设置页在组装期还没接上仓库时也要能打开，
  /// 只是治理那一栏显示「暂不可用」，而不是崩掉或者在没有清单的情况下乱删。
  init(
    store: UserDefaultsMediaStoragePreferenceStore,
    mediaStore: LocalMediaStore? = nil,
    inventory: (@Sendable () throws -> [MediaStorageEntry])? = nil
  ) {
    self.store = store
    self.mediaStore = mediaStore
    self.inventory = inventory
    load()
  }

  func load() {
    // Assigning through the published property would re-enter didSet and write
    // the value straight back, so read it into place without that round trip.
    // 读回来的字节数已经被 `clampedDownloadLimit` 收进新区间，所以旧安装里存的
    // 16 GB 会自动落到 2 GB，不需要单独的迁移。
    let storedMegabytes = store.downloadLimitBytes / (1024 * 1024)
    if storedMegabytes != downloadLimitMegabytes {
      _downloadLimitMegabytes = Published(initialValue: storedMegabytes)
    }
    let storedAutoSave = store.autoSaveCapturedVideo
    if storedAutoSave != autoSaveCapturedVideo {
      _autoSaveCapturedVideo = Published(initialValue: storedAutoSave)
    }
    let storedRestore = store.sessionMediaRestoreMode
    if storedRestore != sessionMediaRestoreMode {
      _sessionMediaRestoreMode = Published(initialValue: storedRestore)
    }
    let storedQuality = store.bilibiliStreamQuality
    if storedQuality != bilibiliStreamQuality {
      _bilibiliStreamQuality = Published(initialValue: storedQuality)
    }
    let storedCapacity = store.totalCapacityLimitBytes
    let capacityIsOn = storedCapacity > 0
    if capacityIsOn != totalCapacityEnabled {
      _totalCapacityEnabled = Published(initialValue: capacityIsOn)
    }
    if capacityIsOn {
      let gigabytes = max(Self.minimumCapacityGigabytes, storedCapacity / (1024 * 1024 * 1024))
      if gigabytes != totalCapacityGigabytes {
        _totalCapacityGigabytes = Published(initialValue: gigabytes)
      }
    }
    loadCleanupPolicy()
    if mediaStore != nil, inventory != nil {
      if orphanState == .unavailable { orphanState = .idle }
    } else {
      orphanState = .unavailable
    }
    Task { await bilibiliSession.refreshStatus() }
    do {
      if let url = try store.resolvedDirectoryURL() {
        directoryPath = url.path
        usesCustomDirectory = true
      } else {
        directoryPath = "默认（\(ProductDisplay.name)自己的文件夹）"
        usesCustomDirectory = false
      }
      state = .idle
    } catch let error as MediaStoragePreferenceError {
      usesCustomDirectory = store.hasCustomDirectory
      directoryPath = "已选择的位置当前不可用"
      state = .failed(error.userMessage)
    } catch {
      state = .failed("找不到你选的视频文件夹了，里面的视频没动过。点「选择文件夹」重新指一次。")
    }
  }

  /// A nil URL means the panel was cancelled and must not mutate preference.
  func applySelection(_ url: URL?) {
    guard let url else { return }
    do {
      try store.saveDirectory(url)
      directoryPath = url.path
      usesCustomDirectory = true
      state = .saved
    } catch let error as MediaStoragePreferenceError {
      state = .failed(error.userMessage)
    } catch {
      state = .failed("没能记住这个文件夹，视频仍存在原来的位置。请重选一次或换一个。")
    }
  }

  func restoreDefault() {
    store.clearDirectory()
    directoryPath = "默认（\(ProductDisplay.name)自己的文件夹）"
    usesCustomDirectory = false
    state = .saved
  }

  /// 当前生效的视频存放目录（自定义优先，否则回落到 App 默认目录），供「打开」按钮直达访达。
  var resolvedOpenDirectoryURL: URL? {
    if let custom = try? store.resolvedDirectoryURL() {
      return custom
    }
    return mediaStore?.mediaRoot
  }

  func presentBilibiliLogin() {
    isBilibiliLoginPresented = true
  }

  func clearBilibiliSession() {
    Task {
      await bilibiliSession.clear()
      state = .saved
    }
  }
}
