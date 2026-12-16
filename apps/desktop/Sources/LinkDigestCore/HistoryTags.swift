import Foundation

/// A small, local-only label attached to a history task. `name` preserves the
/// first accepted spelling for display; `normalizedName` is the stable
/// case-insensitive key used by persistence and SQL filtering.
public struct HistoryTag: Codable, Sendable, Equatable, Hashable, Identifiable {
  public let name: String
  public let normalizedName: String

  public var id: String { normalizedName }

  public init?(rawValue: String) {
    guard let value = HistoryTagNormalizer.normalized(rawValue) else { return nil }
    name = value.name
    normalizedName = value.normalizedName
  }

  public init(name: String, normalizedName: String) {
    self.name = name
    self.normalizedName = normalizedName
  }
}

/// One query value for the history board. Tags and free-text search are
/// deliberately independent so both are evaluated in SQLite, never by
/// filtering an already-loaded in-memory page.
public enum HistoryListScope: String, Sendable, Equatable, CaseIterable {
  case all
  case recent
  case unsummarized
  /// 待校对：有本机转写、还没用模型校对过（2026-09-28 工序印：缺「校」这枚章）。
  case untidied
  /// 待转写：带音视频、还没有文字稿的（2026-09-30）。以前导入的、同步来的语音备忘录、
  /// 抓来没转的视频都在这里，可以一键排队本机转写。
  case untranscribed
  case favorite
  /// 自有：以用户自己为说话主体的内容——笔记、作品、备忘录、语音备忘录，
  /// 以及被手动改成「自有」的资料。与 `.external` 互补，两者之和 = 全部。
  case own
  /// 外部：别人说的内容。规则见 `ContentOwnership`。
  case external
  /// 用户自己写的笔记。
  ///
  /// 它是**独立区域**，不是一个筛选条件：除了 `.notes` 自己，其余所有作用域都把笔记
  /// 排除在外。抓来的资料和自己写的东西混在一张列表里，找素材时会被自己的草稿打断，
  /// 写东西时又要在一堆网页里翻——两件事的心智完全不同。
  ///
  /// 底层仍与抓取记录共用同一张表，所以标签、搜索、导出、翻译一概照常可用。
  case notes

  /// 工作台里的稿件。它属于「过程」,不该出现在任何浏览列表里——
  /// 稿子是从某件创作里打开的,不是从列表里翻出来的。
  case drafts

  /// 输出:已完成的作品。这是三个模块里的第三个,装的是「我做出来的东西」。
  case works

  /// 回收站：被删掉、还没到期清掉的那些。
  ///
  /// 它和其它作用域是**反向**关系：其余每一个都要求「没被删」，只有这里要求
  /// 「被删了」。所以它不是又一个筛选条件，而是同一张表的另一面。
  ///
  /// 排序按删除时间倒序（最近扔进去的在最上面），不按更新时间——用户来回收站
  /// 是因为「刚才删错了」，他要找的东西一定在最前面。
  case trash

  /// 该作用域是否只看回收站。
  public var isTrashOnly: Bool { self == .trash }

  /// 该作用域是否只看笔记。
  public var isNotesOnly: Bool { self == .notes }
  /// 该作用域是否只看稿件。
  public var isDraftsOnly: Bool { self == .drafts }
  /// 该作用域是否只看成品。
  public var isWorksOnly: Bool { self == .works }
}

/// 回收站保留多久。
///
/// 30 天：这个数字要同时满足两件事——足够长到「上周删的，这周发现还要用」还能
/// 找回来，又足够短到回收站不会变成第二个永不清理的仓库。系统废纸篓、相册
/// 「最近删除」用的也是同一量级，用户对它已经有直觉，不需要再解释一遍。
///
/// 收成常量而不是在启动那行里写 `30`：这个数字会同时出现在启动清理和界面文案
/// 里，两处各写一个字面量就是「界面写着 30 天、实际按 7 天清」的来源。
public enum HistoryTrashPolicy {
  public static let retentionDays = 30
}

