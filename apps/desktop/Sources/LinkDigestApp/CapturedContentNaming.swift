import Foundation
import LinkDigestCore

/// 列表/详情用的展示名称。只从已有 title/body 派生，不写回存储、不改导出、不调用模型。
enum CapturedContentNaming {
  enum Origin: Equatable {
    case sourceTitle
    case caption
    case fallback
  }

  struct Name: Equatable {
    let text: String
    let origin: Origin
  }

  static func name(
    title: String?,
    body: String?,
    host: String,
    author: String?,
    published: String?
  ) -> Name {
    // 评论区不是标题。小红书没标题时，详情以前把第一条评论当成配文，标题就被藏掉了。
    let sourceBody = HistoryListFinding.withoutCommentSection(body) ?? body ?? ""
    let parsed = MarkdownNoteFrontmatter.parse(sourceBody)
    let platform = platformKind(host)
    let normalizedBody = platform == .x
      ? CapturedSourceBodyPresentation.cleaningDegradedXDOMBody(parsed.body, platform: "x")
      : parsed.body
    let cleaned = cleanedSourceText(normalizedBody, preservesSoleHeading: true)

    if platform == .douyin {
      let dedupedBasis = captionBasisTitle(title, host: host).map(collapsingRepeatedTitleTail)
      let dedupedFirst = firstSubstantialParagraph(in: cleaned).map(collapsingRepeatedTitleTail)
      if let text = acceptedCaption(derivedCaption(from: dedupedBasis))
        ?? acceptedCaption(derivedCaption(from: dedupedFirst))
      {
        return Name(text: text, origin: .caption)
      }
      return fallbackName(host: host, author: author, published: published)
    }

    if platform == .x, let basis = captionBasisTitle(title, host: host),
       titleMatchesBodyStart(basis, cleanedBody: cleaned)
    {
      // 推文没有独立标题，列表标题就是正文开头。列表行有两行位置，按 40 字截会在
      // 半句话甚至半个单词处断掉（"…to know what …"）；放宽到 72 字并在词边界收尾。
      // 抓取端可能已把标题截到 36 字，所以优先从正文重新取，取不到再用标题。
      if let text = acceptedCaption(derivedCaption(from: firstSubstantialParagraph(in: cleaned), limit: xCaptionCharacterLimit))
        ?? acceptedCaption(derivedCaption(from: basis, limit: xCaptionCharacterLimit))
      {
        return Name(text: text, origin: .caption)
      }
    }

    if platform != .douyin, let source = usableSourceTitle(title, host: host) {
      return Name(text: source, origin: .sourceTitle)
    }

    if let text = acceptedCaption(derivedCaption(from: firstSubstantialParagraph(in: cleaned))) {
      return Name(text: text, origin: .caption)
    }
    return fallbackName(host: host, author: author, published: published)
  }

  /// 失效视频没有原标题。列表里多条都叫「该视频已失效」，用地址里的 BV 号分开。
  static func invalidVideoTitle(_ title: String, url: String) -> String {
    let markers = ["该视频已失效", "视频已失效"]
    guard let marker = markers.first(where: { title == $0 || title.hasPrefix($0 + "（") }) else { return title }
    guard let match = url.range(of: #"BV[0-9A-Za-z]{10}"#, options: .regularExpression) else { return title }
    let identifier = String(url[match])
    if title.contains(identifier) { return title }
    return "\(marker)（\(identifier)）"
  }

  /// 从一段正文里取首句当标题（卡片用）。取不到返回 nil。
  static func captionTitle(from text: String?, limit: Int = xCaptionCharacterLimit) -> String? {
    derivedCaption(from: text, limit: limit)
  }

  /// 正文开头第一句（按中英文句末标点或换行切）。
  static func leadingSentence(from text: String) -> String {
    firstSentence(from: text)
  }

  /// 存下来的标题是占位词时，列表不要再按这个原标题补日期。
  static func skipsDateDisambiguation(_ title: String) -> Bool {
    isPlaceholderDisplayTitle(title)
  }

  /// 仅当配文名称就是去图片/合成标题后的全文时，阅读区才藏掉重复标题。
  static func hidesRepeatedHeading(name: Name, body: String) -> Bool {
    guard name.origin == .caption else { return false }
    let cleaned = cleanedSourceText(MarkdownNoteFrontmatter.parse(body).body, preservesSoleHeading: true)
    // 比较时才去掉格式记号。清洗阶段就剥掉的话，「## 摘要」会变成普通的「摘要」，被当成标题。
    let normalizedBody = normalizedWhitespace(present(cleaned))
    guard !normalizedBody.isEmpty else { return false }
    return normalizedBody == normalizedWhitespace(present(name.text))
  }
}

private extension CapturedContentNaming {
  enum PlatformKind {
    case douyin
    case x
    case independent
  }

