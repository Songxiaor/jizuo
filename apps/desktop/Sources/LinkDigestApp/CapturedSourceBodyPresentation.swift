import Foundation
import LinkDigestCore

enum CapturedSourceBodyPresentation {
  /// 字幕段读起来像一面墙：几千字连成几段、中文之间夹着拼接留下的空格
  /// （YouTube 字幕，2026-10-03 Syc 走查「一点阅读感都没有」）。只在显示时整理，
  /// 存下的原文不动，已存的旧条目也一起变好：
  /// - 「## 字幕」下面的长段落在句末拆开，一段一百来字；
  /// - 汉字、中文标点之间的空格去掉。
  /// 整段只是一个「返回列表」导航链接（arena.ai 正文开头的「Back to All Articles」）：
  /// 不是正文，显示时去掉（2026-10-03 走查）。已存的旧条目也一起干净。
  static func strippingBackNavigationLinks(_ markdown: String) -> String {
    let pattern = #"^\[(?:←\s*)?(?:[Bb]ack to\b[^\]]{0,40}|返回[^\]]{0,12})\]\([^)]*\)$"#
    let blocks = markdown.components(separatedBy: "\n\n").filter { block in
      let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.range(of: pattern, options: .regularExpression) == nil
    }
    return blocks.joined(separator: "\n\n")
  }