/// The small navigation rail is fed by database aggregation, not by a loaded
/// list page. A platform is its normalized host because that is the stable
/// cross-language value used by both the Swift UI and SQLite filters.
public struct HistoryNavigationPlatform: Sendable, Equatable, Identifiable {
  public let host: String
  public let count: Int
  public var id: String { host }
  public init(host: String, count: Int) { self.host = host; self.count = count }
}

public struct HistoryNavigationTag: Sendable, Equatable, Identifiable {
  public let tag: HistoryTag
  public let count: Int
  public var id: String { tag.normalizedName }
  public init(tag: HistoryTag, count: Int) { self.tag = tag; self.count = count }
}

public struct HistoryNavigationForm: Sendable, Equatable, Identifiable {
  public let form: ContentForm
  public let count: Int
  public var id: String { form.rawValue }
  public init(form: ContentForm, count: Int) { self.form = form; self.count = count }
}

public struct HistoryNavigationCounts: Sendable, Equatable {
  public let all: Int
  public let recent: Int
  public let unsummarized: Int
  /// 有转写、还没校对的条数（侧栏「待校对」）。
  public let untidied: Int
  /// 带音视频、还没转写的条数（侧栏「待转写」）。
  public let untranscribed: Int
  /// 这些待转写音视频加起来多长（秒），给「全部转写」前说清要转多久；没记时长的不算。
  public let untranscribedSeconds: Double
  /// 其中上次本机转写失败的条数（多半没有中文人声）。「全部转写」默认跳过它们，时长也不算。
  public let untranscribedFailed: Int
  public let favorite: Int
  /// 侧栏「全部」：资料 + 笔记 + 作品（稿件是过程，不算）。`all` 仍只数抓来的资料，
  /// 给 MCP 统计等既有口径用。
  public let total: Int
  /// 自有条数；自有 + 外部 = `total`。
  public let own: Int
  /// 外部条数。
  public let external: Int
  /// 算作自有的本地文件条数（侧栏「自有」下的「本地文件」）。本地文件按下载标记各归
  /// 自有或外部，「来源」里那行是两边合计，放在「自有」下面得用这个数，否则子项加不上。
  public let ownLocalFiles: Int
  /// 归自有的条目按来源分组（含笔记 `note`、作品 `work` 两个合成 host），只含大于 0 的，
  /// 条数降序。侧栏「自有」下的子项由它来，子项加起来等于 `own`（2026-10-12（Syc 定）：「来源」并进归属）。
  public let ownPlatforms: [HistoryNavigationPlatform]
  /// 归外部的条目按来源分组，口径同 `ownPlatforms`；加起来等于 `external`。
  public let externalPlatforms: [HistoryNavigationPlatform]
  /// 每种形式的条数，只含数量大于 0 的，顺序同 `ContentForm.allCases`。
  public let forms: [HistoryNavigationForm]
  /// 用户自己写的笔记条数。默认 0，让既有构造点无需改动。
  public let notes: Int
  /// 已完成的作品数。
  public let works: Int
  /// 回收站里还剩几条。0 时侧边栏可以整条不显示——空回收站没有信息量。
  public let trash: Int
  public let platforms: [HistoryNavigationPlatform]
  /// 可变，好让调用方就地筛掉不想展示的标签。
  ///
  /// 原先 UI 层要过滤标签只能整个重建一遍这个结构体，而 `init` 的每个参数都有
  /// 默认值——漏写一个字段不会报错，只会悄悄变成 0。侧边栏「我的笔记」长期显示
  /// 0 就是这么来的。留一个可变字段，过滤就不再需要重建。
  public var tags: [HistoryNavigationTag]
  /// 已添加的博主总数。计数来自 creators 表，零保存博主也算一位。
  public let creatorCount: Int
  /// 最多 5 位；顺序即 pinned_rank。
  public let pinnedCreators: [CreatorSummary]
  public init(
    all: Int = 0,
    recent: Int = 0,
    unsummarized: Int = 0,
    untidied: Int = 0,
    untranscribed: Int = 0,
    untranscribedSeconds: Double = 0,
    untranscribedFailed: Int = 0,
    favorite: Int = 0,
    total: Int = 0,
    own: Int = 0,
    external: Int = 0,
    ownLocalFiles: Int = 0,
    ownPlatforms: [HistoryNavigationPlatform] = [],
    externalPlatforms: [HistoryNavigationPlatform] = [],
    forms: [HistoryNavigationForm] = [],
    notes: Int = 0,
    works: Int = 0,
    trash: Int = 0,
    platforms: [HistoryNavigationPlatform] = [],
    tags: [HistoryNavigationTag] = [],
    creatorCount: Int = 0,
    pinnedCreators: [CreatorSummary] = []
  ) {
    self.all = all
    self.recent = recent
    self.unsummarized = unsummarized
    self.untidied = untidied
    self.untranscribed = untranscribed
    self.untranscribedSeconds = untranscribedSeconds
    self.untranscribedFailed = untranscribedFailed
    self.favorite = favorite
    self.total = total
    self.own = own
    self.external = external
    self.ownLocalFiles = ownLocalFiles
    self.ownPlatforms = ownPlatforms
    self.externalPlatforms = externalPlatforms
    self.forms = forms
    self.notes = notes
    self.works = works
    self.trash = trash
    self.platforms = platforms
    self.tags = tags
    self.creatorCount = creatorCount
    self.pinnedCreators = pinnedCreators
  }
}