  static let captionCharacterLimit = 40
  static let xCaptionCharacterLimit = 72

  static func platformKind(_ host: String) -> PlatformKind {
    switch HistoryPlatformRegistry.canonicalHost(for: host) {
    case "douyin.com": return .douyin
    case "x.com": return .x
    default: return .independent
    }
  }

  static func titleDisplayURL(_ host: String) -> String {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    if trimmed.contains("://") { return trimmed }
    return "https://\(trimmed)"
  }

  static func usableSourceTitle(_ title: String?, host: String) -> String? {
    let displayed = CapturedDocumentTitle.display(title, for: titleDisplayURL(host))
    let presented = present(displayed)
    if presented == CapturedDocumentTitle.missing || isPlaceholderDisplayTitle(presented) { return nil }
    return presented
  }

  /// 「抖音图文」「无标题」「无法确定标题」和只有话题标签的串都不是标题。
  static func isPlaceholderDisplayTitle(_ title: String) -> Bool {
    let presented = present(title)
    if presented.isEmpty || presented == CapturedDocumentTitle.missing { return true }
    if CapturedDocumentTitle.isIndeterminate(presented) { return true }
    if ["抖音图文", "抖音视频", "抖音作品"].contains(presented) { return true }
    return isHashtagOnly(presented)
  }

  static func present(_ text: String) -> String {
    HistoryRowProjection.strippingInlineMarkup(text)
  }

  static func acceptedCaption(_ text: String?) -> String? {
    guard let text else { return nil }
    let presented = present(text)
    guard !presented.isEmpty, !isPlaceholderDisplayTitle(presented) else { return nil }
    return presented
  }