  /// 引用式链接（`[文字][名字]`，文末 `[名字]: 网址`）在显示时改写成行内链接，定义行藏掉。
  ///
  /// 正文是分段交给渲染器的，文末的定义和用它的段落不在一起，原来原样露出
  /// 「[The Elm Architecture][elm]」和一串「[elm]: https://…」（2026-10-04 走查 GitHub README；
  /// 本地导入的 .md 也常这么写）。只认文中确有定义的名字；代码块和行内代码不动。
  static func inliningReferenceLinks(_ markdown: String) -> String {
    guard markdown.contains("]:") else { return markdown }
    let definitionPattern = #"^ {0,3}\[([^\]]+)\]:\s*<?(\S+?)>?(?:\s+(?:"[^"]*"|'[^']*'|\([^)]*\)))?\s*$"#
    guard let definitionRegex = try? NSRegularExpression(pattern: definitionPattern) else { return markdown }
    let lines = markdown.components(separatedBy: "\n")
    var definitions: [String: String] = [:]
    var definitionLines = Set<Int>()
    var fenced = Array(repeating: false, count: lines.count)
    var inFence = false
    for (index, line) in lines.enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        inFence.toggle()
        fenced[index] = true
        continue
      }
      fenced[index] = inFence
      guard !inFence else { continue }
      let range = NSRange(line.startIndex..., in: line)
      guard let match = definitionRegex.firstMatch(in: line, range: range),
            let key = Range(match.range(at: 1), in: line),
            let url = Range(match.range(at: 2), in: line) else { continue }
      // 同名定义以第一条为准（CommonMark 的规矩）。
      let name = line[key].lowercased()
      if definitions[name] == nil { definitions[name] = String(line[url]) }
      definitionLines.insert(index)
    }
    guard !definitions.isEmpty,
          let usage = try? NSRegularExpression(pattern: #"(!?)\[([^\]]+)\]\[([^\]]*)\]"#) else { return markdown }
    // 链接文字可能折行（「[The Elm\nArchitecture][elm]」），所以按代码块之间的整片文字改写，不逐行。
    func rewrite(_ text: String) -> String {
      let pieces = text.components(separatedBy: "`")
      // 行内代码里的方括号不动：按反引号切开，只改单数段以外的部分。
      return pieces.enumerated().map { position, piece -> String in
        guard position.isMultiple(of: 2), piece.contains("][") else { return piece }
        let nsPiece = piece as NSString
        var result = ""
        var cursor = 0
        for match in usage.matches(in: piece, range: NSRange(location: 0, length: nsPiece.length)) {
          let text = nsPiece.substring(with: match.range(at: 2))
          let label = nsPiece.substring(with: match.range(at: 3))
          let key = (label.isEmpty ? text : label)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .lowercased()
          guard let url = definitions[key] else { continue }
          result += nsPiece.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
          result += "\(nsPiece.substring(with: match.range(at: 1)))[\(text)](\(url))"
          cursor = match.range.location + match.range.length
        }
        return result + nsPiece.substring(from: cursor)
      }.joined(separator: "`")
    }
    var output: [String] = []
    var prose: [String] = []
    func flushProse() {
      if !prose.isEmpty { output.append(rewrite(prose.joined(separator: "\n"))) }
      prose = []
    }
    for (index, line) in lines.enumerated() {
      if definitionLines.contains(index) { continue }
      if fenced[index] {
        flushProse()
        output.append(line)
      } else {
        prose.append(line)
      }
    }
    flushProse()
    return output.joined(separator: "\n")
  }

  static func readableTranscriptSections(_ markdown: String) -> String {
    var output: [String] = []
    var inTranscript = false
    for block in markdown.components(separatedBy: "\n\n") {
      let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix("#") {
        let heading = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        inTranscript = heading == "字幕" || heading.hasPrefix("字幕（")
        output.append(block)
        continue
      }
      guard inTranscript, !trimmed.isEmpty, !trimmed.hasPrefix("```"), !trimmed.hasPrefix("!["), !trimmed.hasPrefix("- ") else {
        output.append(block)
        continue
      }
      output.append(contentsOf: splitAtSentenceEnds(removingCJKSpaces(trimmed)))
    }
    return output.joined(separator: "\n\n")
  }

  private static func isCJK(_ character: Character) -> Bool {
    character.unicodeScalars.allSatisfy { scalar in
      (0x4E00...0x9FFF).contains(scalar.value) || (0x3000...0x303F).contains(scalar.value)
        || (0xFF00...0xFFEF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        || "“”‘’…—".unicodeScalars.contains(scalar)
    }
  }

  static func removingCJKSpaces(_ text: String) -> String {
    let characters = Array(text)
    var result = ""
    for index in characters.indices {
      let character = characters[index]
      if character == " " || character == "\u{3000}" {
        let previous = result.last
        let next = characters[(index + 1)...].first { $0 != " " && $0 != "\u{3000}" }
        if let previous, let next, isCJK(previous), isCJK(next) { continue }
        if let previous, previous == " " { continue }
      }
      result.append(character)
    }
    return result
  }

  /// 长段在句末拆开。中文按字数，西文按字符数放宽一倍，免得一句英文被拆得太碎。
  static func splitAtSentenceEnds(_ paragraph: String, target: Int = 110) -> [String] {
    let isMostlyCJK = paragraph.filter(isCJK).count * 2 > paragraph.count
    let limit = isMostlyCJK ? target : target * 3
    guard paragraph.count > Int(Double(limit) * 1.5) else { return [paragraph] }
    let enders: Set<Character> = ["。", "！", "？", "!", "?", "；", "…"]
    var pieces: [String] = []
    var current = ""
    var characters = Array(paragraph)[...]
    while let character = characters.popFirst() {
      current.append(character)
      let atSentenceEnd = enders.contains(character) || (character == "." && characters.first == " ")
      guard atSentenceEnd, current.count >= limit else { continue }
      // 句末若紧跟右引号、右括号，一起留在这一段。
      while let next = characters.first, "”’」』）)".contains(next) { current.append(next); characters.removeFirst() }
      pieces.append(current.trimmingCharacters(in: .whitespaces))
      current = ""
    }
    let rest = current.trimmingCharacters(in: .whitespaces)
    if !rest.isEmpty {
      if rest.count < limit / 3, let last = pieces.popLast() { pieces.append(last + (isMostlyCJK ? "" : " ") + rest) }
      else { pieces.append(rest) }
    }
    return pieces
  }

  /// 清洗历史遗留或降级 DOM 抓入的 X 帖子头尾界面杂项（开头孤立的「昵称 + @handle」及末尾
  /// 「时间 · 浏览 · 查看引用 · 回复 @handle」），避免未重抓的旧快照把页面控件印成正文。
  static func cleaningDegradedXDOMBody(_ markdown: String, platform: String) -> String {
    guard platform == "x" else { return markdown }
    let commentHeadingRange = markdown.range(
      of: #"\n## 评论(?:与回复)?（[^\n]*）"#,
      options: .regularExpression
    )
    let articlePart = commentHeadingRange.map { String(markdown[..<$0.lowerBound]) } ?? markdown
    let commentTail = commentHeadingRange.map { String(markdown[$0.lowerBound...]) } ?? ""

    var lines = articlePart.components(separatedBy: "\n")

    // 1. 剥离顶部的「昵称 \n+ @handle」两行作者头（仅当第二条非空行是纯 @handle 时才动）。
    var nonEmptyIndices: [Int] = []
    for (idx, line) in lines.enumerated() {
      if !line.trimmingCharacters(in: .whitespaces).isEmpty {
        nonEmptyIndices.append(idx)
        if nonEmptyIndices.count == 3 { break }
      }
    }
    if nonEmptyIndices.count >= 3 {
      let first = lines[nonEmptyIndices[0]].trimmingCharacters(in: .whitespaces)
      let second = lines[nonEmptyIndices[1]].trimmingCharacters(in: .whitespaces)
      let isHandle = second.range(of: #"^@[A-Za-z0-9_]{1,15}$"#, options: .regularExpression) != nil
      let isShortDisplayName = (1...40).contains(first.count)
        && !first.hasPrefix("#")
        && !first.hasPrefix("![")
        && !first.hasPrefix("<!--")
        && !first.contains("。") && !first.contains("！") && !first.contains("？")
      if isHandle && isShortDisplayName {
        lines.removeSubrange(0...nonEmptyIndices[1])
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
          lines.removeFirst()
        }
      }
    }

    // 2. 剥离底部的页面时间、浏览数、查看引用、回复框占位文字。
    func isXFooterNoiseLine(_ trimmed: String) -> Bool {
      if ["浏览", "查看引用", "查看帖子分析", "翻译帖子", "显示原文"].contains(trimmed) {
        return true
      }
      if trimmed.range(of: #"^回复\s+@[A-Za-z0-9_]{1,15}\s*$"#, options: .regularExpression) != nil {
        return true
      }
      if trimmed.range(
        of: #"^(?:(?:上午|下午|凌晨|中午|晚上)\s*)?\d{1,2}:\d{2}\s*[·•]\s*\d{4}年\d{1,2}月\d{1,2}日[·•]?\s*$"#,
        options: .regularExpression
      ) != nil {
        return true
      }
      if trimmed.range(
        of: #"^[\d.,]+\s*[万亿KkMm]?(?:\s*(?:次)?(?:浏览|Views?))?$"#,
        options: [.regularExpression, .caseInsensitive]
      ) != nil {
        return true
      }
      return false
    }

    var strippedFooterAction = false
    while let lastIdx = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
      let candidate = lines[lastIdx].trimmingCharacters(in: .whitespaces)
      // 纯数字行（「1.8万」「1,226」）只有在确实已经剥到页脚控件后才跟着剥，避免误删正文结尾数字。
      let isBareNumber = candidate.range(of: #"^[\d.,]+\s*[万亿KkMm]?$"#, options: .regularExpression) != nil
      if isBareNumber && !strippedFooterAction { break }
      guard isXFooterNoiseLine(candidate) else { break }
      if !isBareNumber { strippedFooterAction = true }
      lines.removeSubrange(lastIdx..<lines.count)
    }

    let cleanedArticle = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanedArticle.isEmpty else { return markdown }
    return commentTail.isEmpty ? cleanedArticle : cleanedArticle + commentTail
  }

  /// 小红书 / 抖音多图图文笔记：配文后紧跟 2 张以上连续配图、且文中没有穿插图时，
  /// 把图集提到配文上方（对齐图文笔记「先看图集画廊、再读配文」的阅读直觉）；
  /// 单图、视频作品、X 推文与公众号穿插配图保持原位不动。
  static func hoistingSocialNoteGallery(
    _ markdown: String,
    platform: String,
    hasVideo: Bool = false
  ) -> String {
    guard !hasVideo, ["xiaohongshu", "douyin"].contains(platform) else { return markdown }
    let commentRange = markdown.range(
      of: #"\n## 评论(?:与回复)?（[^\n]*）"#,
      options: .regularExpression
    )
    let mainPart = commentRange.map { String(markdown[..<$0.lowerBound]) } ?? markdown
    let commentTail = commentRange.map { String(markdown[$0.lowerBound...]) } ?? ""

    let lines = mainPart.components(separatedBy: "\n")
    var trailingImages: [String] = []
    var cursor = lines.count - 1
    while cursor >= 0 {
      let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty {
        cursor -= 1
        continue
      }
      if isImageOnlyLine(trimmed) {
        trailingImages.insert(trimmed, at: 0)
        cursor -= 1
        continue
      }
      break
    }
    guard trailingImages.count >= 2, cursor >= 0 else { return markdown }
    let prosePart = lines[0...cursor].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prosePart.isEmpty else { return markdown }
    // 若前面正文中已穿插了图片，说明作者按段落排了图，绝不打乱。
    let hasEarlierImage = lines[0...cursor].contains { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      return !trimmed.isEmpty && (isImageOnlyLine(trimmed) || trimmed.contains("!["))
    }
    guard !hasEarlierImage else { return markdown }

    let gallery = trailingImages.joined(separator: "\n\n")
    let reordered = "\(gallery)\n\n\(prosePart)"
    return commentTail.isEmpty ? reordered : reordered + commentTail
  }

  private static let keycapMarkers: [String] = [
    "1️⃣", "2️⃣", "3️⃣", "4️⃣", "5️⃣", "6️⃣", "7️⃣", "8️⃣", "9️⃣", "0️⃣", "🔟",
    "1⃣", "2⃣", "3⃣", "4⃣", "5⃣", "6⃣", "7⃣", "8⃣", "9⃣", "0⃣",
  ]
  private static let circledMarkers: [String] = [
    "①", "②", "③", "④", "⑤", "⑥", "⑦", "⑧", "⑨", "⑩", "⑪", "⑫",
  ]

  /// 将挤在同一行里的多个圈号 / 按键数字 / 菱形要点（如抖音「重点分析四个指标① 权益乘数…② 有息…」
  /// 或 B 站「◆模型提供：… ◆模型改造：…」）拆成独立行，供后续列表/要点排版识别。
  static func splittingInlineEnumerations(_ markdown: String) -> String {
    var fence: String?
    var output: [String] = []
    let markerGroups: [[String]] = [circledMarkers, keycapMarkers, ["◆"]]

    func splitLine(_ line: String, markers: [String]) -> String {
      var hitCount = 0
      var search = line[...]
      while !search.isEmpty {
        if let matched = markers.first(where: { search.hasPrefix($0) }) {
          hitCount += 1
          search = search.dropFirst(matched.count)
        } else {
          search = search.dropFirst()
        }
      }
      guard hitCount >= 2 else { return line }
      var built = ""
      var cursor = line[...]
      while !cursor.isEmpty {
        if let matched = markers.first(where: { cursor.hasPrefix($0) }) {
          let trimmedBuilt = built.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
          if !trimmedBuilt.isEmpty && !trimmedBuilt.hasSuffix("\n") {
            built = trimmedBuilt + "\n"
          }
          built += matched
          cursor = cursor.dropFirst(matched.count)
        } else if let ch = cursor.first {
          built.append(ch)
          cursor = cursor.dropFirst()
        }
      }
      return built
    }

    for line in markdown.components(separatedBy: "\n") {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if let active = fence {
        output.append(line)
        if trimmed.hasPrefix(active) { fence = nil }
        continue
      }
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        fence = String(trimmed.prefix(while: { $0 == trimmed.first }))
        output.append(line)
        continue
      }
      var expanded = line
      for group in markerGroups {
        expanded = expanded
          .components(separatedBy: "\n")
          .map { splitLine($0, markers: group) }
          .joined(separator: "\n")
      }
      output.append(expanded)
    }
    return output.joined(separator: "\n")
  }

  /// Social captions use author-entered line breaks, not prose line wrapping.
  /// Mark those lines as Markdown hard breaks; fenced code remains byte-for-byte intact.
  static func preservingCaptionParagraphs(_ markdown: String, platform: String) -> String {
    // 推文（2026-10-01 加入）：作者按行写的要点，Markdown 会把单换行并成一段。
    let keepsLineBreaks = ["xiaohongshu", "douyin", "bilibili", "x"].contains(platform)
    let prepared = keepsLineBreaks ? splittingInlineEnumerations(markdown) : markdown
    let rawLines = prepared.components(separatedBy: "\n")
    var fence: String?
    var result: [String] = []
    for (lineIndex, line) in rawLines.enumerated() {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if let active = fence {
        result.append(line)
        if trimmed.hasPrefix(active) { fence = nil }
        continue
      }
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        fence = String(trimmed.prefix(while: { $0 == trimmed.first }))
        result.append(line)
        continue
      }
      // 「• 两阶段过滤」「◆模型提供」这类用符号写的要点不是 Markdown 列表，几行会被并成一段、
      // 符号夹在句子中间（2026-10-01 走查）。转成真正的列表项，每条一行。
      if let item = Self.symbolBulletItem(trimmed) {
        if keepsLineBreaks, !(result.last.map(Self.isMarkdownListLine) ?? false) {
          Self.closeParagraph(&result)
        }
        result.append("- " + item)
        continue
      }
      guard keepsLineBreaks, !trimmed.isEmpty else {
        result.append(line)
        continue
      }
      // 社交平台配文的排法（2026-10-03 Syc：「一整堵墙，没有任何阅读观感」）。
      let previousIsListItem = result.last.map(Self.isMarkdownListLine) ?? false
      if Self.isSeparatorLine(trimmed) {
        Self.closeParagraph(&result)
        result.append(contentsOf: ["---", ""])
        continue
      }
      // 「1️⃣ …」「① …」一级大点：前头必起新段，序号后补齐空格，不与上一行冒号粘连。
      if let major = Self.majorPointLine(trimmed) {
        Self.closeParagraph(&result)
        result.append(contentsOf: [major, ""])
        continue
      }
      if let item = Self.numberedCaptionItem(trimmed) {
        if !previousIsListItem { Self.closeParagraph(&result) }
        result.append(item)
        continue
      }
      // 连续两条以上「XXX传送门：网址」「XXX地址：网址」聚合成整齐的无序列表，避免长短不一导致段距忽大忽小。
      if Self.isPortalLinkLine(trimmed) {
        let prevIsPortal = lineIndex > 0 && Self.isPortalLinkLine(rawLines[lineIndex - 1].trimmingCharacters(in: .whitespaces))
        let nextIsPortal = lineIndex + 1 < rawLines.count && Self.isPortalLinkLine(rawLines[lineIndex + 1].trimmingCharacters(in: .whitespaces))
        if prevIsPortal || nextIsPortal {
          if !previousIsListItem { Self.closeParagraph(&result) }
          result.append("- " + trimmed)
          continue
        }
      }
      // 末尾纯多话题标签行（「#声湃 #Claude #Anthropic」）：独立成尾段，不黏在正文最后一句后面。
      if Self.isMultiHashtagTailLine(trimmed) {
        Self.closeParagraph(&result)
        result.append(contentsOf: [trimmed, ""])
        continue
      }
      if previousIsListItem { result.append("") }
      if Self.endsThought(trimmed) {
        result.append(contentsOf: [trimmed, ""])
      } else {
        result.append(trimmed + "  ")
      }
    }
    while result.last?.isEmpty == true { result.removeLast() }
    return result.joined(separator: "\n")
  }

  /// 正文第一行就是页面上方的标题时去掉这一行（连同后面的空行）。
  ///
  /// 推文的标题取自配文首句。有视频时标题必须留着（视频把正文挤到一屏外），
  /// 于是视频下面的配文又从同一句开始，一屏里出现两遍（2026-10-03 走查）。
  /// 只认「整行就是标题」，标题只是首行的前半句时不动。
  static func strippingLeadingLine(_ markdown: String, equalTo title: String) -> String {
    let target = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !target.isEmpty else { return markdown }
    var lines = markdown.components(separatedBy: "\n")
    guard let index = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
          lines[index].trimmingCharacters(in: .whitespaces) == target,
          // 后面还得有别的字，不然整段配文就只剩空白。
          lines[(index + 1)...].contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
    else { return markdown }
    lines.removeSubrange(0...index)
    while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
    return lines.joined(separator: "\n")
  }

  /// 上一行还开着（硬换行连着）就收掉尾巴上的两个空格，再空一行起新段。
  private static func closeParagraph(_ result: inout [String]) {
    guard let last = result.last, !last.isEmpty else { return }
    if last.hasSuffix("  ") { result[result.count - 1] = String(last.dropLast(2)) }
    result.append("")
  }

  private static func isMarkdownListLine(_ line: String) -> Bool {
    line.hasPrefix("- ") || line.range(of: #"^\d{1,2}\. "#, options: .regularExpression) != nil
  }

  /// 「————」「-----」「＝＝＝」这类只用来隔开上下文的行。
  static func isSeparatorLine(_ trimmed: String) -> Bool {
    trimmed.count >= 3 && trimmed.allSatisfy { "—–-─━_＿=＝~～*＊·".contains($0) }
  }

  /// 「1.帮我…」「2、梳理…」「3）配上…」→「1. 帮我…」。只认 1–2 位序号。
  static func numberedCaptionItem(_ trimmed: String) -> String? {
    guard let match = trimmed.wholeMatch(of: /^(\d{1,2})[.、)）．]\s*(.+)$/) else { return nil }
    let rest = String(match.2)
    // 「3.5 倍速」「2.0 版本」是小数，不是序号。
    if trimmed.dropFirst(match.1.count).first == ".", rest.first?.isNumber == true { return nil }
    return "\(match.1). \(rest)"
  }

  /// 这一行是不是一句完整的话：句末标点，或者长到会自己折行。
  static func endsThought(_ trimmed: String) -> Bool {
    if let last = trimmed.last, "。！？!?…；;」』”\"）)~～".contains(last) { return true }
    return trimmed.count >= 28
  }

  private static let bulletSymbols: [Character] = ["•", "·", "●", "▪", "◦", "‧", "・", "◆", "◇", "▸", "▹"]

  /// 「1️⃣X书签…」→「1️⃣ X书签…」，「①权益乘数…」→「① 权益乘数…」。
  static func majorPointLine(_ trimmedLine: String) -> String? {
    for marker in keycapMarkers + circledMarkers where trimmedLine.hasPrefix(marker) {
      let rest = trimmedLine.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
      guard !rest.isEmpty else { return nil }
      return "\(marker) \(rest)"
    }
    return nil
  }

  /// 「Yichen Content Archive传送门：[github.com/…](…)」这类带冒号与链接的资源导航行。
  static func isPortalLinkLine(_ trimmedLine: String) -> Bool {
    guard !trimmedLine.isEmpty, trimmedLine.count <= 220,
          !trimmedLine.hasPrefix("- "), !trimmedLine.hasPrefix("* "),
          !trimmedLine.hasPrefix("#"), !trimmedLine.hasPrefix("![")
    else { return false }
    let hasLabelColon = trimmedLine.range(
      of: #"^[^：:\n]{2,48}[：:]\s*\S+"#,
      options: .regularExpression
    ) != nil
    guard hasLabelColon else { return false }
    return trimmedLine.contains("](")
      || trimmedLine.contains("http://")
      || trimmedLine.contains("https://")
      || trimmedLine.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}/\S*"#, options: .regularExpression) != nil
  }

  /// 整行由两个及以上 `#话题` 标签组成（如小红书/抖音结尾的 `#声湃 #Claude #AI工具`）。
  static func isMultiHashtagTailLine(_ trimmedLine: String) -> Bool {
    let tokens = trimmedLine.split(whereSeparator: \.isWhitespace)
    guard tokens.count >= 2 else { return false }
    return tokens.allSatisfy { token in
      token.hasPrefix("#") && token.count >= 2 && token.dropFirst().first != "#"
    }
  }

  /// 以要点符号开头、后面跟着文字的行，返回去掉符号的文字。
  static func symbolBulletItem(_ trimmedLine: String) -> String? {
    guard let first = trimmedLine.first, bulletSymbols.contains(first) else { return nil }
    let rest = trimmedLine.dropFirst().trimmingCharacters(in: .whitespaces)
    // 「·」也用作间隔号（「张三 · 李四」），但那种不会出现在行首；行首只有一个符号、
    // 后面没字的（分隔线）不算。
    return rest.isEmpty ? nil : rest
  }

  /// 阅读卡如何处理「正文开头又把标题印一遍」。
  enum EchoedOpeningStyle: Equatable {
    /// 非抖音：剥掉与标题相同的首行（标题或普通段落）以及紧随的日期/时长行。
    case stripMatchingOpening
    /// 抖音：只去掉合成的 ATX 标题 `# 同名标题`。与标题相同的真实配文首段和 hashtags 必须留下。
    case stripSyntheticTitleHeadingOnly
  }

  static func isRedundantDouyinBody(
    platform: String?,
    title: String,
    markdown: String
  ) -> Bool {
    guard platform == "douyin" else { return false }
    let titleKey = canonicalText(title)
    var remainder = canonicalText(MarkdownNoteFrontmatter.parse(markdown).body)
    guard !titleKey.isEmpty, !remainder.isEmpty else { return false }
    while remainder.hasPrefix(titleKey) {
      remainder.removeFirst(titleKey.count)
    }
    return remainder.isEmpty
  }

  /// 详情顶上已经有标题时，正文里再印一遍同名标题（外加一行日期/时长）就是重复。
  ///
  /// `style` 必须由调用方按平台传入：非抖音保持原去重；抖音不得删真实配文。
  static func strippingEchoedOpening(
    title: String,
    from markdown: String,
    style: EchoedOpeningStyle = .stripMatchingOpening
  ) -> String {
    switch style {
    case .stripMatchingOpening:
      return strippingMatchingOpening(title: title, from: markdown)
    case .stripSyntheticTitleHeadingOnly:
      return strippingSyntheticTitleHeadingOnly(title: title, from: markdown)
    }
  }

  /// 只剥「和标题同一句话」的开头，以及紧随其后、看起来像稿件信息行的短句。
  /// 正文里真正的第一节不要动。
  private static func strippingMatchingOpening(title: String, from markdown: String) -> String {
    let titleKey = canonicalText(title)
    guard !titleKey.isEmpty else { return markdown }
    var lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    guard let headingIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
      return markdown
    }
    let headingLine = lines[headingIndex].trimmingCharacters(in: .whitespaces)
    let headingText = headingLine.hasPrefix("#")
      ? headingLine.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
      : headingLine
    guard canonicalText(headingText) == titleKey else { return markdown }
    lines.remove(at: headingIndex)
    if let bylineIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
       isEchoedByline(lines[bylineIndex].trimmingCharacters(in: .whitespaces)) {
      lines.remove(at: bylineIndex)
    }
    while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      lines.removeFirst()
    }
    let stripped = lines.joined(separator: "\n")
    guard !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return markdown }
    return stripped
  }

  /// 只认 `# 标题` / `## 标题` 这种带空格的 ATX 行，避免把 `#话题` 当成标题删掉。
  /// 标题前面可以先有封面图：X 长文是「封面图 → # 标题 → 正文」，原来只看第一行，
  /// 碰到图就放弃，页面顶上的大标题在正文里又印了一遍（2026-10-04 走查）。图留着。
  private static func strippingSyntheticTitleHeadingOnly(title: String, from markdown: String) -> String {
    let titleKey = canonicalText(title)
    guard !titleKey.isEmpty else { return markdown }
    var lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    guard let headingIndex = lines.firstIndex(where: {
      let trimmed = $0.trimmingCharacters(in: .whitespaces)
      return !trimmed.isEmpty && !isImageOnlyLine(trimmed)
    }) else {
      return markdown
    }
    let headingLine = lines[headingIndex].trimmingCharacters(in: .whitespaces)
    guard let headingText = atxHeadingText(headingLine),
          matchesTitleIgnoringSiteSuffix(headingText, title: title)
    else { return markdown }
    lines.remove(at: headingIndex)
    while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      lines.removeFirst()
    }
    let body = lines.joined(separator: "\n")
    return body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? headingText : body
  }

  private static func matchesTitleIgnoringSiteSuffix(_ heading: String, title: String) -> Bool {
    let left = canonicalText(strippingPlatformTitleSuffix(heading))
    let right = canonicalText(strippingPlatformTitleSuffix(title))
    guard !left.isEmpty, !right.isEmpty else { return false }
    return left == right
  }

  private static func strippingPlatformTitleSuffix(_ raw: String) -> String {
    raw.replacingOccurrences(
      of: #"\s*(?:[-_—|｜]\s*(?:YouTube|哔哩哔哩|bilibili|小红书|rednote|抖音|知乎))+\s*$"#,
      with: "",
      options: [.regularExpression, .caseInsensitive]
    )
  }

  /// 导入时截短的标题（结尾「…」）还原成正文第一行的完整句子。
  ///
  /// 备忘录的标题取自第一行，超长就截短加「…」；第一行原样留在正文里，于是页面顶上
  /// 是截短的大标题、紧跟着又是同一句话的完整版（2026-10-04 走查）。标题用完整句，
  /// 正文那行再按「和标题同一句」藏掉，这句话只出现一次、也不丢字。
  /// 第一行太长（超过 `expandedTitleLimit`）就不还原，保持原样。
  static let expandedTitleLimit = 160

  static func expandedTruncatedTitle(_ title: String, firstLines body: String) -> String {
    guard title.hasSuffix("…") else { return title }
    let prefix = canonicalText(String(title.dropLast()))
    guard prefix.count >= 8 else { return title }
    guard let first = body.split(whereSeparator: \.isNewline)
      .map({ $0.trimmingCharacters(in: .whitespaces) })
      .first(where: { !$0.isEmpty }) else { return title }
    let text = atxHeadingText(first) ?? first
    guard text.count <= expandedTitleLimit,
          canonicalText(text).count > prefix.count,
          canonicalText(text).hasPrefix(prefix) else { return title }
    return text
  }

  private static func atxHeadingText(_ line: String) -> String? {
    let hashes = line.prefix(while: { $0 == "#" })
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = line.dropFirst(hashes.count)
    guard rest.first == " " || rest.first == "\t" else { return nil }
    let text = rest.trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
  }

  private static func isEchoedByline(_ line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.count <= 80, !trimmed.hasPrefix("#") else { return false }
    let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
    if trimmed.range(of: #"^20\d{2}-\d{1,2}-\d{1,2}(?:\s+\d+(?:\.\d+)?\s*(?:min|mins|minutes|分钟))?$"#, options: options) != nil {
      return true
    }
    if trimmed.range(of: #"^20\d{2}年\d{1,2}月(?:\d{1,2}日)?(?:\s+\d+(?:\.\d+)?\s*(?:分钟|min|mins|minutes))?$"#, options: options) != nil {
      return true
    }
    return trimmed.count <= 20
      && trimmed.range(of: #"^\d+(?:\.\d+)?\s*(?:min|mins|minutes|分钟)$"#, options: options) != nil
  }

  /// 导出标题已经印过一遍时，去掉正文里第一次出现的同名标题。
  /// 前面可以是空行或图片；一旦先遇到别的正文，就不再往下删。
  /// 比较前去掉空白和标点，和阅读区「同一句话」用的是同一套归一。
  static func strippingFirstEchoedHeading(title: String, from markdown: String) -> String {
    let titleKey = canonicalText(title)
    guard !titleKey.isEmpty else { return markdown }
    var lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    var index = 0
    while index < lines.count {
      let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || isImageOnlyLine(trimmed) {
        index += 1
        continue
      }
      guard let heading = atxHeadingText(trimmed), canonicalText(heading) == titleKey else {
        return markdown
      }
      lines.remove(at: index)
      return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }
    return markdown
  }

  private static func isImageOnlyLine(_ line: String) -> Bool {
    var rest = line.trimmingCharacters(in: .whitespaces)
    if rest.hasPrefix("<img") { return true }
    var sawImage = false
    while rest.hasPrefix("![") {
      guard let paren = rest.range(of: "]("),
            let close = rest[paren.upperBound...].firstIndex(of: ")")
      else { return false }
      sawImage = true
      rest = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
    }
    if !sawImage { return false }
    if rest.isEmpty { return true }
    return rest.range(
      of: #"^\S+\s+\d{2,5}×\d{2,5}\s+\d+(?:\.\d+)?\s*(?:KB|MB|GB)$"#,
      options: .regularExpression
    ) != nil
  }

  private static func canonicalText(_ value: String) -> String {
    String(value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
  }
}