/// One source of truth for platform identity across navigation, filtering and
/// bundled icon lookup. `canonicalHost` is a stable platform key; it is usually
/// a domain, but may represent a family such as Discourse whose installations
/// live on different domains.
public struct HistoryPlatformDescriptor: Sendable, Equatable {
  public let canonicalHost: String
  public let displayName: String
  public let exactHosts: [String]
  public let suffixHosts: [String]
  public let bundledAssetName: String?

  public init(
    canonicalHost: String,
    displayName: String,
    exactHosts: [String],
    suffixHosts: [String] = [],
    bundledAssetName: String? = nil
  ) {
    self.canonicalHost = canonicalHost
    self.displayName = displayName
    self.exactHosts = exactHosts
    self.suffixHosts = suffixHosts
    self.bundledAssetName = bundledAssetName
  }
}

public enum HistoryPlatformRegistry {
  /// Keep aliases, display names and bundled assets together. Adding a source
  /// in multiple switches made the sidebar name, filter and icon drift apart.
  public static let platforms: [HistoryPlatformDescriptor] = [
    .init(canonicalHost: "douyin.com", displayName: "抖音", exactHosts: ["douyin.com", "iesdouyin.com", "v.douyin.com"], bundledAssetName: "douyin"),
    .init(canonicalHost: "mp.weixin.qq.com", displayName: "微信公众号", exactHosts: ["mp.weixin.qq.com", "weixin.qq.com"], bundledAssetName: "wechat"),
    .init(canonicalHost: "github.com", displayName: "GitHub", exactHosts: ["github.com"], bundledAssetName: "github"),
    .init(canonicalHost: "x.com", displayName: "X", exactHosts: ["x.com", "twitter.com"], bundledAssetName: "x.com"),
    .init(canonicalHost: "youtube.com", displayName: "YouTube", exactHosts: ["youtube.com", "youtu.be"], bundledAssetName: "youtube"),
    .init(canonicalHost: "bilibili.com", displayName: "哔哩哔哩", exactHosts: ["bilibili.com", "b23.tv"], bundledAssetName: "bilibili"),
    .init(canonicalHost: "xiaohongshu.com", displayName: "小红书", exactHosts: ["xiaohongshu.com", "rednote.com", "xhslink.com", "xhslink.cn"], bundledAssetName: "xiaohongshu"),
    .init(canonicalHost: "zhihu.com", displayName: "知乎", exactHosts: ["zhihu.com", "zhuanlan.zhihu.com"], bundledAssetName: "zhihu"),
    .init(canonicalHost: "weibo.com", displayName: "微博", exactHosts: ["weibo.com", "weibo.cn"], bundledAssetName: "weibo"),
    .init(canonicalHost: "medium.com", displayName: "Medium", exactHosts: ["medium.com"], bundledAssetName: "medium"),
    .init(canonicalHost: "reddit.com", displayName: "Reddit", exactHosts: ["reddit.com"], bundledAssetName: "reddit"),
    .init(canonicalHost: "toutiao.com", displayName: "今日头条", exactHosts: ["toutiao.com"], bundledAssetName: "toutiao"),
    .init(canonicalHost: "douban.com", displayName: "豆瓣", exactHosts: ["douban.com"], bundledAssetName: "douban"),
    .init(canonicalHost: "juejin.cn", displayName: "掘金", exactHosts: ["juejin.cn"], bundledAssetName: "juejin"),
    .init(canonicalHost: "substack.com", displayName: "Substack", exactHosts: ["substack.com"], suffixHosts: ["substack.com"]),
    .init(canonicalHost: "news.ycombinator.com", displayName: "Hacker News", exactHosts: ["news.ycombinator.com"]),
    .init(canonicalHost: "v2ex.com", displayName: "V2EX", exactHosts: ["v2ex.com"]),
    .init(canonicalHost: "stackoverflow.com", displayName: "Stack Overflow", exactHosts: ["stackoverflow.com"]),
    .init(canonicalHost: "dev.to", displayName: "dev.to", exactHosts: ["dev.to"]),
    .init(canonicalHost: "discourse", displayName: "论坛", exactHosts: ["linux.do", "uscardforum.com"]),
    .init(canonicalHost: "lemmy.world", displayName: "Lemmy", exactHosts: ["lemmy.world"]),
    .init(canonicalHost: "mastodon.social", displayName: "Mastodon", exactHosts: ["mastodon.social"]),
    // 本机来源。host 来自 `linkdigest-local://<source>/…`，不是真实域名。
    .init(canonicalHost: LocalImportSource.voiceMemos.rawValue, displayName: "语音备忘录", exactHosts: [LocalImportSource.voiceMemos.rawValue]),
    .init(canonicalHost: LocalImportSource.files.rawValue, displayName: "文件", exactHosts: [LocalImportSource.files.rawValue]),
    .init(canonicalHost: LocalImportSource.appleNotes.rawValue, displayName: "备忘录", exactHosts: [LocalImportSource.appleNotes.rawValue]),
    // 直播录制：canonical URL 是 `linkdigest-local://douyinlive/…` / `xiaohongshulive`，
    // 给它们正式名字，侧栏才会显示平台名而不是「待分类」。
    // 图标复用抖音、小红书的成套素材：原来没有映射，侧栏和列表退成首字母「D」「X」，
    // 小红书的「X」还和推特撞脸（2026-11-11 Syc 走查）。
    .init(canonicalHost: "douyinlive", displayName: "抖音直播", exactHosts: ["douyinlive"], bundledAssetName: "douyin"),
    .init(canonicalHost: "xiaohongshulive", displayName: "小红书直播", exactHosts: ["xiaohongshulive"], bundledAssetName: "xiaohongshu"),
    .init(canonicalHost: "weblive", displayName: "网页直播", exactHosts: ["weblive"]),
  ]