  /// 配文基础用去掉无标题/旧 URL 标题后的原句，不走课时名缩短。
  static func captionBasisTitle(_ title: String?, host: String) -> String? {
    guard usableSourceTitle(title, host: host) != nil else { return nil }
    let presented = present(title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    return presented.isEmpty ? nil : presented
  }

  static func derivedCaption(from raw: String?, limit: Int = captionCharacterLimit) -> String? {
    guard var remainder = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !remainder.isEmpty
    else { return nil }
    while !remainder.isEmpty {
      let sentence = firstSentence(from: remainder)
      let stripped = strippingTrailingURLs(strippingTrailingHashtags(strippingTrailingURLs(sentence)))
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !stripped.isEmpty {
        if stripped.count <= limit { return stripped }
        return clippedAtWordBoundary(stripped, limit: limit) + "…"
      }
      if sentence.count >= remainder.count { break }
      remainder = String(remainder.dropFirst(sentence.count))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
  }

  /// 截断点落在英文单词中间时退到前一个空格；中文按字截。退得太多（不到一半）就不退。
  static func clippedAtWordBoundary(_ text: String, limit: Int) -> String {
    let chars = Array(text)
    guard chars.count > limit else { return text }
    let cutsInsideWord = chars[limit - 1].isLetter && chars[limit].isLetter
      && chars[limit - 1].isASCII && chars[limit].isASCII
    var end = limit
    if cutsInsideWord, let space = chars[..<limit].lastIndex(where: { $0.isWhitespace }), space >= limit / 2 {
      end = space
    }
    return String(chars[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func firstSentence(from text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let chars = Array(trimmed)
    var index = 0
    while index < chars.count {
      let character = chars[index]
      if character == "\n" || character == "\r" {
        return String(chars[0..<index]).trimmingCharacters(in: .whitespaces)
      }
      if "。！？".contains(character) {
        return String(chars[0...index]).trimmingCharacters(in: .whitespaces)
      }
      if character == "." || character == "!" || character == "?" {
        if character == ".", isVersionDecimal(in: chars, at: index) {
          index += 1
          continue
        }
        // 「值得先看：1. 项目名」里的「1.」是列表序号，不是句号：
        // 前面是空白或冒号、紧跟一两位数字的点，不在这里断句。
        if character == ".", isListOrdinal(in: chars, at: index) {
          index += 1
          continue
        }
        let nextIsBoundary = index + 1 >= chars.count || chars[index + 1].isWhitespace
        if nextIsBoundary {
          return String(chars[0...index]).trimmingCharacters(in: .whitespaces)
        }
      }
      index += 1
    }
    return trimmed
  }

  static func isListOrdinal(in chars: [Character], at index: Int) -> Bool {
    var start = index
    while start > 0, isASCIIDigit(chars[start - 1]) { start -= 1 }
    let digits = index - start
    guard (1...2).contains(digits) else { return false }
    guard start == 0 || chars[start - 1].isWhitespace || "：:，,（(".contains(chars[start - 1]) else { return false }
    // 序号后面要么没字了、要么是空格加正文。
    return index + 1 >= chars.count || chars[index + 1].isWhitespace
  }

  static func isVersionDecimal(in chars: [Character], at index: Int) -> Bool {
    guard index > 0, index + 1 < chars.count else { return false }
    return isASCIIDigit(chars[index - 1]) && isASCIIDigit(chars[index + 1])
  }

  static func isASCIIDigit(_ character: Character) -> Bool {
    character.isASCII && character.isNumber
  }

  /// 去掉抖音标题里常见的首尾重复短语（如「一人公司项目：Claude 落地方案 Claude 落地方案」）。
  static func collapsingRepeatedTitleTail(_ raw: String) -> String {
    let normalized = normalizedWhitespace(raw)
    guard normalized.count >= 12,
          let regex = try? NSRegularExpression(pattern: #"^(.*?)(.{6,40}?)\s+\2$"#),
          let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
          let prefixRange = Range(match.range(at: 1), in: normalized),
          let phraseRange = Range(match.range(at: 2), in: normalized)
    else { return raw }
    return (String(normalized[prefixRange]) + String(normalized[phraseRange]))
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 尾部的裸链接删掉：推文末尾常挂一条 `https://t.co/…` 短链，原样进标题就成了
  /// 「申请通道 https://t.co/EvGQZY48yG」（2026-10-03 走查）。只删末尾，句中链接留着。
  static func strippingTrailingURLs(_ text: String) -> String {
    text.replacingOccurrences(of: #"(\s*https?://\S+)+\s*$"#, with: "", options: .regularExpression)
  }

  /// 尾部 `#话题` 串删掉；`C#`、`Issue#12` 这种普通 # 含义留下。
  static func strippingTrailingHashtags(_ text: String) -> String {
    var value = text
    while true {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let hash = trimmed.lastIndex(of: "#") else { return trimmed }
      let after = trimmed[trimmed.index(after: hash)...]
      guard !after.isEmpty, !after.contains(where: { $0.isWhitespace || $0 == "#" }) else {
        return trimmed
      }
      if hash > trimmed.startIndex {
        let previous = trimmed[trimmed.index(before: hash)]
        if previous.isASCII && (previous.isLetter || previous.isNumber) {
          return trimmed
        }
      }
      value = String(trimmed[..<hash])
    }
  }

  static func titleMatchesBodyStart(_ title: String, cleanedBody: String) -> Bool {
    let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let bodyText = cleanedBody.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !titleText.isEmpty, !bodyText.isEmpty else { return false }
    if bodyText.hasPrefix(titleText) { return true }
    // 列表只拿到正文前 240 个字符。X 有的接口把整条推文当标题，标题比这段还长——
    // 此时是「正文片段是标题的开头」，同样说明标题就是正文，应改取首句。
    let flatTitle = normalizedWhitespace(titleText)
    let flatBody = normalizedWhitespace(bodyText)
    if flatBody.count >= 24, flatTitle.hasPrefix(flatBody) { return true }
    if flatBody.hasPrefix(flatTitle) { return true }
    if titleText.hasSuffix("…") {
      let stem = String(titleText.dropLast())
      if !stem.isEmpty, bodyText.hasPrefix(stem) { return true }
    }
    if titleText.hasSuffix("...") {
      let stem = String(titleText.dropLast(3))
      if !stem.isEmpty, bodyText.hasPrefix(stem) { return true }
    }
    return false
  }

  static func cleanedSourceText(_ markdown: String, preservesSoleHeading: Bool) -> String {
    let withoutImages = strippingMarkdownImages(from: markdown)
    // 不在这里剥格式。整篇剥掉以后，「## 摘要」不再是标题行，无标题条目会把小节名当成标题；
    // `***` / `___` 分隔线也会被削成单个记号。展示用的那一次清理由 acceptedCaption 做。
    return strippingLeadingATXHeading(from: withoutImages, preservesSoleHeading: preservesSoleHeading)
  }

  static func strippingMarkdownImages(from markdown: String) -> String {
    var text = markdown
    while let start = text.range(of: "![") {
      guard let altEnd = text.range(of: "](", range: start.upperBound..<text.endIndex),
            let close = text[altEnd.upperBound...].firstIndex(of: ")")
      else { break }
      text.removeSubrange(start.lowerBound...close)
    }
    return text
  }

  static func strippingLeadingATXHeading(from markdown: String, preservesSoleHeading: Bool) -> String {
    var lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    var removedHeading: String?
    if let headingIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
      let headingLine = lines[headingIndex].trimmingCharacters(in: .whitespaces)
      if let heading = atxHeadingText(headingLine) {
        removedHeading = heading
        lines.remove(at: headingIndex)
        while headingIndex < lines.count,
              lines[headingIndex].trimmingCharacters(in: .whitespaces).isEmpty
        {
          lines.remove(at: headingIndex)
        }
      }
    }
    let body = lines.joined(separator: "\n")
    if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return preservesSoleHeading ? (removedHeading ?? "") : ""
    }
    return body
  }

  /// `# 标题` 才是 heading；`#话题` 没有空格，不是标题。
  static func atxHeadingText(_ line: String) -> String? {
    let hashes = line.prefix(while: { $0 == "#" })
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = line.dropFirst(hashes.count)
    guard rest.first == " " || rest.first == "\t" else { return nil }
    let text = rest.trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
  }

  static func firstSubstantialParagraph(in markdown: String) -> String? {
    var inFence = false
    var current: [String] = []
    var paragraphs: [String] = []

    func flush() {
      let block = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      current.removeAll(keepingCapacity: true)
      if !block.isEmpty { paragraphs.append(block) }
    }

    for rawLine in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = String(rawLine)
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        inFence.toggle()
        continue
      }
      if inFence { continue }
      if trimmed.isEmpty {
        flush()
        continue
      }
      if isSkippableLine(trimmed) { continue }
      current.append(line)
    }
    flush()
    return paragraphs.first
  }

  static func isSkippableLine(_ trimmed: String) -> Bool {
    if atxHeadingText(trimmed) != nil { return true }
    if trimmed == "---" || trimmed == "***" || trimmed == "___" { return true }
    if isMarkdownImageLine(trimmed) { return true }
    if isBareURL(trimmed) { return true }
    if isHashtagOnly(trimmed) { return true }
    return false
  }

  static func isHashtagOnly(_ text: String) -> Bool {
    strippingTrailingHashtags(text)
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .isEmpty
  }

  static func isMarkdownImageLine(_ line: String) -> Bool {
    line.hasPrefix("![") && line.contains("](")
  }

  static func isBareURL(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
    guard trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") else { return false }
    return !trimmed.contains(where: \.isWhitespace)
  }

  static func fallbackName(host: String, author: String?, published: String?) -> Name {
    let owner = HistoryAuthorDisplay.text(author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let platform = HistoryPlatformDisplay.name(forHost: host)
    let who = owner.isEmpty ? platform : owner
    var inside: [String] = []
    if !who.isEmpty { inside.append(who) }
    if let published, let date = HistoryPublishedTimestampFormatter.stableDayLabel(published) {
      inside.append(date)
    }
    let text = inside.isEmpty ? "无标题" : "无标题（\(inside.joined(separator: " · "))）"
    return Name(text: text, origin: .fallback)
  }

  static func normalizedWhitespace(_ text: String) -> String {
    text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