  /// 直播录制来源的 host（`linkdigest-local://<host>/…`）。
  ///
  /// 它们和「本地文件」一样走本机来源通道，但不是文件：图标、悬停说明都要按平台办，
  /// 不能套「改成「外部」的…」那一类模板。
  public static let liveRecordingHosts: Set<String> = ["douyinlive", "xiaohongshulive", "weblive"]

  public static func isLiveRecordingHost(_ rawHost: String) -> Bool {
    liveRecordingHosts.contains(canonicalHost(for: rawHost))
  }

  public static func descriptor(forHost rawHost: String) -> HistoryPlatformDescriptor? {
    let host = HistoryHostNormalizer.normalized(rawHost)
    guard !host.isEmpty else { return nil }
    if let exact = platforms.first(where: { $0.canonicalHost == host || $0.exactHosts.contains(host) }) { return exact }
    return platforms.first { platform in
      platform.suffixHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }
  }

  public static func canonicalHost(for rawHost: String) -> String {
    let normalized = HistoryHostNormalizer.normalized(rawHost)
    return descriptor(forHost: normalized)?.canonicalHost ?? normalized
  }

  public static func displayName(forHost rawHost: String) -> String? {
    descriptor(forHost: rawHost)?.displayName
  }

  public static func bundledAssetName(forHost rawHost: String) -> String? {
    descriptor(forHost: rawHost)?.bundledAssetName
  }

}

/// 平台是"内容从哪来"的系统维度：侧边栏显示人类可读的中文平台名，
/// 未收录的 host 回退为去 www 的域名本身。
public enum HistoryPlatformDisplay {
  /// 用户自建笔记在侧边栏的归属。
  ///
  /// 笔记的 canonical URL 是 `linkdigest-note:<uuid>`，**没有 `://`**，而 host 是靠
  /// `instr(url, '://')` 从 URL 里切出来的——不特殊处理的话会切出一段乱码，笔记会以
  /// 一个无意义的"域名"落进侧边栏的「待分类」。
  ///
  /// 给它一个稳定的合成 host，既让筛选、计数复用现有那一套（零新增导航代码），也让
  /// 它以「我的笔记」出现在平台列表里。
  public static let noteHost = "note"
  /// 与 `CanonicalURL.noteScheme` 对应的 URL 前缀，SQL 侧靠它识别笔记。
  public static let noteURLPrefix = "linkdigest-note:"

  /// 工作台稿件的合成 host 与 URL 前缀,理由同上。
  public static let draftHost = "draft"
  public static let draftURLPrefix = "linkdigest-draft:"

  /// 成品所在的输出区。
  public static let workHost = "work"

  /// 杂项来源在侧栏网格里的那一格。
  ///
  /// 不是真实域名——它代表「所有不常见来源」的聚合，点它等于同时选中一批
  /// host。用下划线包起来是为了和真实域名区分开：域名不会以下划线开头。
  public static let miscHost = "__misc__"
  public static let workURLPrefix = "linkdigest-work:"

  public static func name(forHost rawHost: String) -> String {
    if rawHost == miscHost { return "待分类" }
    if rawHost == noteHost { return "我的笔记" }
    if rawHost == draftHost { return "工作台稿件" }
    if rawHost == workHost { return "我的作品" }
    let host = HistoryHostNormalizer.normalized(rawHost)
    return HistoryPlatformRegistry.displayName(forHost: host) ?? (host.isEmpty ? rawHost : host)
  }

  /// 界面上显示的短名：侧栏、卡片墙页头、博主分组、无名博主都用这一个。
  /// 原来各处自己翻译，同一个平台出现了「B站」「B 站」「哔哩哔哩」三种写法（2026-10-01 走查）。
  /// `name(forHost:)` 的全名还被当作查找键用，不能直接改。
  public static func shortName(forHost rawHost: String) -> String {
    switch name(forHost: rawHost) {
    case "微信公众号": return "公众号"
    case "待分类": return "其他"
    case let full: return full
    }
  }

  /// 命中品牌映射的算公共平台；其余杂项来源在侧边栏聚合为"待分类"。
  public static func isWellKnown(host rawHost: String) -> Bool {
    let normalized = HistoryHostNormalizer.normalized(rawHost)
    guard !normalized.isEmpty else { return false }
    if [noteHost, draftHost, workHost].contains(normalized) { return true }
    return HistoryPlatformRegistry.descriptor(forHost: normalized) != nil
  }
}

public enum HistoryHostNormalizer {
  public static func normalized(_ rawHost: String) -> String {
    var value = rawHost.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if let slash = value.firstIndex(of: "/") { value = String(value[..<slash]) }
    if let colon = value.firstIndex(of: ":") { value = String(value[..<colon]) }
    for prefix in ["www.", "www2.", "m.", "mobile.", "amp."] where value.hasPrefix(prefix) {
      value.removeFirst(prefix.count)
      break
    }
    return value
  }
}

public struct HistoryListFilter: Sendable, Equatable {
  public let tagNormalizedNames: [String]
  public let hosts: [String]
  public let scope: HistoryListScope
  public let searchText: String
  public let creatorID: CreatorID?
  /// 主列表按**存入时间**排，而不是最后更新时间。
  ///
  /// 找东西时人记得的是「前两天存的」。按更新时间排，一篇上个月存的内容今天总结了
  /// 一下就跳到最上面，和「今天 / 昨天」分组对不上。默认关：导出、知识库同步、MCP
  /// 这些按更新时间增量翻页的调用方不受影响。
  public let ordersBySavedTime: Bool
  /// 浏览（无搜索词）时也带上「我的笔记」。默认关：侧栏的资料区只看抓来的东西。
  /// MCP 按素材类型取素材时打开——快速记录的灵感就存在笔记里，找灵感不该漏掉它们。
  public let includesNotes: Bool
  /// 「待总结」是否也算批量导入的旧档案（备忘录、语音备忘录）。
  /// 界面默认不算（不被几百条旧笔记淹没）；MCP 给创作系统取素材时要算上。
  public let includesArchivesInScopes: Bool
  /// 只看这一种形式（视频、录音……）。nil = 不限。
  public let form: ContentForm?
  /// 排除带「已使用」标签的条目。只给 MCP 的 `unused_only` 兼容用，界面不再有「已使用」。
  public let excludesUsed: Bool
  /// 只在这些条目里查（「按意思搜」先按向量挑出候选，再套用当前筛选）。nil = 不限；空数组 = 一条也不要。
  public let onlyTaskIDs: [TaskID]?
  /// 只看这个合集里的内容，并按合集里的顺序排（不按时间）。nil = 不限。
  public let collectionID: CollectionID?

  public init(
    tagNames: [String] = [],
    hosts: [String] = [],
    scope: HistoryListScope = .all,
    searchText: String = "",
    creatorID: CreatorID? = nil,
    ordersBySavedTime: Bool = false,
    includesNotes: Bool = false,
    includesArchivesInScopes: Bool = false,
    form: ContentForm? = nil,
    excludesUsed: Bool = false,
    onlyTaskIDs: [TaskID]? = nil,
    collectionID: CollectionID? = nil
  ) {
    var seen = Set<String>()
    tagNormalizedNames = tagNames.compactMap { HistoryTagNormalizer.normalized($0)?.normalizedName }
      .filter { seen.insert($0).inserted }
    var seenHosts = Set<String>()
    self.hosts = hosts.map(HistoryPlatformRegistry.canonicalHost)
      .filter { !$0.isEmpty && seenHosts.insert($0).inserted }
    self.scope = scope
    self.searchText = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    self.creatorID = creatorID
    self.ordersBySavedTime = ordersBySavedTime
    self.includesNotes = includesNotes
    self.includesArchivesInScopes = includesArchivesInScopes
    self.form = form
    self.excludesUsed = excludesUsed
    self.onlyTaskIDs = onlyTaskIDs
    self.collectionID = collectionID
  }

  public static let none = HistoryListFilter()

  /// 去掉排序偏好后的纯筛选条件。
  public var ignoringOrder: HistoryListFilter {
    HistoryListFilter(
      tagNames: tagNormalizedNames, hosts: hosts, scope: scope,
      searchText: searchText, creatorID: creatorID, includesNotes: includesNotes,
      includesArchivesInScopes: includesArchivesInScopes, form: form, excludesUsed: excludesUsed,
      onlyTaskIDs: onlyTaskIDs, collectionID: collectionID
    )
  }

  /// 同样的筛选换一种形式（nil = 不限）。列头「显示」菜单按当前侧栏选择数各形式的条数时用。
  public func replacingForm(_ form: ContentForm?) -> HistoryListFilter {
    HistoryListFilter(
      tagNames: tagNormalizedNames, hosts: hosts, scope: scope,
      searchText: searchText, creatorID: creatorID, ordersBySavedTime: ordersBySavedTime, includesNotes: includesNotes,
      includesArchivesInScopes: includesArchivesInScopes, form: form, excludesUsed: excludesUsed,
      onlyTaskIDs: onlyTaskIDs, collectionID: collectionID
    )
  }

  /// 同样的筛选，但不按关键词、只在给定条目里查：「意思相近」用它套用当前的平台、归属等条件。
  public func restricted(to taskIDs: [TaskID]) -> HistoryListFilter {
    HistoryListFilter(
      tagNames: tagNormalizedNames, hosts: hosts, scope: scope,
      searchText: "", creatorID: creatorID, ordersBySavedTime: ordersBySavedTime, includesNotes: includesNotes,
      includesArchivesInScopes: includesArchivesInScopes, form: form, excludesUsed: excludesUsed,
      onlyTaskIDs: taskIDs, collectionID: collectionID
    )
  }
}

public enum HistoryTagNormalizer {
  public static let maximumCharacterCount = 20
  public static let maximumTagsPerTask = 10
  public static let maximumAutomaticTags = 5

  public static func normalized(_ rawValue: String) -> HistoryTag? {
    let display = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      !display.isEmpty,
      display.count <= maximumCharacterCount,
      !display.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      // Reject punctuation-only noise from empty model lines such as "," or "、".
      display.contains(where: { $0.isLetter || $0.isNumber })
    else {
      return nil
    }
    let normalized = display.precomposedStringWithCanonicalMapping.lowercased()
    guard !normalized.isEmpty else { return nil }
    return HistoryTag(name: display, normalizedName: normalized)
  }

  /// Parses the tag model's constrained response. Prefers the first line of
  /// comma-separated labels, then falls back to multi-line / bullet lists and
  /// common Chinese separators so slight format drift does not empty the UI.
  public static func automaticTags(from response: String) -> [HistoryTag] {
    let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    let rawLines = trimmed.split(whereSeparator: \.isNewline).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty }
    let strippedLines = rawLines.map(stripListMarker).filter { !$0.isEmpty }

    // When the whole response is a bullet/numbered list, treat each line as a tag.
    if rawLines.count >= 2, rawLines.allSatisfy(looksLikeListItem) {
      let fromBullets = normalizedTags(strippedLines, limit: maximumAutomaticTags, rejectingInstructionResidue: true)
      if !fromBullets.isEmpty { return fromBullets }
    }

    let firstLine = stripListMarker(rawLines.first ?? trimmed)
    let fromFirstLine = normalizedTags(splitTagCandidates(firstLine), limit: maximumAutomaticTags, rejectingInstructionResidue: true)
    if !fromFirstLine.isEmpty { return fromFirstLine }

    let fromWhole = normalizedTags(splitTagCandidates(trimmed), limit: maximumAutomaticTags, rejectingInstructionResidue: true)
    if !fromWhole.isEmpty { return fromWhole }

    return normalizedTags(strippedLines, limit: maximumAutomaticTags, rejectingInstructionResidue: true)
  }

  /// Platform names that used to be attached as automatic tags. The sidebar
  /// already lists platforms first-class, so navigation hides these legacy
  /// duplicates instead of showing them beside the 平台 section.
  public static let platformSynonymNormalizedNames: Set<String> = Set(
    ["公众号", "X", "GitHub", "抖音"].compactMap { normalized($0)?.normalizedName }
  )

  /// Local, deterministic labels used when the model tag call fails open or
  /// returns nothing parseable. Only attaches strong platform / gate signals
  /// already visible in the summary — never a generic “总结” filler.
  public static func fallbackTags(from summary: String, limit: Int = 3) -> [HistoryTag] {
    guard limit > 0 else { return [] }
    let text = summary
    var raw: [String] = []
    if text.contains("微信") || text.contains("公众号") || text.contains("公众平台") {
      raw.append("微信")
    }
    if text.contains("环境异常") || text.contains("完成验证") || text.contains("验证页面") || text.contains("人机验证") {
      raw.append("需验证")
    }
    if text.range(of: #"GitHub|github\.com"#, options: .regularExpression) != nil {
      raw.append("GitHub")
    }
    if text.contains("知乎") { raw.append("知乎") }
    if text.range(of: #"\bX\b|Twitter|twitter\.com|x\.com"#, options: .regularExpression) != nil {
      raw.append("X")
    }
    if text.contains("YouTube") || text.contains("youtube") { raw.append("YouTube") }
    return normalizedTags(raw, limit: limit)
  }

  public static func normalizedTags(
    _ rawValues: [String],
    limit: Int = maximumTagsPerTask,
    rejectingInstructionResidue: Bool = false
  ) -> [HistoryTag] {
    guard limit > 0 else { return [] }
    var seen = Set<String>()
    var result: [HistoryTag] = []
    for rawValue in rawValues {
      if rejectingInstructionResidue, looksLikeInstructionResidue(rawValue) { continue }
      guard let tag = normalized(rawValue), seen.insert(tag.normalizedName).inserted else { continue }
      result.append(tag)
      if result.count == limit { break }
    }
    return result
  }

  /// 模型把指令原样吐回来的残渣，不是主题词（2026-09-25：库里有「separated by commas.」这种标签，
  /// 300 个标签里 271 个只用过一次）。只挡明显的：句末标点、冒号、指令用词、四个词以上的英文短语。
  static func looksLikeInstructionResidue(_ rawValue: String) -> Bool {
    let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return false }
    if let last = value.last, ".。!！?？:：".contains(last) { return true }
    if value.contains(":") || value.contains("：") { return true }
    let lower = value.lowercased()
    // 只收只会出现在指令里的词；「标签」「摘要」「Output」这类也可能是真实主题（如「译文标签」「Structured Output」）。
    let instructionWords = [
      "separated", "comma", "tag1", "e.g.", "instruction", "reply with",
      "逗号", "分隔", "主题词",
    ]
    if instructionWords.contains(where: { lower.contains($0) }) { return true }
    let asciiWords = value.split(whereSeparator: { $0.isWhitespace }).filter { $0.allSatisfy(\.isASCII) }
    return asciiWords.count >= 4
  }

  private static func splitTagCandidates(_ value: String) -> [String] {
    value
      .replacingOccurrences(of: "、", with: ",")
      .replacingOccurrences(of: "，", with: ",")
      .replacingOccurrences(of: ";", with: ",")
      .replacingOccurrences(of: "；", with: ",")
      .replacingOccurrences(of: "|", with: ",")
      .replacingOccurrences(of: "｜", with: ",")
      .split(separator: ",", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .map { candidate in
        var value = stripListMarker(candidate)
        // Strip wrapping quotes the model sometimes adds: `"标签"` / 「标签」
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
          value = String(value.dropFirst().dropLast())
        }
        if value.hasPrefix("「") && value.hasSuffix("」") {
          value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
      }
  }

  private static func looksLikeListItem(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let expression = try? NSRegularExpression(pattern: #"^([-*•]|\d+[\.、\)])\s+\S"#) else {
      return false
    }
    return expression.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
  }

  private static func stripListMarker(_ value: String) -> String {
    var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let expression = try? NSRegularExpression(pattern: #"^([-*•]|\d+[\.、\)])\s+"#) else {
      return result
    }
    result = expression.stringByReplacingMatches(
      in: result,
      range: NSRange(result.startIndex..., in: result),
      withTemplate: ""
    )
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// 总结末行的标签尾标：跟摘要同一次生成，不再另打一趟请求。
///
/// 模型按提示在最后一行写 `TAGS: a, b`。展示和落库都剥掉这一行，避免标签混进正文。
public enum SummaryTagTrailer {
  public static let marker = "TAGS:"

  public static func split(_ text: String) -> (body: String, tags: [HistoryTag]) {
    let visible = visibleBody(text)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let lastBreak = trimmed.lastIndex(where: \.isNewline) else { return (text, []) }
    let lastLine = trimmed[trimmed.index(after: lastBreak)...]
      .trimmingCharacters(in: .whitespaces)
    guard lastLine.hasPrefix(marker) else { return (text, []) }
    let raw = String(lastLine.dropFirst(marker.count))
    return (visible, HistoryTagNormalizer.automaticTags(from: raw))
  }

  /// 流式过程中，最后一行一旦开始像尾标就先藏起来，避免 `TAGS` 几个字母闪进正文。
  public static func visibleBody(_ text: String) -> String {
    guard let lastBreak = text.lastIndex(where: \.isNewline) else { return text }
    let lastLine = text[text.index(after: lastBreak)...]
      .trimmingCharacters(in: .whitespaces)
    guard !lastLine.isEmpty else { return text }
    let isComplete = lastLine.hasPrefix(marker)
    let isPrefix = marker.hasPrefix(lastLine)
    guard isComplete || isPrefix else { return text }
    return String(text[..<lastBreak]).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
