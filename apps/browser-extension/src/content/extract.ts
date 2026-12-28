import { GENERIC_CONTENT_ROOTS, siteProfileForDocument, type SiteProfile } from "./site-profiles";
import type { CapturePlatform, MediaDescriptor } from "../contract";
import type { DouyinSessionDiagnostic } from "./douyin-session-detail";
import type { DouyinMetadataDOMDiagnostic } from "./douyin-metadata-diagnostic";
import { articleVideoMarkdown } from "./article-embedded-video";
import { detectMediaInPage } from "./media-detection";
import {
  detectDouyinAwemeIdFromURL,
  isDouyinHost,
  isDouyinShellLine,
  normalizeDouyinTitle,
} from "./douyin-detect";
import { isDouyinVideoURL } from "../platform";
import { bilibiliVideoID, bilibiliCanonicalURL, isBilibiliVideoURL } from "./bilibili";
import { xiaohongshuCanonicalURL, isXiaohongshuNoteURL } from "./xiaohongshu";
import {
  COMMUNITY_PROFILES,
  communityPlatformForURL,
  type CommunityProfile,
} from "./community-profiles";
export { communityPlatformForURL } from "./community-profiles";

export type ExtractedPage = {
  /**
   * 页面正被网页翻译插件改写成译文（替换模式下原文不留在页面里）。只给弹窗提醒用，
   * 不进合同：存下的就是页面上显示的字。
   */
  pageTranslatedBy?: string;
  /**
   * YouTube：播放器里有几条字幕轨。0 = 视频本来就没有字幕；大于 0 而正文里没有字幕 =
   * 这次没取到，值得重试。只给 App 判断重试和提示用，不进合同。
   */
  captionTrackCount?: number;
  title: string;
  url: string;
  /** Page-declared site icon observed inside the current browser DOM. */
  faviconURL?: string;
  text: string;
  characterCount: number;
  method: "selection" | "rendered_dom";
  /**
   * DOM-detected platform when the URL host is not enough (custom-domain
   * Substack). Background copies this onto the envelope; it is not a contract change.
   */
  platform?: CapturePlatform;
  /** Generic whole-document fallbacks are visible-only, never a proven full article. */
  completeness?: "full_article" | "visible_only" | "selection_only" | "unknown";
  /** Internal extraction verdict. Background rejects it before Native Messaging. */
  captureIssue?: CaptureQualityIssueCode;
  /** V2 media capability handoff. The playback URL is process-memory-only. */
  mediaDescriptor?: MediaDescriptor;
  /** True only after an explicit same-origin session-detail fallback succeeds. */
  usedCookie?: boolean;
  /** Internal popup-only diagnostic. Never enters a CaptureEnvelope. */
  mediaDiagnostic?: DouyinSessionDiagnostic;
  /** 图文帖的图片张数，仅用于 popup 文案；正文里的图片本身走 Markdown。 */
  imageCount?: number;
};

export type CaptureQualityIssueCode =
  | "CAPTURE_CONTENT_EMPTY"
  | "CAPTURE_APP_SHELL"
  | "CAPTURE_PAGE_LOAD_FAILED"
  | "CAPTURE_LOGIN_WALL"
  | "CAPTURE_NAVIGATION_ONLY"
  | "CAPTURE_SECURITY_CHALLENGE";

/**
 * WeChat captures are article/image records. Embedded <video> elements remain
 * browser-page content and must not promote the whole capture to a V2 video.
 */
export function attachDetectedMedia(
  page: ExtractedPage,
  mediaDescriptor: MediaDescriptor | undefined,
): ExtractedPage {
  if (!mediaDescriptor || mediaDescriptor.platform === "wechat") return page;
  return { ...page, mediaDescriptor };
}

export function isXStatusURL(rawURL: string): boolean {
  try {
    const url = new URL(rawURL);
    const host = url.hostname.toLowerCase();
    if (!(host === "x.com" || host.endsWith(".x.com") || host === "twitter.com" || host.endsWith(".twitter.com"))) {
      return false;
    }
    return /^\/[^/]+\/status\/\d+(?:\/|$)/u.test(url.pathname);
  } catch {
    return false;
  }
}

export function isZhihuAnswerURL(rawURL: string): boolean {
  try {
    const url = new URL(rawURL);
    const host = url.hostname.toLowerCase();
    return (host === "zhihu.com" || host.endsWith(".zhihu.com"))
      && /^\/question\/\d+\/answer\/\d+(?:\/|$)/u.test(url.pathname);
  } catch {
    return false;
  }
}

export function isRedditPostURL(rawURL: string): boolean {
  try {
    const url = new URL(rawURL);
    const host = url.hostname.toLowerCase();
    if (!(host === "reddit.com" || host.endsWith(".reddit.com"))) return false;
    return /^\/(?:r\/[^/]+\/)?comments\/[a-z0-9]+(?:\/|$)/iu.test(url.pathname);
  } catch {
    return false;
  }
}

function redditPostID(rawURL: string): string | undefined {
  try {
    const url = new URL(rawURL);
    return url.pathname.match(/^\/(?:r\/[^/]+\/)?comments\/([a-z0-9]+)(?:\/|$)/iu)?.[1]?.toLowerCase();
  } catch {
    return undefined;
  }
}

/** Removes feed chrome that some caption containers prepend to the real title. */
export function stripDouyinCaptionPrefix(rawTitle: string, author: string | undefined): string {
  const original = rawTitle.trim();
  if (!original || !author?.trim()) return original;
  const escapedAuthor = author.trim().replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
  const authorPrefix = new RegExp(`^\\s*@?${escapedAuthor.replace(/^@/u, "@?")}\\s*`, "u");
  const withoutAuthor = original.replace(authorPrefix, "");
  if (withoutAuthor === original) return original;
  const cleaned = withoutAuthor.replace(
    /^(?:[·•|｜,，]\s*)?(?:(?:\d+\s*(?:秒|分钟|小时|天|周|月|年)\s*前)|刚刚|昨天|前天)(?:\s*[·•|｜,，])?\s*/u,
    "",
  ).trim();
  return cleaned || original;
}

/**
 * Douyin sometimes exposes the whole profile block as one text node, for example
 * `晓得了粉丝10.1万获赞145.2万已`. Only the nickname belongs in `author`;
 * counters and the clipped follow-button state are neither stable nor structured.
 */
export function cleanDouyinAuthorText(raw: string | null | undefined): string | undefined {
  let value = raw
    ?.replace(/(?:官方|企业|个人|机构)?认证(?:徽章|信息|标识)?/gu, "")
    .replace(/已认证/gu, "")
    .replace(/\s+/gu, " ")
    .trim() ?? "";
  const carriesProfileCounters = /(?:粉丝|获赞)\s*[\d.,]+\s*[万千亿]?/u.test(value);
  if (carriesProfileCounters) {
    value = value.replace(/(?:已(?:关注)?|关注)\s*$/u, "").trim();
  }
  let previous = "";
  while (value && value !== previous) {
    previous = value;
    value = value
      .replace(/(?:粉丝|获赞|关注|作品|喜欢|朋友)\s*[\d.,]*\s*[万千亿]?\s*$/u, "")
      .trim();
  }
  return value || undefined;
}

/** Line-level noise aligned with Swift MinimalHTMLExtractor.boilerplateLineMarkers. */
export const BOILERPLATE_LINE_MARKERS = [
  "相关阅读",
  "相关推荐",
  "推荐阅读",
  "热门文章",
  "猜你喜欢",
  "更多精彩",
  "点击关注",
  "扫码关注",
  "分享到",
  "版权声明",
  "免责声明",
  "阅读原文",
  "写留言",
  "精选留言",
  "打开微信",
  "关注公众号",
  "广告",
  // Medium 每张图下面的放大按钮文字（2026-10-02 抓取完整度测试）。
  "Press enter or click to view image in full size",
] as const;

// Single string (not array.join) so minifiers keep attribute selectors intact.
const NOISE_SELECTOR =
  "script,style,noscript,template,nav,footer,header,aside,form,svg,button," +
  "[class*='qrcode' i],[id*='qrcode' i],[class*='reward' i]," +
  "[class*='rich_media_tool' i],[class*='rich_media_area_extra' i],[id*='js_tags' i]," +
  "[class*='sns_opr' i],[class*='comment' i],[id*='comment' i]," +
  "[class*='related' i],[class*='recommend' i],[class*='hot-article' i]," +
  "[class*='ad-' i],[id*='ad-' i],[class*='advert' i],[class*='promo' i]," +
  "[class*='subscribe' i],[class*='subscription' i],[class*='newsletter' i]";

/**
 * Testable extraction against a Document-like object.
 * Production injection runs this same function through entrypoints/extract-page.ts.
 */
export function extractCurrentPage(documentLike: Document = document): ExtractedPage {
  const profile = profileFor(documentLike);
  const selection = documentLike.defaultView?.getSelection()?.toString() ?? "";
  if (selection.trim()) {
    const text = normalizeMarkdownWhitespace(selection);
    return withProfilePlatform(page(documentLike, text, "selection"), profile);
  }

  if (isXStatusURL(documentLike.location.href)) {
    return extractXStatusPage(documentLike);
  }

  if (isRedditPostURL(documentLike.location.href)) {
    return extractRedditPostPage(documentLike);
  }

  if (communityPlatformForURL(documentLike.location.href)) {
    return extractCommunityPostPage(documentLike);
  }

  if (isDouyinVideoURL(documentLike.location.href)) {
    return extractDouyinPage(documentLike);
  }

  if (isBilibiliVideoURL(documentLike.location.href)) {
    return extractBilibiliPage(documentLike);
  }

  if (isXiaohongshuNoteURL(documentLike.location.href)) {
    return extractXiaohongshuPage(documentLike);
  }

  // Bare Douyin feed (no modal_id /video id): do not scrape the site chrome as "article".
  if (isDouyinHost(documentLike.location.href)) {
    const text =
      "未识别到单条抖音视频。请打开具体视频页，或在精选里点开弹层后再发送。";
    return {
      title: normalizeDouyinTitle(resolveTitle(documentLike)) || "抖音",
      url: documentLike.location.href,
      text,
      characterCount: [...text].length,
      method: "rendered_dom",
    };
  }

  if (profile?.requireContentRoot && !firstSubstantiveNode(documentLike, profile.contentRoot ?? [])) {
    return withProfilePlatform(
      page(documentLike, "", "rendered_dom", undefined, "unknown", "CAPTURE_CONTENT_EMPTY"),
      profile,
    );
  }

  const root = pickContentRoot(documentLike);
  const clone = root.cloneNode(true) as Element;
  scrubNoise(clone);
  const baseHref = documentLike.location.href;
  const markdown = htmlElementToMarkdown(clone, baseHref);
  // 出口归一化：来源怎么写标题都不影响产出的层级结构。
  let body = rebaseHeadingLevels(stripBoilerplateLines(markdown));
  const subtitleNode = profile?.subtitle ? firstNode(documentLike, profile.subtitle) : null;
  if (subtitleNode) {
    const subtitleMarkdown = rebaseHeadingLevels(
      stripBoilerplateLines(htmlElementToMarkdown(subtitleNode, baseHref)),
    ).trim();
    const subtitleText = subtitleNode.textContent?.replace(/\s+/gu, " ").trim() ?? "";
    if (
      subtitleMarkdown
      && !body.includes(subtitleMarkdown)
      && (!subtitleText || !body.includes(subtitleText))
    ) {
      body = `${subtitleMarkdown}\n\n${body}`;
    }
  }
  const meta = isZhihuAnswerURL(baseHref)
    ? { ...resolvePageMetadata(documentLike), ...resolveZhihuAnswerMetadata(documentLike) }
    : resolvePageMetadata(documentLike);
  const header = buildCaptureFrontmatter(meta);
  const text = `${header}${body}`.trim();
  const captureIssue = captureQualityIssue(documentLike, root);
  const usedWholeDocument = root === documentLike.body || root === documentLike.documentElement;
  // Medium 会员文章未登录只给开头，页面上方写着「Member-only story」（2026-10-02 抓取完整度测试）。
  const mediumMemberOnly = /(?:^|\.)medium\.com$/u.test(new URL(baseHref).hostname)
    && /^\s*Member-only story\s*$/mu.test(markdown);
  const paywalled = mediumMemberOnly
    || zhihuAnswerTruncated(documentLike)
    || Boolean(profile?.paywall && firstNode(documentLike, profile.paywall));
  return withProfilePlatform(
    page(
      documentLike,
      text,
      "rendered_dom",
      undefined,
      paywalled || usedWholeDocument ? "visible_only" : undefined,
      captureIssue,
    ),
    profile,
  );
}

/**
 * 认出「页面显示的是机器译文」的确凿痕迹（2026-10-02 抓取完整度测试）。
 *
 * Syc 的 X 账号开着自动翻译：英文帖子存下来全是 X 给的中文译文，帖子上写着「翻译自 英语 ·
 * 显示原文」。起初以为是 EGO 里的 Trancy，按「Trancy 类名 + 页面语言是中文」去认，结果
 * 本来就是中文的帖子、没翻译的英文页面都误报了——这类推断不再用，只认页面上明写的标记。
 */
export function detectPageTranslation(documentLike: Document): string | undefined {
  const html = documentLike.documentElement;
  const htmlClass = html?.getAttribute?.("class") ?? "";
  if (isXStatusURL(documentLike.location?.href ?? "")) {
    const post = documentLike.querySelector?.("article") ?? documentLike.body;
    const labels = Array.from(post?.querySelectorAll?.("span, button, div") ?? [])
      .filter((node) => (node.children?.length ?? 0) === 0)
      .map((node) => (node.textContent ?? "").trim());
    const translated = labels.some((text) => /^(?:翻译自|Translated from)(?:\s|$)/iu.test(text));
    const original = labels.some((text) => /^(?:显示原文|Show original)$/iu.test(text));
    if (translated && original) return "X 自动翻译";
  }
  // Substack 阅读器按账号语言整篇翻译，文章头上标着「已翻译」，没有切回原文的开关。
  const host = (() => {
    try { return new URL(documentLike.location?.href ?? "").hostname.toLowerCase(); } catch { return ""; }
  })();
  if (host === "substack.com" || host.endsWith(".substack.com")) {
    const badge = Array.from(documentLike.querySelectorAll?.("div, span, button") ?? [])
      .some((node) => (node.children?.length ?? 0) === 0 && /^(?:已翻译|Translated)$/u.test((node.textContent ?? "").trim()));
    if (badge) return "Substack 自动翻译";
  }
  if (documentLike.querySelector?.("xt-trans")) return "Trancy";
  if (/(?:^|\s)translated-(?:ltr|rtl)(?:\s|$)/u.test(htmlClass)) return "浏览器自带翻译";
  if (documentLike.querySelector?.(".immersive-translate-target-wrapper")) return "沉浸式翻译";
  return undefined;
}

function withProfilePlatform(extracted: ExtractedPage, profile: SiteProfile | undefined): ExtractedPage {
  if (profile?.id === "substack") return { ...extracted, platform: "substack" };
  return extracted;
}

function page(
  documentLike: Document,
  text: string,
  method: ExtractedPage["method"],
  mediaDescriptor?: MediaDescriptor,
  completeness?: ExtractedPage["completeness"],
  captureIssue?: CaptureQualityIssueCode,
): ExtractedPage {
  const cleaned = text.trim();
  const faviconURL = resolveDocumentFaviconURL(documentLike);
  return {
    title: resolveTitle(documentLike),
    url: documentLike.location.href,
    ...(faviconURL ? { faviconURL } : {}),
    text: cleaned,
    characterCount: [...cleaned].length,
    method,
    ...(completeness ? { completeness } : {}),
    ...(captureIssue ? { captureIssue } : {}),
    ...(mediaDescriptor ? { mediaDescriptor } : {}),
  };
}

const MAX_RENDERED_REDDIT_COMMENTS = 250;
const MAX_RENDERED_COMMUNITY_COMMENTS = 250;

/**
 * Community posts are not generic articles: replies/answers are part of the
 * useful record, while sidebars and recommendation feeds are not. Capture only
 * the concrete post plus replies already rendered in this tab. No hidden API,
 * cookie export or automatic whole-page scrolling is performed.
 */
export function extractCommunityPostPage(documentLike: Document): ExtractedPage {
  const platform = communityPlatformForURL(documentLike.location.href);
  if (!platform) return page(documentLike, "", "rendered_dom", undefined, "unknown", "CAPTURE_PAGE_LOAD_FAILED");
  const profile = COMMUNITY_PROFILES[platform];
  const bodyNode = firstNode(documentLike, profile.body);
  const hackerNewsLink = platform === "hacker-news" ? firstNode(documentLike, profile.title) : null;
  if ((!bodyNode || (bodyNode.textContent?.trim().length ?? 0) < 2) && !hackerNewsLink) {
    const root = documentLike.body ?? documentLike.documentElement;
    const issue = captureQualityIssue(documentLike, root) ?? "CAPTURE_PAGE_LOAD_FAILED";
    return page(
      documentLike,
      `${profile.label} 正文尚未加载。请确认已打开具体帖子并等待内容显示后重试。`,
      "rendered_dom",
      undefined,
      "unknown",
      issue,
    );
  }

  const title = firstText(documentLike, profile.title) || resolveTitle(documentLike);
  let bodyMarkdown = "";
  if (bodyNode) {
    const bodyClone = bodyNode.cloneNode(true) as Element;
    scrubNoise(bodyClone);
    bodyMarkdown = rebaseHeadingLevels(
      stripBoilerplateLines(htmlElementToMarkdown(bodyClone, documentLike.location.href)),
    ).trim();
  }

  // Link-only Hacker News submissions legitimately have no `.toptext`.
  if (!bodyMarkdown && platform === "hacker-news") {
    const link = firstNode(documentLike, profile.title)?.getAttribute("href") ?? "";
    const absolute = absoluteUrl(link, documentLike.location.href);
    if (absolute) bodyMarkdown = `[打开原始链接](${absolute})`;
  }
  if (!bodyMarkdown) {
    return page(
      documentLike,
      `${profile.label} 正文为空或尚未完成渲染。请等待页面加载后重试。`,
      "rendered_dom",
      undefined,
      "unknown",
      "CAPTURE_PAGE_LOAD_FAILED",
    );
  }

  const comments = extractRenderedCommunityComments(documentLike, profile, bodyNode);
  const frontmatter = buildCaptureFrontmatter({
    author: firstText(documentLike, profile.author) || undefined,
    published: firstText(documentLike, profile.published) || undefined,
    coverImage: resolveCoverImageURL(documentLike),
  });
  const text = `${frontmatter}# ${title}\n\n${bodyMarkdown}${comments ? `\n\n${comments}` : ""}`.trim();
  const faviconURL = resolveDocumentFaviconURL(documentLike);
  return {
    title,
    url: canonicalCommunityURL(documentLike.location.href),
    ...(faviconURL ? { faviconURL } : {}),
    text,
    characterCount: [...text].length,
    method: "rendered_dom",
    completeness: "full_article",
  };
}

function firstNode(root: ParentNode, selectors: readonly string[]): Element | null {
  for (const selector of selectors) {
    const node = root.querySelector(selector);
    if (node) return node;
  }
  return null;
}

function firstText(root: ParentNode, selectors: readonly string[]): string {
  return firstNode(root, selectors)?.textContent?.replace(/\s+/gu, " ").trim() ?? "";
}

function allNodes(root: ParentNode, selectors: readonly string[]): Element[] {
  const result: Element[] = [];
  const seen = new Set<Element>();
  for (const selector of selectors) {
    for (const node of Array.from(root.querySelectorAll(selector))) {
      if (seen.has(node)) continue;
      seen.add(node);
      result.push(node);
    }
  }
  return result;
}

function extractRenderedCommunityComments(
  documentLike: Document,
  profile: CommunityProfile,
  bodyNode: Element | null,
): string {
  const candidates = allNodes(documentLike, profile.comments);
  const accepted: Array<{ author: string; published: string; body: string }> = [];
  const seen = new Set<string>();

  for (const comment of candidates) {
    if (accepted.length >= MAX_RENDERED_COMMUNITY_COMMENTS) break;
    const commentBody = firstNode(comment, profile.commentBody);
    if (!commentBody || (bodyNode && (commentBody === bodyNode || commentBody.contains(bodyNode)))) continue;
    const clone = commentBody.cloneNode(true) as Element;
    scrubNoise(clone);
    const markdown = stripBoilerplateLines(htmlElementToMarkdown(clone, documentLike.location.href)).trim();
    if (!markdown || seen.has(markdown)) continue;
    seen.add(markdown);
    accepted.push({
      author: firstText(comment, profile.commentAuthor) || "未知用户",
      published: firstText(comment, profile.commentPublished),
      body: markdown,
    });
  }

  if (!accepted.length) return "";
  const capped = candidates.length > MAX_RENDERED_COMMUNITY_COMMENTS
    ? `；为保证单次抓取稳定，仅保留前 ${MAX_RENDERED_COMMUNITY_COMMENTS} 条`
    : "";
  const lines = [`## 评论与回复（当前页面已加载 ${accepted.length}${capped}）`, ""];
  for (const comment of accepted) {
    lines.push(`- **${comment.author}**${comment.published ? ` · ${comment.published}` : ""}`);
    for (const line of comment.body.split("\n")) lines.push(`  ${line}`.trimEnd());
  }
  return lines.join("\n").trim();
}

function canonicalCommunityURL(rawURL: string): string {
  try {
    const url = new URL(rawURL);
    url.hash = "";
    for (const key of [...url.searchParams.keys()]) {
      if (/^(?:utm_.+|ref|source)$/iu.test(key)) url.searchParams.delete(key);
    }
    return url.href;
  } catch {
    return rawURL;
  }
}

/**
 * Reddit's comments page contains many unrelated `<article>` cards. In the
 * current Shreddit UI the first one may be a right-rail recommendation or an
 * embedded promoted card, so the generic article picker can save that card
 * instead of the post. A Reddit capture must stay inside the current
 * `shreddit-post`, then append only comments already rendered in this tab.
 */
export function extractRedditPostPage(documentLike: Document): ExtractedPage {
  const baseHref = documentLike.location.href;
  const postID = redditPostID(baseHref);
  const post = postID
    ? documentLike.querySelector(`shreddit-post[id='t3_${postID}']`)
      ?? documentLike.querySelector(`shreddit-post[permalink*='/comments/${postID}/']`)
    : documentLike.querySelector("shreddit-post[id^='t3_']")
      ?? documentLike.querySelector("shreddit-post[permalink*='/comments/']");

  if (!post) {
    const root = documentLike.body ?? documentLike.documentElement;
    const issue = captureQualityIssue(documentLike, root) ?? "CAPTURE_PAGE_LOAD_FAILED";
    return page(
      documentLike,
      "Reddit 帖子正文尚未加载。请确认页面已打开到具体帖子并完成加载后重试。",
      "rendered_dom",
      undefined,
      "unknown",
      issue,
    );
  }

  const body =
    post.querySelector("[slot='text-body'] [id$='-post-rtjson-content']")
    ?? post.querySelector("[slot='text-body']");
  const canonicalURL = redditCanonicalURL(post.getAttribute("permalink"), baseHref);
  const title = post.getAttribute("post-title")?.trim() || resolveTitle(documentLike);
  let bodyMarkdown: string;
  if (body && (body.textContent?.trim().length ?? 0) >= 2) {
    const bodyClone = body.cloneNode(true) as Element;
    bodyClone.querySelectorAll("shreddit-comment").forEach((node) => node.remove());
    scrubNoise(bodyClone);
    bodyMarkdown = rebaseHeadingLevels(
      stripBoilerplateLines(htmlElementToMarkdown(bodyClone, canonicalURL)),
    );
  } else {
    bodyMarkdown = redditMediaPostMarkdown(post, canonicalURL, title);
  }
  if (!bodyMarkdown.trim()) {
    return page(
      documentLike,
      "Reddit 帖子正文为空或尚未完成渲染。请等待页面加载后重试。",
      "rendered_dom",
      undefined,
      "unknown",
      "CAPTURE_PAGE_LOAD_FAILED",
    );
  }

  const metadata = {
    author: cleanRedditAttribute(post.getAttribute("author")),
    published: normalizeRedditTimestamp(post.getAttribute("created-timestamp")),
    comments: redditNumericAttribute(post.getAttribute("comment-count")),
    coverImage: resolveCoverImageURL(documentLike),
  };
  const frontmatter = buildCaptureFrontmatter(metadata);
  const subreddit = cleanRedditAttribute(post.getAttribute("subreddit-prefixed-name"));
  const score = redditNumericAttribute(post.getAttribute("score"));
  const context = [subreddit, score ? `Reddit score ${score}` : undefined].filter(Boolean).join(" · ");
  if (context) bodyMarkdown = `> ${context}\n\n${bodyMarkdown}`;
  const comments = extractRenderedRedditComments(
    documentLike,
    canonicalURL,
    metadata.comments ? Number(metadata.comments) : undefined,
  );
  const text = `${frontmatter}${bodyMarkdown}${comments.markdown ? `\n\n${comments.markdown}` : ""}`.trim();
  const faviconURL = resolveDocumentFaviconURL(documentLike);
  const expectedComments = metadata.comments ? Number(metadata.comments) : undefined;
  const commentsArePartial = expectedComments !== undefined
    && expectedComments > comments.capturedCount;
  return {
    title,
    url: canonicalURL,
    ...(faviconURL ? { faviconURL } : {}),
    text,
    characterCount: [...text].length,
    method: "rendered_dom",
    completeness: commentsArePartial ? "visible_only" : "full_article",
  };
}

function redditMediaPostMarkdown(post: Element, baseHref: string, title: string): string {
  const postType = cleanRedditAttribute(post.getAttribute("post-type"))?.toLowerCase();
  const contentHref = absoluteUrl(post.getAttribute("content-href") ?? "", baseHref);
  const safeTitle = title.replace(/[[\]]/gu, "").trim() || "Reddit media";

  if (postType === "image" && contentHref) {
    return `![${safeTitle}](${contentHref})`;
  }

  const media = post.querySelector("[slot='post-media-container']");
  const image = media
    ? Array.from(media.querySelectorAll("img")).find((candidate) => {
      const className = candidate.getAttribute("class") ?? "";
      const source = candidate.getAttribute("src") ?? candidate.getAttribute("data-src") ?? "";
      return !className.includes("post-background-image-filter")
        && /(?:^|\.)i\.redd\.it$|(?:^|\.)preview\.redd\.it$/iu.test(urlHost(source, baseHref));
    })
    : undefined;
  const imageURL = image ? resolveResponsiveImageURL(image, baseHref) : null;
  if (image && imageURL) {
    const alt = (image.getAttribute("alt")?.trim() || safeTitle).replace(/[[\]]/gu, "");
    return `![${alt}](${imageURL})`;
  }

  if (contentHref) {
    const label = postType === "video" ? "打开 Reddit 视频" : "打开原始链接";
    return `[${label}](${contentHref})`;
  }
  return "";
}

function urlHost(raw: string, baseHref: string): string {
  try {
    return new URL(raw, baseHref).hostname.toLowerCase();
  } catch {
    return "";
  }
}

function redditCanonicalURL(permalink: string | null, fallback: string): string {
  const candidate = permalink?.trim();
  if (candidate) {
    try {
      const url = new URL(candidate, fallback);
      if (url.protocol === "https:" && /(^|\.)reddit\.com$/iu.test(url.hostname)) {
        url.search = "";
        url.hash = "";
        return url.href;
      }
    } catch {
      // Fall through to the current page URL, normalized below.
    }
  }
  try {
    const url = new URL(fallback);
    url.search = "";
    url.hash = "";
    return url.href;
  } catch {
    return fallback;
  }
}

function cleanRedditAttribute(raw: string | null): string | undefined {
  const value = raw?.replace(/\s+/gu, " ").trim();
  return value || undefined;
}

function redditNumericAttribute(raw: string | null): string | undefined {
  const value = raw?.replace(/[,\s]/gu, "").trim();
  return value && /^-?\d+(?:\.\d+)?$/u.test(value) ? value : undefined;
}

function normalizeRedditTimestamp(raw: string | null): string | undefined {
  const value = cleanRedditAttribute(raw);
  if (!value) return undefined;
  return value.replace(/([+-]\d{2})(\d{2})$/u, "$1:$2");
}

function extractRenderedRedditComments(
  documentLike: Document,
  baseHref: string,
  expectedCount: number | undefined,
): { markdown: string; capturedCount: number } {
  const rendered = Array.from(documentLike.querySelectorAll("shreddit-comment[thingid]"))
    .filter((comment) => comment.getAttribute("aria-hidden") !== "true");
  const accepted: Array<{ depth: number; line: string; body: string }> = [];

  for (const comment of rendered.slice(0, MAX_RENDERED_REDDIT_COMMENTS)) {
    const body = comment.querySelector("[slot='comment']");
    if (!body || body.closest("shreddit-comment") !== comment) continue;
    const clone = body.cloneNode(true) as Element;
    clone.querySelectorAll("shreddit-comment").forEach((node) => node.remove());
    const markdown = htmlElementToMarkdown(clone, baseHref).trim();
    if (!markdown) continue;

    const author = cleanRedditAttribute(comment.getAttribute("author")) ?? "[deleted]";
    const depthRaw = Number(comment.getAttribute("depth") ?? "0");
    const depth = Number.isFinite(depthRaw) && depthRaw > 0 ? Math.floor(depthRaw) : 0;
    const score = redditNumericAttribute(comment.getAttribute("score"));
    const published = normalizeRedditTimestamp(comment.getAttribute("created"));
    const permalink = absoluteUrl(comment.getAttribute("permalink") ?? "", baseHref);
    const details = [
      score ? `score ${score}` : undefined,
      published,
      permalink ? `[原评论](${permalink})` : undefined,
    ].filter(Boolean).join(" · ");
    accepted.push({
      depth,
      line: `**u/${author}**${details ? ` · ${details}` : ""}`,
      body: markdown,
    });
  }

  if (!accepted.length) return { markdown: "", capturedCount: 0 };
  const capturedCount = accepted.length;
  const availableCount = rendered.length;
  const coverage = expectedCount && expectedCount > capturedCount
    ? `当前页面已加载 ${capturedCount} / 页面显示 ${expectedCount}`
    : `当前页面已加载 ${capturedCount}`;
  const capped = availableCount > MAX_RENDERED_REDDIT_COMMENTS
    ? `；为保证单次抓取稳定，仅保留前 ${MAX_RENDERED_REDDIT_COMMENTS} 条`
    : "";
  const lines = [`## 评论（${coverage}${capped}）`, ""];
  for (const comment of accepted) {
    const indent = "  ".repeat(Math.min(comment.depth, 6));
    const depthLabel = comment.depth > 6 ? ` · 回复层级 ${comment.depth}` : "";
    lines.push(`${indent}- ${comment.line}${depthLabel}`);
    for (const line of comment.body.split("\n")) {
      lines.push(`${indent}  ${line}`.trimEnd());
    }
  }
  return { markdown: lines.join("\n").trim(), capturedCount };
}

/**
 * Single Douyin video only — never the jingxuan/feed chrome.
 * URL is canonicalized to `/video/{awemeId}` when an ID is known (incl. modal_id).
 * Media classification reads only the current DOM's public video/source state.
 */
export function extractDouyinPage(documentLike: Document): ExtractedPage {
  const pageHref = documentLike.location.href;
  const detected = detectDouyinAwemeIdFromURL(pageHref);
  const canonicalURL = detected?.canonicalURL || pageHref;

  const detectedMedia = detectMediaInPage(documentLike);
  const meta = resolvePageMetadata(documentLike);
  const ogTitle = documentLike.querySelector("meta[property='og:title']")?.getAttribute("content")?.trim();
  const ogDescription = documentLike
    .querySelector("meta[property='og:description']")
    ?.getAttribute("content")
    ?.trim();
  const rawTitle =
    ogTitle
    || documentLike.querySelector("h1")?.textContent?.trim()
    || resolveTitle(documentLike);
  const rawAuthor =
    meta.author
    || documentLike.querySelector("[data-e2e='feed-video-nickname']")?.textContent?.trim()
    || documentLike.querySelector("[data-e2e='video-author-info-nickname']")?.textContent?.trim()
    || documentLike.querySelector("[data-e2e='user-info']")?.textContent?.trim()
    || undefined;
  const author = cleanDouyinAuthorText(rawAuthor);
  const title = normalizeDouyinTitle(stripDouyinCaptionPrefix(rawTitle, author)) || "抖音视频";
  // Prefer description nodes for the *current* item; never walk the full body chrome.
  const descriptionRaw =
    ogDescription
    || documentLike.querySelector("[data-e2e='video-desc']")?.textContent?.trim()
    || documentLike.querySelector("[data-e2e='browse-video-desc']")?.textContent?.trim()
    || documentLike.querySelector("[class*='video-info-detail']")?.textContent?.trim()
    || "";
  const description = descriptionRaw
    .split(/\n+/u)
    .map((line) => line.trim())
    .filter((line) => line && !isDouyinShellLine(line))
    .join("\n")
    .trim();

  const lines = ["---"];
  if (author) lines.push(`author: ${JSON.stringify(author)}`);
  if (detected?.awemeId) lines.push(`aweme_id: ${JSON.stringify(detected.awemeId)}`);
  const header = lines.length > 1 ? `${lines.join("\n")}\n---\n\n` : "";
  const bodyParts = [title ? `# ${title}` : "", description].filter(Boolean);
  // Never fall back to document.body — that is how feed navigation leaked in.
  const text = `${header}${bodyParts.join("\n\n")}`.trim() || "抖音公开视频";
  const cleaned = text.trim();
  return {
    title,
    url: canonicalURL,
    text: cleaned,
    characterCount: [...cleaned].length,
    method: "rendered_dom",
    ...(detectedMedia ? {
      mediaDescriptor: {
        ...detectedMedia,
        pageURL: pageHref,
        canonicalURL,
        platform: "douyin" as const,
        ...(author ? { author } : {}),
      },
    } : {}),
  };
}

/**
 * Bilibili single video (v1): a public text record of title / uploader /
 * description, keyed to the canonical `/video/{BV|av}` page. No DASH download
 * and no subtitle fetch — those stay a later, opt-in step. Reads only og:meta
 * and the watching page's own DOM; never a private API or login-walled data.
 */
/**
 * 截掉 B 站 og:description 的 SEO 尾巴。拼接点固定是「, 视频播放量 <数字>」，
 * 之后全是统计、作者简介和相关视频标题，一个字都不属于这条视频的正文。
 */
function stripBilibiliMetaTail(raw: string): string {
  return raw.split(/[,，]\s*视频播放量\s*\d/u)[0]?.trim() ?? "";
}

function normalizeBilibiliComparable(raw: string): string {
  return raw
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[\p{P}\p{S}\s]+/gu, "");
}

/**
 * B 站在视频未填写简介时会拿站点宣传语或视频标题填充 og:description。
 * 这里只清理两类有明确现场证据的假正文；只要描述比标题多出真实信息就保留。
 */
function cleanBilibiliMetaDescription(raw: string, title: string): string {
  const candidate = stripBilibiliMetaTail(raw);
  if (!candidate) return "";

  const compact = candidate.replace(/\s+/gu, "");
  if (/更多实用攻略教学/iu.test(compact) && /尽在哔哩哔哩bilibili/iu.test(compact)) {
    return "";
  }

  const normalizedTitle = normalizeBilibiliComparable(title);
  const normalizedCandidate = normalizeBilibiliComparable(
    candidate.replace(/[_\-—|]\s*(哔哩哔哩|bilibili).*$/iu, ""),
  );
  if (
    normalizedTitle
    && normalizedCandidate
    && normalizedCandidate.length % normalizedTitle.length === 0
    && normalizedCandidate === normalizedTitle.repeat(normalizedCandidate.length / normalizedTitle.length)
  ) {
    return "";
  }
  return candidate;
}

export function extractBilibiliPage(documentLike: Document): ExtractedPage {
  const pageHref = documentLike.location.href;
  const videoID = bilibiliVideoID(pageHref);
  const canonicalURL = videoID ? bilibiliCanonicalURL(videoID) : pageHref;

  const meta = resolvePageMetadata(documentLike);
  const ogTitle = documentLike.querySelector("meta[property='og:title']")?.getAttribute("content")?.trim();
  const ogDescription = documentLike
    .querySelector("meta[property='og:description']")
    ?.getAttribute("content")
    ?.trim();
  const rawTitle =
    ogTitle
    || documentLike.querySelector("h1")?.getAttribute("title")?.trim()
    || documentLike.querySelector("h1")?.textContent?.trim()
    || resolveTitle(documentLike);
  // B 站的 og:title 常带「_哔哩哔哩_bilibili」站点后缀，去掉更干净。
  const title = (rawTitle || "")
    .replace(/[_\-—|]\s*(哔哩哔哩|bilibili).*$/iu, "")
    .trim() || "哔哩哔哩视频";
  const author =
    meta.author
    || documentLike.querySelector(".up-name, .up-detail-top a, [class*='up-name' i]")?.textContent?.trim()
    || undefined;
  // B 站的 og:description 是给搜索引擎看的：简介后面接着播放量/弹幕/点赞/投币/
  // 收藏/转发、作者、作者简介，最后还拼上一串"相关视频"标题。实测 351 字里只有
  // 前 16 字是真简介，所以从「视频播放量」这个固定拼接点截断，绝不把推荐位标题
  // 当成正文。
  //
  // 2026-07-26 真机实测更正：下面三个 DOM 候选**当前一个都拿不到简介**。
  // `.basic-desc-info` 是个空 div，父容器 `#v_desc` 还带着 `style="display:none;"`，
  // 简介正文根本没进 DOM（推测在 MAIN world 的 `__INITIAL_STATE__` 里，隔离世界
  // 的 content script 够不着）。也就是说实际走的永远是下面的 og 兜底路径。
  // 选择器留着当保险——它们只花一次 querySelector，B 站改回服务端渲染就自动生效；
  // 但别再据此以为「优先读 DOM」是当前的真实行为。
  // 没填简介时的通用宣传语或标题副本由 cleanBilibiliMetaDescription 丢弃。
  const description = (documentLike
    .querySelector(".basic-desc-info, [class*='desc-info' i], [class*='video-desc' i]")
    ?.textContent?.trim()
    || cleanBilibiliMetaDescription(ogDescription ?? "", title)
    || "")
    .split(/\n+/u)
    .map((line) => line.trim())
    .filter(Boolean)
    .join("\n")
    .trim();

  // Engagement + publish time come from the watch-page toolbar, which renders
  // the human-facing 万/亿 strings the reader already sees. The SSR
  // `__INITIAL_STATE__` is a MAIN-world global the isolated content script can
  // never reach, so the toolbar DOM is the only stable in-page source. `reply`
  // (评论) lives in the lazy comment component and is intentionally skipped.
  const published =
    documentLike.querySelector(".pubdate-text, [class*='pubdate']")?.textContent?.trim()
    || meta.published
    || undefined;
  const header = buildCaptureFrontmatter({
    author,
    published,
    coverImage: resolveCoverImageURL(documentLike),
    likes: firstDomCount(documentLike, ".video-like-info"),
    collects: firstDomCount(documentLike, ".video-fav-info"),
    shares: firstDomCount(documentLike, ".video-share-info"),
    views: firstDomCount(documentLike, ".view-text"),
  });
  // Title is shown by the app's detail header already; drop the body H1 dup.
  const text = `${header}${description}`.trim() || "哔哩哔哩公开视频";
  const cleaned = text.trim();
  return {
    title,
    url: canonicalURL,
    text: cleaned,
    characterCount: [...cleaned].length,
    method: "rendered_dom",
  };
}

/**
 * 笔记图集：只收轮播里的正片图。loop 模式的 swiper 会在首尾插克隆 slide（实测
 * 7 张图渲染成 9 个节点，第一个就是最后一张的克隆），每个 slide 上的
 * `data-swiper-slide-index` 才是这张图在笔记里的真实序号——按它排序既能去掉
 * 克隆重复，也能在某个真实 slide 尚未懒加载出 src 时由克隆补位。
 * 类名判断必须按空格切词：真实的末张 slide 带 `swiper-slide-duplicate-prev`，
 * 子串匹配会把它误判成克隆。评论配图与头像走别的子域/路径，顺带挡掉。
 */
function xiaohongshuNoteImages(scope: ParentNode, baseHref: string): string[] {
  // 视频笔记的轮播里放的是封面，不是图集；带 <video> 就整体不收。
  if (scope.querySelector("video")) return [];
  const galleryURL = (raw: string | null | undefined): string => {
    const trimmed = (raw ?? "").trim();
    if (!trimmed || trimmed.length > 2048) return "";
    try {
      const url = new URL(trimmed, baseHref);
      // 部分 <img> 给的是 http，同一资源 https 可取。
      if (url.protocol === "http:") url.protocol = "https:";
      if (url.protocol !== "https:") return "";
      const host = url.hostname.toLowerCase();
      if (
        host !== "xhscdn.com" && !host.endsWith(".xhscdn.com")
        && host !== "rednotecdn.com" && !host.endsWith(".rednotecdn.com")
      ) return "";
      if (host.startsWith("sns-avatar")) return "";
      if (url.pathname.includes("/comment/")) return "";
      return url.href;
    } catch {
      return "";
    }
  };
  const byIndex = new Map<number, string>();
  const inDOMOrder: string[] = [];
  for (const node of scope.querySelectorAll(".swiper-slide img")) {
    const slide = node.closest?.(".swiper-slide") ?? null;
    const srcset = node.getAttribute("srcset");
    const url = galleryURL(node.getAttribute("src"))
      || galleryURL(srcset ? srcset.split(",")[0]?.trim().split(/\s+/u)[0] : null);
    if (!url) continue;
    const rawIndex = slide?.getAttribute("data-swiper-slide-index");
    if (rawIndex && /^\d{1,3}$/u.test(rawIndex)) {
      const index = Number(rawIndex);
      if (!byIndex.has(index)) byIndex.set(index, url);
      continue;
    }
    // 没有序号属性（未开 loop 的轮播）时退回 DOM 顺序，并跳过克隆。
    const classes = (slide?.getAttribute("class") ?? "").split(/\s+/u);
    if (classes.includes("swiper-slide-duplicate")) continue;
    if (!inDOMOrder.includes(url)) inDOMOrder.push(url);
  }
  const ordered = byIndex.size > 0
    ? [...byIndex.entries()].sort((a, b) => a[0] - b[0]).map(([, url]) => url)
    : inDOMOrder;
  // 小红书单篇图文笔记最多 18 张，收得比这多说明圈进了别的笔记。
  return ordered.slice(0, 18);
}

/**
 * Xiaohongshu note (v1): a public text record of the note's title / author /
 * body from the page the user is viewing in their own session. Reads og:meta
 * and the note DOM only — never the signed x-s/x-t API, never the feed shell.
 */
export function extractXiaohongshuPage(documentLike: Document): ExtractedPage {
  const pageHref = documentLike.location.href;
  const canonicalURL = xiaohongshuCanonicalURL(pageHref);

  const meta = resolvePageMetadata(documentLike);
  // 笔记详情容器。信息流卡片和每一条评论都带 `.like-wrapper .count`，笔记打开成
  // 弹层时它们还排在 DOM 前面，所有笔记级读取都必须先收敛到这里。
  const note: ParentNode = documentLike.querySelector("#noteContainer") ?? documentLike;
  const ogTitle = documentLike.querySelector("meta[property='og:title']")?.getAttribute("content")?.trim();
  const ogDescription = documentLike
    .querySelector("meta[property='og:description']")
    ?.getAttribute("content")
    ?.trim();
  const rawTitle =
    ogTitle
    || note.querySelector("#detail-title, .title")?.textContent?.trim()
    || resolveTitle(documentLike);
  const title = (rawTitle || "")
    .replace(/[_\-—|]\s*(小红书|xiaohongshu|rednote|RED).*$/iu, "")
    .trim() || "小红书笔记";
  const author =
    meta.author
    || note.querySelector(".author-wrapper .username, .username, [class*='author' i] [class*='name' i]")?.textContent?.trim()
    || undefined;
  const description = (ogDescription
    || note.querySelector("#detail-desc, .note-content .desc, .desc")?.textContent?.trim()
    || "")
    .split(/\n+/u)
    .map((line) => line.replace(/[\t\u00a0]+/gu, " ").trim())
    .filter(Boolean)
    .join("\n")
    .trim();

  // 笔记自己的互动数只在详情 `.engage-bar` 里。评论用的是同名的 `.like-wrapper
  // .count`，信息流卡片同样如此，所以这里既要限定在笔记容器内，也要限定在
  // engage-bar 内——两层缺一层就会读到别人的数字。选择器失配时宁可不写数字，
  // 也不回退到全文档匹配。发布日期在 `.bottom-container`，剥掉「编辑于」前缀。
  const published =
    note.querySelector(".bottom-container .date")?.textContent?.trim()
      ?.replace(/^(?:编辑于|发布于)\s*/u, "").trim()
    || meta.published
    || undefined;
  const header = buildCaptureFrontmatter({
    author,
    published,
    likes: firstDomCount(note, ".engage-bar .like-wrapper .count"),
    comments: firstDomCount(note, ".engage-bar .chat-wrapper .count"),
    collects: firstDomCount(note, ".engage-bar .collect-wrapper .count"),
  });
  // Title is shown by the app's detail header already; drop the body H1 dup.
  // 图集内联成 Markdown 图片，由 App 的远程图片暂存路径下载落地。
  const images = xiaohongshuNoteImages(note, pageHref);
  const gallery = images.map((url) => `![](${url})`).join("\n\n");
  const body = [description, gallery].filter(Boolean).join("\n\n");
  // 抓不到正文时给人话提示，绝不回退到 document.body 的信息流外壳。
  const text = body
    ? `${header}${body}`.trim()
    : "未能从当前页面提取小红书笔记正文。请在具体笔记详情页打开后再发送。";
  const cleaned = text.trim();
  return {
    title,
    url: canonicalURL,
    text: cleaned,
    characterCount: [...cleaned].length,
    method: "rendered_dom",
    ...(images.length > 0 ? { imageCount: images.length } : {}),
  };
}

/**
 * X status posts: walk the main tweet in document order (text ↔ photos interleaved,
 * embedded quoted tweet emitted as a structured LDQUOTE card).
 * Supports both legacy React-Native-Web (`data-testid="tweet"`) and the 2026-12
 * Tailwind/Base-UI X web frontend (`@container/post`, `data-slot="embedded-tweet-frame"`).
 */
function extractXStatusPage(documentLike: Document): ExtractedPage {
  const baseHref = documentLike.location.href;
  const article = findFocalXArticle(documentLike, baseHref);

  const meta = resolveXStatusMetadata(documentLike, article);
  const body = buildXStatusBody(documentLike, article, baseHref);
  const videoCover = firstXVideoCoverURL(article, baseHref);
  const header = buildCaptureFrontmatter({
    ...meta,
    ...(videoCover && !hasMarkdownHTTPSImage(body) ? { coverImage: videoCover } : {}),
  });
  const text = `${header}${body}`.trim();
  // X long-form articles carry an explicit title node — always the full
  // headline, unlike tab titles which browsers truncate and prefix.
  const quotedFrames = article ? findXQuotedTweetFrames(article) : [];
  const legacyArticleTitle = documentLike
    .querySelector("[data-testid='twitter-article-title']")
    ?.textContent?.replace(/\s+/g, " ")
    .trim();
  const newXArticleTitle = article
    ? Array.from(article.querySelectorAll("h1"))
      .find((h) => !isWithinAnyElement(h, quotedFrames))
      ?.textContent?.replace(/\s+/g, " ")
      .trim()
    : undefined;
  const articleTitle = legacyArticleTitle || newXArticleTitle;
  // page() would re-resolve title from DOM; set short display title explicitly.
  const postText = firstProseFromMarkdown(body);
  const shortTitle =
    (articleTitle && articleTitle.length >= 4 && articleTitle.length <= 120 ? articleTitle : "")
    || formatXDisplayTitle(postText, documentLike.title ?? "");
  const cleaned = text.trim();
  return {
    title: shortTitle || resolveTitle(documentLike),
    url: documentLike.location.href,
    text: cleaned,
    characterCount: [...cleaned].length,
    method: "rendered_dom",
  };
}

function xStatusIDFromHref(rawHref: string | null | undefined): string | undefined {
  if (!rawHref) return undefined;
  return rawHref.match(/\/status(?:es)?\/(\d{1,25})(?:\/|$|[?#])/u)?.[1];
}

function isNestedXArticleNode(node: Element): boolean {
  let current: Node | null = node.parentNode;
  while (current && current.nodeType === 1) {
    const el = current as Element;
    const tag = (el.tagName ?? "").toLowerCase();
    if (tag === "article" || el.getAttribute?.("data-slot") === "embedded-tweet-frame") {
      return true;
    }
    current = current.parentNode;
  }
  return false;
}

function isWithinAnyElement(node: Node | null | undefined, containers: readonly Element[]): boolean {
  if (!node || containers.length === 0) return false;
  let current: Node | null | undefined = node;
  while (current) {
    if (current.nodeType === 1 && containers.includes(current as Element)) return true;
    current = current.parentNode;
  }
  return false;
}

/**
 * Locate embedded quote-tweet cards inside a tweet `<article>` so their author,
 * prose, and media become an `<!--LDQUOTE-->` card instead of leaking into the
 * outer post body.
 */
function findXQuotedTweetFrames(root: Element | null): Element[] {
  if (!root) return [];
  const candidates: Element[] = [
    ...Array.from(root.querySelectorAll("[data-slot='embedded-tweet-frame']")),
    ...Array.from(root.querySelectorAll("[data-testid='quoteTweet']")),
  ];
  for (const nestedArticle of Array.from(root.querySelectorAll("article"))) {
    if (nestedArticle !== root) candidates.push(nestedArticle);
  }
  for (const linkCard of Array.from(root.querySelectorAll("[role='link']"))) {
    if (
      linkCard !== root
      && linkCard.querySelector("[data-testid='User-Name']")
      && (linkCard.querySelector("[data-testid='tweetText']") || linkCard.querySelector("[data-testid='tweetPhoto']"))
    ) {
      candidates.push(linkCard);
    }
  }
  const topFrames: Element[] = [];
  for (const candidate of candidates) {
    if (topFrames.includes(candidate)) continue;
    if (isWithinAnyElement(candidate.parentNode, topFrames)) continue;
    // Remove any previously added inner node that this outer frame wraps.
    for (let i = topFrames.length - 1; i >= 0; i -= 1) {
      if (isWithinAnyElement(topFrames[i]!.parentNode, [candidate])) {
        topFrames.splice(i, 1);
      }
    }
    topFrames.push(candidate);
  }
  return topFrames;
}

function findFocalXArticle(documentLike: Document, baseHref: string): Element | null {
  const targetID = xStatusIDFromHref(baseHref);
  const allArticles = Array.from(documentLike.querySelectorAll("article"))
    .filter((candidate) => !isNestedXArticleNode(candidate));
  if (targetID && allArticles.length > 0) {
    for (const candidate of allArticles) {
      const quoted = findXQuotedTweetFrames(candidate);
      const links = Array.from(candidate.querySelectorAll("a[href*='/status/']"))
        .filter((anchor) => !isWithinAnyElement(anchor, quoted));
      if (links.some((anchor) => xStatusIDFromHref(anchor.getAttribute("href")) === targetID)) {
        return candidate;
      }
    }
  }
  return (
    documentLike.querySelector("article[data-testid='tweet']")
    ?? allArticles[0]
    ?? documentLike.querySelector("article")
  );
}

/**
 * DOM-order blocks: tweetText segments and tweetPhoto images as they appear.
 * Never collapse the whole article into one line then dump all photos at the end.
 */
function buildXStatusBody(
  documentLike: Document,
  article: Element | null,
  baseHref: string,
): string {
  const root = article ?? documentLike.documentElement;
  const blocks = collectXStatusBlocksInOrder(root, baseHref);
  if (blocks.length === 0) {
    const fallback = cleanXPageTitle(documentLike.title ?? "");
    return fallback;
  }
  // Every block is already normalized. Do not collapse repeated spaces here:
  // fenced code blocks rely on indentation (for example directory trees).
  return blocks.join("\n\n").replace(/\r\n/g, "\n").trim();
}

/**
 * Collect X prose + media in document order.
 *
 * Regular posts expose tweetText/tweetPhoto semantic nodes. X long-form articles
 * instead put their prose inside twitterArticleReadView while keeping media as
 * tweetPhoto nodes. Both paths must emit from one tree-order walk; rebuilding the
 * body from "all prose" plus "all photos" destroys the source layout.
 */
export function collectXStatusBlocksInOrder(root: Element, baseHref: string): string[] {
  const blocks: string[] = [];
  const seenMedia = new Map<string, { href: string; rank: number }>();
  const textChunks: string[] = [];

  const emitMedia = (mediaRoot: Element) => {
    const tag = mediaRoot.tagName.toLowerCase();
    const candidates =
      tag === "img" || tag === "video"
        ? [mediaRoot]
        : Array.from(mediaRoot.querySelectorAll("img, video[poster]"));
    candidates.forEach((media) => {
      const href =
        (media.tagName.toLowerCase() === "img" ? resolveResponsiveImageURL(media, baseHref) : null)
        || absoluteUrl(
          media.getAttribute("data-src")
            || media.getAttribute("data-original")
            || media.getAttribute("src")
            || media.getAttribute("poster")
            || "",
          baseHref,
        );
      // 视频封面不进正文：视频本体由 App 换直链存下来，封面只会重复一遍画面。
      if (!href || isXProfileChromeImageURL(href) || isXVideoThumbnailURL(href)) return;
      const key = xMediaDedupeKey(href);
      const rank = xMediaSizeRank(href);
      const prev = seenMedia.get(key);
      if (prev && prev.rank > rank) return;
      if (prev) {
        const marker = `![](${prev.href})`;
        const idx = blocks.indexOf(marker);
        if (idx >= 0) blocks[idx] = `![](${href})`;
      } else {
        blocks.push(`![](${href})`);
      }
      seenMedia.set(key, { href, rank });
    });
  };

  const appendProse = (raw: string) => {
    const prose = formatXPostProse(raw);
    const key = prose.replace(/\s+/g, " ").trim();
    if (key.length < 1 || textChunks.includes(key)) return;
    textChunks.push(key);
    blocks.push(prose);
  };

  const appendMarkdownBlock = (markdown: string, plainText = markdown) => {
    const cleaned = markdown.trim();
    const key = plainText.replace(/\s+/g, " ").trim();
    if (!cleaned || !key || textChunks.includes(key)) return;
    textChunks.push(key);
    blocks.push(cleaned);
  };

  const appendCodeBlock = (container: Element) => {
    const pre = container.tagName.toLowerCase() === "pre" ? container : container.querySelector("pre");
    const code = pre?.querySelector("code") ?? pre;
    const raw = (code?.textContent ?? "").replace(/\r\n/g, "\n").replace(/^\n|\n+$/g, "");
    if (!raw) return;
    const language = (code?.getAttribute("class") ?? "").match(/(?:^|\s)language-([A-Za-z0-9_+-]+)/)?.[1] ?? "";
    const longestBackticks = Math.max(0, ...(raw.match(/`+/g) ?? []).map((run) => run.length));
    const fence = "`".repeat(Math.max(3, longestBackticks + 1));
    appendMarkdownBlock(`${fence}${language}\n${raw}\n${fence}`, raw);
  };

  const walkRichArticleInOrder = (articleRoot: Element) => {
    const proseParts: string[] = [];
    const flushProse = () => {
      const raw = proseParts.join("");
      proseParts.length = 0;
      appendProse(raw);
    };
    const walk = (node: Node): void => {
      if (node.nodeType === 3) {
        proseParts.push((node.textContent ?? "").replace(/\u00a0/g, " "));
        return;
      }
      if (node.nodeType !== 1) return;
      const el = node as Element;
      const tag = el.tagName.toLowerCase();
      const testId = el.getAttribute("data-testid") ?? "";
      if (testId === "tweetPhoto" || testId === "videoPlayer" || tag === "img") {
        flushProse();
        emitMedia(el);
        return;
      }
      if (tag === "a") {
        if (el.querySelector?.("img")) {
          flushProse();
          emitMedia(el);
          return;
        }
        const linkParts: string[] = [];
        const collectLinkText = (child: Node): void => {
          if (child.nodeType === 3) linkParts.push((child.textContent ?? "").replace(/\u00a0/g, " "));
          else if (child.nodeType === 1) Array.from(child.childNodes ?? []).forEach(collectLinkText);
        };
        Array.from(el.childNodes ?? []).forEach(collectLinkText);
        const formatted = formatXExpandedLink(el, linkParts.join(""));
        if (formatted) proseParts.push(formatted);
        return;
      }
      if (testId === "markdown-code-block") {
        flushProse();
        appendCodeBlock(el);
        return;
      }
      if (testId === "twitter-article-title" || /^h[1-6]$/.test(tag)) {
        flushProse();
        const heading = formatXPostProse(el.textContent ?? "").replace(/\s+/g, " ").trim();
        const level = testId === "twitter-article-title" ? 1 : Number(tag[1]);
        appendMarkdownBlock(`${"#".repeat(level)} ${heading}`, heading);
        return;
      }
      if (tag === "pre") {
        flushProse();
        appendCodeBlock(el);
        return;
      }
      if (tag === "blockquote") {
        flushProse();
        const quote = formatXPostProse(el.textContent ?? "");
        appendMarkdownBlock(
          quote
            .split("\n")
            .map((line) => (line.trim() ? `> ${line}` : ">"))
            .join("\n"),
          quote,
        );
        return;
      }
      if (tag === "ul" || tag === "ol") {
        const items = Array.from(el.children ?? el.childNodes ?? [])
          .filter((child) => (child as Node).nodeType === 1 && ((child as Element).tagName ?? "").toLowerCase() === "li") as Element[];
        if (items.length > 0) {
          flushProse();
          const lines = items.map((item, index) => {
            const prefix = tag === "ol" ? `${index + 1}.` : "-";
            return `${prefix} ${extractXTextWithBreaks(item).replace(/\s+/g, " ").trim()}`;
          });
          appendMarkdownBlock(lines.join("\n"), lines.join(" "));
          return;
        }
      }
      if (
        testId === "User-Name" ||
        tag === "script" ||
        tag === "style" ||
        tag === "noscript" ||
        tag === "template" ||
        tag === "button" ||
        tag === "time" ||
        tag === "svg"
      ) {
        return;
      }
      if (tag === "br") {
        proseParts.push("\n");
        return;
      }
      const block =
        tag === "div" ||
        tag === "p" ||
        tag === "section" ||
        tag === "li";
      if (block) proseParts.push("\n");
      Array.from(el.childNodes).forEach((child) => walk(child));
      if (block) proseParts.push("\n");
    };
    walk(articleRoot);
    flushProse();
  };

  const quotedFrames = root.tagName.toLowerCase() === "article" ? findXQuotedTweetFrames(root) : [];

  // X long-form posts have no tweetText nodes. Legacy X wraps them in
  // `twitterArticleReadView`; 2026-12 Tailwind/Base-UI X renders semantic
  // `<h1>` + `<h3>` + `<ol>` + `<img>` directly inside the `<h1>`'s parent container.
  const newXArticleContainer = (() => {
    const h1 = Array.from(root.querySelectorAll("h1"))
      .find((node) => !isWithinAnyElement(node, quotedFrames));
    if (!h1) return null;
    const parent = h1.parentNode;
    if (!parent || parent.nodeType !== 1 || parent === root) return null;
    return parent as Element;
  })();
  const richArticle =
    root.querySelector("[data-testid='twitterArticleReadView']")
    ?? newXArticleContainer;
  if (richArticle) {
    walkRichArticleInOrder(richArticle);
    // The read view appends a Premium upsell row and a reading-time badge;
    // both are page chrome, not the author's prose.
    const kept = dropXArticleUpsellBlocks(blocks);
    prependXArticleCoverIfMissing(kept, root, richArticle, baseHref);
    if (kept.length > 0) return kept;
  }

  const legacyNodes = Array.from(
    root.querySelectorAll(
      "[data-testid='tweetText'], [data-testid='tweetPhoto'], [data-testid='videoPlayer']",
    ),
  ).filter((node) => !isWithinAnyElement(node, quotedFrames));

  if (legacyNodes.length > 0) {
    for (const node of legacyNodes) {
      const testId = node.getAttribute("data-testid") ?? "";
      if (testId === "tweetText") {
        appendProse(extractXTextWithBreaks(node));
        continue;
      }
      if (testId === "tweetPhoto" || testId === "videoPlayer") emitMedia(node);
    }
  } else if (root.tagName.toLowerCase() !== "html") {
    // 2026-12 X Tailwind/Base-UI frontend: walk outer tweet prose (`div[lang]`)
    // and post media (`a[href*='/photo/']`, `a[data-engagement-action='media']`,
    // `img`, `video`) in document order while skipping quoted frames and UI chrome.
    const walkNewXPost = (node: Node): void => {
      if (node.nodeType !== 1) return;
      const el = node as Element;
      if (quotedFrames.includes(el)) return;
      const tag = (el.tagName ?? "").toLowerCase();
      if (
        tag === "script"
        || tag === "style"
        || tag === "noscript"
        || tag === "template"
        || tag === "button"
        || tag === "svg"
        || tag === "nav"
      ) {
        return;
      }
      if (
        el.getAttribute("role") === "group"
        || el.getAttribute("data-post-avatar") !== null
        || el.getAttribute("data-anchor-to-hovered-child") !== null
      ) {
        return;
      }
      if (tag === "div" && el.getAttribute("lang")) {
        appendProse(extractXTextWithBreaks(el));
        return;
      }
      if (
        (tag === "a" && (
          /\/photo\/\d+/u.test(el.getAttribute("href") ?? "")
          || el.getAttribute("data-engagement-action") === "media"
        ))
        || tag === "video"
        || (tag === "img" && /pbs\.twimg\.com\/media\//iu.test(el.getAttribute("src") ?? el.getAttribute("srcset") ?? ""))
      ) {
        emitMedia(el);
        return;
      }
      Array.from(el.childNodes ?? []).forEach(walkNewXPost);
    };
    walkNewXPost(root);
  }

  for (const quoteFrame of quotedFrames) {
    const quoteBlock = buildXQuotedTweetMarkdown(quoteFrame, baseHref);
    if (quoteBlock) blocks.push(quoteBlock);
  }

  // 帖子还没渲染出来时 root 是整个文档：刮下来只有导航、推荐和 <head> 里的样式，
  // 不如交给调用方退回标签页标题。
  if (!textChunks.length && quotedFrames.length === 0 && root.tagName.toLowerCase() !== "html") {
    const scrubbed = scrubXArticleChrome(root.cloneNode(true) as Element);
    const scrubProse = formatXPostProse(extractXTextWithBreaks(scrubbed));
    const scrubKey = scrubProse.replace(/\s+/g, " ").trim();
    if (scrubKey.length >= 2 && !/^@?[A-Za-z0-9_]{1,15}$/.test(scrubKey)) {
      blocks.unshift(scrubProse);
    }
  }

  return blocks;
}

function buildXQuotedTweetMarkdown(quoteFrame: Element, baseHref: string): string | null {
  const author = parseXAuthor(quoteFrame, []);
  const published = parseXQuotedDateLabel(quoteFrame);
  const headerAuthor = [author, published].filter(Boolean).join(" · ");
  const rawHref =
    quoteFrame.getAttribute("data-href")?.trim()
    || Array.from(quoteFrame.querySelectorAll("a[href*='/status/']"))
      .map((anchor) => anchor.getAttribute("href")?.trim() ?? "")
      .find(Boolean)
    || "";
  const cleanStatusPath = rawHref.replace(/\/(?:photo|video|analytics|quotes|retweets|likes)(?:\/.*)?$/iu, "");
  const quotedURL = cleanStatusPath ? (absoluteUrl(cleanStatusPath, baseHref) ?? "") : "";

  const innerBlocks: string[] = [];
  const seenText: string[] = [];
  const seenPhotos = new Set<string>();

  const proseNodes = [
    ...Array.from(quoteFrame.querySelectorAll("[data-testid='tweetText']")),
    ...Array.from(quoteFrame.querySelectorAll("div[lang]")),
  ];
  for (const node of proseNodes) {
    const prose = formatXPostProse(extractXTextWithBreaks(node));
    const key = prose.replace(/\s+/gu, " ").trim();
    if (!key || seenText.includes(key)) continue;
    seenText.push(key);
    innerBlocks.push(prose);
  }

  for (const img of Array.from(quoteFrame.querySelectorAll("img"))) {
    const href = resolveResponsiveImageURL(img, baseHref)
      || absoluteUrl(img.getAttribute("src") ?? "", baseHref);
    if (!href || isXProfileChromeImageURL(href) || isXVideoThumbnailURL(href)) continue;
    const dedupe = xMediaDedupeKey(href);
    if (seenPhotos.has(dedupe)) continue;
    seenPhotos.add(dedupe);
    innerBlocks.push(`![](${href})`);
  }

  if (innerBlocks.length === 0) return null;
  const esc = (value: string) => value.replace(/"/gu, "'").replace(/\s+/gu, " ").trim();
  const attrs = [
    headerAuthor ? `author="${esc(headerAuthor)}"` : "",
    quotedURL ? `url="${esc(quotedURL)}"` : "",
  ].filter(Boolean).join(" ");
  return `<!--LDQUOTE${attrs ? ` ${attrs}` : ""}-->\n${innerBlocks.join("\n\n")}\n<!--/LDQUOTE-->`;
}

function parseXQuotedDateLabel(quoteFrame: Element): string | undefined {
  const timeEl = quoteFrame.querySelector("time");
  const timeText = timeEl?.textContent?.replace(/\s+/gu, " ").trim();
  if (timeText) return timeText;
  for (const trigger of Array.from(quoteFrame.querySelectorAll("[data-base-ui-tooltip-trigger]"))) {
    const label = (trigger.textContent ?? "").replace(/\s+/gu, " ").trim();
    if (/^(?:\d{4}年)?\d{1,2}月\d{1,2}日$|^(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}(?:,\s*\d{4})?$|^\d+\s*(?:秒|分钟|小时|天|s|m|h|d)$/iu.test(label)) {
      return label;
    }
  }
  return undefined;
}

// The read-view upsell renders as one merged block or as two separate
// blocks ("想发布自己的文章？" + "升级为 Premium"); new X Articles also emit
// a standalone reading-time badge ("2 分钟阅读" / "3 min read") under the H1.
const X_ARTICLE_UPSELL_PATTERN =
  /^(?:想发布自己的文章[？?]?(?:\s*升级为\s*Premium。?)?|升级为\s*Premium。?|Want to publish your own Articles\??(?:\s*Upgrade to Premium\.?)?|Upgrade to Premium\.?|\d+\s*(?:分钟阅读|min(?:s|utes)?\s*read))$/iu;

function dropXArticleUpsellBlocks(blocks: string[]): string[] {
  return blocks.filter((block) => !X_ARTICLE_UPSELL_PATTERN.test(block.replace(/\s+/g, " ").trim()));
}

/**
 * X Article 封面经常在阅读区外：英雄图、og:image，或不在 twitterArticleReadView
 * 里的 tweetPhoto。阅读区树序走不到它们，正文就会从第一段字开始、封面丢失。
 */
function prependXArticleCoverIfMissing(
  blocks: string[],
  root: Element,
  readView: Element,
  baseHref: string,
): void {
  const cover = firstXArticleCoverURL(root, readView, baseHref);
  if (!cover) return;
  const key = xMediaDedupeKey(cover);
  if (blocks.some((block) => block.includes(cover) || block.includes(key))) return;
  blocks.unshift(`![](${cover})`);
}

function firstXArticleCoverURL(root: Element, readView: Element, baseHref: string): string | null {
  const outside = Array.from(root.querySelectorAll("[data-testid='tweetPhoto'], img"))
    .filter((node) => !readView.contains(node));
  for (const node of outside) {
    const href = xPhotoURLFromNode(node, baseHref);
    if (href) return href;
  }
  const documentLike = root.ownerDocument;
  const og = documentLike
    ?.querySelector("meta[property='og:image']")
    ?.getAttribute("content")
    ?.trim();
  if (!og) return null;
  const href = absoluteUrl(og, baseHref);
  if (!href || isXProfileChromeImageURL(href) || isXVideoThumbnailURL(href)) return null;
  try {
    const host = new URL(href).hostname.toLowerCase();
    if (host !== "pbs.twimg.com" && !host.endsWith(".pbs.twimg.com")) return null;
  } catch {
    return null;
  }
  return href;
}

function xPhotoURLFromNode(node: Element, baseHref: string): string | null {
  const images = node.tagName.toLowerCase() === "img"
    ? [node]
    : Array.from(node.querySelectorAll("img"));
  for (const image of images) {
    const href = resolveResponsiveImageURL(image, baseHref);
    if (!href || isXProfileChromeImageURL(href) || isXVideoThumbnailURL(href)) continue;
    return href;
  }
  return null;
}

function formatXExpandedLink(anchor: Element, rawLabel: string): string {
  const label = rawLabel.replace(/\s+/gu, " ").trim();
  if (!label) return "";
  const titleAttr = (anchor.getAttribute?.("title") ?? "").trim();
  const hrefAttr = (anchor.getAttribute?.("href") ?? "").trim();
  const expanded = /^https?:\/\//iu.test(titleAttr)
    ? titleAttr
    : /^https?:\/\//iu.test(hrefAttr)
      ? hrefAttr
      : "";
  if (!expanded) return label;
  let visible = label;
  if (!/^https?:\/\/t\.co\//iu.test(expanded)) {
    const looksTruncatedURL = /[…]$|\.\.\.$/u.test(label)
      || /^(?:https?:\/\/)?[a-z0-9.-]+\.[a-z]{2,}(?:\/\S*)?$/iu.test(label);
    if (looksTruncatedURL) {
      const cleaned = expanded.replace(/^https?:\/\/(?:www\.)?/iu, "").replace(/\/$/u, "");
      visible = cleaned.length <= 76 ? cleaned : `${cleaned.slice(0, 73)}…`;
    }
  }
  const safeLabel = visible.replace(/[[\]]/gu, "").trim();
  return safeLabel ? `[${safeLabel}](${expanded})` : expanded;
}

/** Prefer real line breaks from the DOM; preserve expanded external links; soft-wrap Chinese walls when X gives one blob. */
export function extractXTextWithBreaks(root: Element): string {
  const parts: string[] = [];
  const walk = (node: {
    nodeType: number;
    textContent?: string | null;
    tagName?: string;
    childNodes?: ArrayLike<Node>;
  }): void => {
    if (node.nodeType === 3) {
      parts.push((node.textContent ?? "").replace(/\u00a0/g, " "));
      return;
    }
    if (node.nodeType !== 1) return;
    const el = node as Element;
    const tag = el.tagName.toLowerCase();
    if (tag === "br") {
      parts.push("\n");
      return;
    }
    if (tag === "img" || tag === "svg" || tag === "button" || tag === "time") return;
    // 不给人看的节点：样式表、脚本等的文字是代码（2026-09-29 X 帖子摘录出现 `input::placeholder {…}`）。
    if (tag === "style" || tag === "script" || tag === "noscript" || tag === "template" || tag === "head") return;
    if (tag === "a") {
      if (el.querySelector?.("img")) return;
      const anchorParts: string[] = [];
      const collectText = (child: Node): void => {
        if (child.nodeType === 3) anchorParts.push((child.textContent ?? "").replace(/\u00a0/gu, " "));
        else if (child.nodeType === 1) Array.from(child.childNodes ?? []).forEach(collectText);
      };
      Array.from(el.childNodes ?? []).forEach(collectText);
      const formatted = formatXExpandedLink(el, anchorParts.join(""));
      if (formatted) parts.push(formatted);
      return;
    }
    const block = tag === "p" || tag === "div" || tag === "li" || tag === "blockquote" || /^h[1-6]$/.test(tag);
    if (block) parts.push("\n");
    Array.from(el.childNodes).forEach((child) => walk(child));
    if (block) parts.push("\n");
  };
  walk(root);
  return parts.join("");
}

/** Turn a raw X text blob into readable markdown paragraphs. */
export function formatXPostProse(raw: string): string {
  let value = raw.replace(/\r\n/g, "\n").replace(/[ \t]+\n/g, "\n").trim();
  if (!value) return "";
  // Collapse spaces inside lines but keep intentional breaks.
  value = value
    .split("\n")
    .map((line) => line.replace(/[ \t\u00a0]+/g, " ").trim())
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();

  const lineCount = value.split("\n").filter((l) => l.trim()).length;
  if (lineCount <= 1 && /[。！？；]/.test(value)) {
    // X often delivers long posts as one line — restore sentence / section breaks.
    value = value
      .replace(/([。！？])(?=["”」』]?)/g, "$1\n\n")
      .replace(/(?=[（(]?[一二三四五六七八九十百]+[、．.])/g, "\n\n")
      .replace(/(?=\d+[.、．]\s*)/g, "\n")
      .replace(/\n{3,}/g, "\n\n")
      .trim();
  }
  return value;
}

function clipAtWordBoundary(value: string, limit: number): string {
  const chars = [...value];
  if (chars.length <= limit) return value.trim();
  const isAsciiWord = (ch: string | undefined) => Boolean(ch && /[A-Za-z0-9_.-]/u.test(ch));
  let end = limit;
  if (isAsciiWord(chars[limit - 1]) && isAsciiWord(chars[limit])) {
    let cursor = limit - 1;
    while (cursor >= Math.floor(limit / 2) && isAsciiWord(chars[cursor])) {
      cursor -= 1;
    }
    if (cursor >= Math.floor(limit / 2)) {
      end = cursor + 1;
    }
  }
  const clipped = chars.slice(0, end).join("").replace(/[\s.…]+$/u, "").trim();
  return `${clipped}…`;
}

/** Short list/reading title — never the whole post wall, and never cutting an English word in half. */
export function formatXDisplayTitle(postText: string, pageOrTabTitle = ""): string {
  const fromTab = cleanXPageTitle(pageOrTabTitle);
  if (fromTab && fromTab.length <= 48) return fromTab;

  const prose = postText
    .replace(/\[([^\]]+)\]\([^)]+\)/gu, "$1")
    .replace(/\s+/g, " ")
    .trim();
  if (!prose) return fromTab;

  // Prefer first sentence when punctuation exists.
  const sentence = prose.match(/^.{4,48}?[。！？!?]/u)?.[0];
  if (sentence && sentence.length >= 4 && sentence.length <= 48) {
    return sentence.replace(/[。！？!?]$/u, "").trim() || sentence;
  }

  // No punctuation between hook and body (common on X): take a short prefix.
  // Prefer breaking before “昨天/我把/今天/分享” style continuations when early.
  const soft = prose.match(
    /^(.{8,36}?)(?=昨天|今天|刚才|之前|我把|我们|很多|首先|一、|1[.、]|GitHub|http)/u,
  );
  if (soft?.[1]) return soft[1].trim();

  return prose.length > 36 ? clipAtWordBoundary(prose, 36) : prose;
}

function firstProseFromMarkdown(markdown: string): string {
  const withoutQuotes = markdown.replace(/<!--LDQUOTE[\s\S]*?<!--\/LDQUOTE-->/gu, "");
  for (const line of withoutQuotes.split("\n")) {
    const t = line.trim();
    if (!t || t.startsWith("![") || t.startsWith("<!--") || /^`{3,}/.test(t) || t === "---") continue;
    if (/^(author|published|likes|replies|reposts|comments|shares|collects|views):/i.test(t)) continue;
    return t.replace(/^#{1,6}\s+/, "");
  }
  // Multi-line first paragraph
  const withoutImages = withoutQuotes
    .split("\n")
    .filter((l) => !l.trim().startsWith("![") && !l.trim().startsWith("<!--"))
    .join("\n");
  return withoutImages.replace(/^---[\s\S]*?---\n*/, "").trim();
}

/** Strip author row, timestamps, action bars, quoted frames, and media so remaining text is the post. */
function scrubXArticleChrome(root: Element): Element {
  root
    .querySelectorAll(
      "[data-testid='User-Name'],[data-testid='tweetPhoto'],[data-testid='videoPlayer']," +
        "[data-testid='card.wrapper'],[data-testid='like'],[data-testid='unlike']," +
        "[data-testid='reply'],[data-testid='retweet'],[data-testid='unretweet']," +
        "[data-testid='bookmark'],[data-post-avatar],[data-anchor-to-hovered-child]," +
        "[data-slot='embedded-tweet-frame'],[data-testid='quoteTweet'],time,button,svg",
    )
    .forEach((node) => node.remove());
  root.querySelectorAll("[role='group']").forEach((node) => node.remove());
  root.querySelectorAll("a[href*='/status/']").forEach((node) => node.remove());
  root.querySelectorAll("img").forEach((img) => {
    const src = img.getAttribute("src") ?? "";
    if (isXProfileChromeImageURL(src) || src.includes("profile_images")) img.remove();
  });
  return root;
}

/**
 * Browser tab titles for X status pages often look like:
 * - `X 上的 Name：“quote” / X`
 * - `Name on X: "quote" / X`
 */
export function cleanXPageTitle(raw: string): string {
  let value = raw.replace(/\s+/g, " ").trim();
  if (!value) return "";
  // Browser tabs prefix unread counts ("(1) X"); they are chrome, not title.
  value = value.replace(/^[（(]\d+\+?[)）]\s*/u, "").trim();
  value = value.replace(/\s*\/\s*X\s*$/iu, "").trim();
  value = value.replace(/^X\s*上的\s+.+?[:：]\s*/u, "").trim();
  value = value.replace(/^.+?\s+on\s+X\s*[:：]\s*/iu, "").trim();
  value = value.replace(/^[\s"'“”«»「『]+|[\s"'“”«»」』]+$/gu, "").trim();
  if (!value || /^x$/i.test(value) || /^@?[A-Za-z0-9_]{1,15}$/.test(value)) return "";
  // Tab titles should stay short hooks, not full posts. Cut at sentence
  // punctuation or word boundary — never split an English word in half.
  if (value.length > 48) {
    const sentence = value.match(/^(.{4,48}?)[。！？!?]/u);
    if (sentence?.[1]) return sentence[1].trim();
    return clipAtWordBoundary(value, 36);
  }
  return value;
}

/** True when capture body has no prose — only YAML / image markers. */
export function captureBodyLacksProse(markdown: string): boolean {
  const withoutYaml = markdown.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n?/, "");
  for (const line of withoutYaml.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    if (trimmed.startsWith("![") && trimmed.includes("](")) continue;
    if (/^https?:\/\//i.test(trimmed)) continue;
    return false;
  }
  return true;
}

/**
 * Normalize X capture titles after extraction / inject tab-title prose only when
 * the body is image-only. Never turn the whole post into the list title.
 */
export function enrichXCaptureWithTitleFallback(
  page: ExtractedPage,
  tabTitle?: string | null,
): ExtractedPage {
  if (!isXStatusURL(page.url)) return page;

  const bodyProse = firstProseFromMarkdown(page.text.replace(/^---[\s\S]*?---\n*/, ""));
  let next = page;

  if (captureBodyLacksProse(page.text)) {
    const cleaned =
      cleanXPageTitle(tabTitle ?? "") ||
      cleanXPageTitle(page.title) ||
      "";
    if (cleaned) {
      const text = injectProseAfterFrontmatter(page.text, cleaned);
      next = { ...page, text, characterCount: [...text].length };
    }
  }

  const title = formatXDisplayTitle(
    firstProseFromMarkdown(next.text.replace(/^---[\s\S]*?---\n*/, "")) || bodyProse,
    tabTitle || page.title,
  );
  if (title) {
    next = { ...next, title };
  }
  return next;
}

function injectProseAfterFrontmatter(markdown: string, prose: string): string {
  const normalized = markdown.replace(/\r\n/g, "\n");
  if (normalized.startsWith("---\n")) {
    const end = normalized.indexOf("\n---", 4);
    if (end !== -1) {
      const header = normalized.slice(0, end + 4);
      const rest = normalized.slice(end + 4).replace(/^\n+/, "");
      // Avoid duplicating the same hook already present as the first prose line.
      if (rest.replace(/\s+/g, " ").includes(prose.slice(0, Math.min(20, prose.length)))) {
        return `${header}\n\n${rest}`.trim();
      }
      return `${header}\n\n${prose}\n\n${rest}`.trim();
    }
  }
  return `${prose}\n\n${normalized}`.trim();
}

/** pbs.twimg.com/media/ID?... → ID; otherwise full URL. */
export function xMediaDedupeKey(href: string): string {
  try {
    const url = new URL(href);
    const match = url.pathname.match(/\/media\/([^/]+)/i);
    if (match?.[1]) return match[1].replace(/\.(jpg|jpeg|png|webp|gif)$/i, "");
    return `${url.origin}${url.pathname}`;
  } catch {
    return href;
  }
}

function xMediaSizeRank(href: string): number {
  try {
    const name = new URL(href).searchParams.get("name")?.toLowerCase() ?? "";
    if (name === "large" || name === "orig" || name === "4096x4096") return 40;
    if (name === "medium") return 30;
    if (name === "small") return 20;
    if (name === "thumb" || name === "120x120") return 10;
    return 25;
  } catch {
    return 0;
  }
}

/** Avatar / default-profile CDN — never treat as post media. */
export function isXProfileChromeImageURL(href: string): boolean {
  try {
    const path = new URL(href).pathname.toLowerCase();
    const full = href.toLowerCase();
    if (full.includes("profile_images") || full.includes("default_profile")) return true;
    if (/_(?:normal|bigger|mini|x96|400x400)\./.test(path)) return true;
    return false;
  } catch {
    return false;
  }
}

/**
 * X 视频的封面帧：`video[poster]` 与 `*_video_thumb/` 路径都是同一段视频的
 * 静止画面。桌面 App 现在能换回真实直链并把视频本体存下来，正文里再塞一张
 * 封面就成了重复内容（帖子本身也不显示它）。
 */
export function isXVideoThumbnailURL(href: string): boolean {
  try {
    const path = new URL(href).pathname.toLowerCase();
    return /\/(?:amplify_video_thumb|ext_tw_video_thumb|tweet_video_thumb)\//.test(path);
  } catch {
    return false;
  }
}

export function resolveXStatusMetadata(
  documentLike: Document,
  article: Element | null = null,
): {
  author?: string;
  published?: string;
  likes?: string;
  replies?: string;
  reposts?: string;
  collects?: string;
  views?: string;
} {
  const scope = article ?? documentLike;
  const quotedFrames = article ? findXQuotedTweetFrames(article) : [];
  const metadata: {
    author?: string;
    published?: string;
    likes?: string;
    replies?: string;
    reposts?: string;
    collects?: string;
    views?: string;
  } = {};

  const author = parseXAuthor(scope, quotedFrames);
  if (author) metadata.author = author;

  const published = parseXPublished(scope, quotedFrames, documentLike.location?.href);
  if (published) metadata.published = published;

  const engagement = parseXEngagement(scope, quotedFrames);
  if (engagement.likes) metadata.likes = engagement.likes;
  if (engagement.replies) metadata.replies = engagement.replies;
  if (engagement.reposts) metadata.reposts = engagement.reposts;
  if (engagement.collects) metadata.collects = engagement.collects;
  if (engagement.views) metadata.views = engagement.views;

  return metadata;
}

const X_RESERVED_PATHS = new Set([
  "home",
  "explore",
  "search",
  "i",
  "settings",
  "messages",
  "notifications",
  "compose",
  "login",
  "signup",
  "intent",
  "hashtag",
  "share",
]);

function parseXAuthor(scope: ParentNode, excludedFrames: readonly Element[] = []): string | undefined {
  const userName = Array.from(scope.querySelectorAll("[data-testid='User-Name']"))
    .find((node) => !isWithinAnyElement(node, excludedFrames));

  let display: string | undefined;
  let handle: string | undefined;

  const absorbLinks = (links: readonly Element[]) => {
    for (const link of links) {
      const href = (link.getAttribute("href") ?? "").trim();
      const pathMatch = href.match(/^\/@?([A-Za-z0-9_]{1,15})(?:\/|$|\?)/);
      const pathHandle = pathMatch?.[1];
      if (pathHandle && !X_RESERVED_PATHS.has(pathHandle.toLowerCase())) {
        handle = handle || pathHandle;
      }
      const label = (link.textContent ?? "").replace(/\s+/g, " ").trim();
      if (!label) continue;
      if (label.startsWith("@") && label.length > 1) {
        handle = label.slice(1).replace(/[^A-Za-z0-9_]/g, "") || handle;
        continue;
      }
      // Display name is usually the first non-@ link text; skip pure timestamps.
      if (!/^\d/.test(label) && !/^(·|•)$/.test(label) && label.length <= 80) {
        if (!display) display = label;
      }
    }
  };

  if (userName) {
    absorbLinks(Array.from(userName.querySelectorAll("a[href]")));
    if (!display && !handle) {
      const raw = (userName.textContent ?? "").replace(/\s+/g, " ").trim();
      if (raw) {
        const at = raw.match(/@([A-Za-z0-9_]{1,15})/);
        if (at) handle = at[1];
        const beforeAt = raw.split("@")[0]?.trim();
        if (beforeAt && beforeAt.length >= 1 && beforeAt.length <= 80) display = beforeAt;
      }
    }
  } else {
    // 2026-12 X Tailwind/Base-UI frontend: author block sits inside
    // `[data-anchor-to-hovered-child]` (links on main posts, plain text spans on quoted cards).
    const hoverHeader = Array.from(scope.querySelectorAll("[data-anchor-to-hovered-child]"))
      .find((node) => !isWithinAnyElement(node, excludedFrames));
    if (hoverHeader) {
      absorbLinks(Array.from(hoverHeader.querySelectorAll("a[href]")));
      if (!display || !handle) {
        for (const leaf of Array.from(hoverHeader.querySelectorAll("div, span"))) {
          const hasElementChild = Array.from(leaf.childNodes ?? []).some((child) => child.nodeType === 1);
          if (hasElementChild) continue;
          const label = (leaf.textContent ?? "").replace(/\s+/gu, " ").trim();
          if (!label || label === "认证账号" || /^(·|•)$/u.test(label)) continue;
          if (/^@[A-Za-z0-9_]{1,15}$/u.test(label)) {
            handle = handle || label.slice(1);
          } else if (!display && !/^\d/u.test(label) && label.length <= 80) {
            display = label;
          }
        }
      }
    }
  }

  if (display && handle) return `${display} (@${handle})`;
  if (handle) return `@${handle}`;
  if (display) return display;
  return undefined;
}

export function normalizeXTimestampText(raw: string): string | undefined {
  const cleaned = raw.replace(/\s+/gu, " ").replace(/[·•]+$/u, "").trim();
  if (!cleaned) return undefined;
  // "11:58 · 2026年12月27日" or "下午3:05 · 2026年12月27日"
  const cn = cleaned.match(
    /^(?:(上午|下午|凌晨|中午|晚上)\s*)?(\d{1,2}):(\d{2})\s*[·•]\s*(\d{4})年(\d{1,2})月(\d{1,2})日/u,
  );
  if (cn) {
    const [, period, hRaw, mRaw, y, mo, d] = cn;
    let hour = Number(hRaw);
    if ((period === "下午" || period === "晚上") && hour < 12) hour += 12;
    if (period === "凌晨" && hour === 12) hour = 0;
    const pad = (n: number | string) => String(n).padStart(2, "0");
    return `${y}-${pad(mo!)}-${pad(d!)} ${pad(hour)}:${pad(mRaw!)}`;
  }
  // "11:58 AM · Dec 27, 2026"
  const en = cleaned.match(
    /^(\d{1,2}):(\d{2})\s*(AM|PM)?\s*[·•]\s*([A-Za-z]{3,9})\s+(\d{1,2}),\s*(\d{4})/iu,
  );
  if (en) {
    const months: Record<string, string> = {
      jan: "01", feb: "02", mar: "03", apr: "04", may: "05", jun: "06",
      jul: "07", aug: "08", sep: "09", oct: "10", nov: "11", dec: "12",
    };
    const [, hRaw, mRaw, ampm, monRaw, dRaw, y] = en;
    const mo = months[monRaw!.slice(0, 3).toLowerCase()];
    if (mo) {
      let hour = Number(hRaw);
      if (ampm?.toUpperCase() === "PM" && hour < 12) hour += 12;
      if (ampm?.toUpperCase() === "AM" && hour === 12) hour = 0;
      const pad = (n: number | string) => String(n).padStart(2, "0");
      return `${y}-${mo}-${pad(dRaw!)} ${pad(hour)}:${pad(mRaw!)}`;
    }
  }
  const cnDateOnly = cleaned.match(/^(\d{4})年(\d{1,2})月(\d{1,2})日$/u);
  if (cnDateOnly) {
    const pad = (n: string) => n.padStart(2, "0");
    return `${cnDateOnly[1]}-${pad(cnDateOnly[2]!)}-${pad(cnDateOnly[3]!)}`;
  }
  return cleaned;
}

function parseXPublished(
  scope: ParentNode,
  excludedFrames: readonly Element[] = [],
  pageHref?: string,
): string | undefined {
  const time = Array.from(scope.querySelectorAll("time[datetime]"))
    .find((node) => !isWithinAnyElement(node, excludedFrames));
  const value = time?.getAttribute("datetime")?.trim();
  if (value && value.length > 0) return value;

  const targetID = xStatusIDFromHref(pageHref);
  const statusLinks = Array.from(scope.querySelectorAll("a[href*='/status/']"))
    .filter((anchor) => !isWithinAnyElement(anchor, excludedFrames));
  for (const link of statusLinks) {
    const href = (link.getAttribute("href") ?? "").split("?")[0]?.trim() ?? "";
    if (!/\/status(?:es)?\/\d+\/?$/iu.test(href)) continue;
    if (targetID && xStatusIDFromHref(href) !== targetID && statusLinks.length > 1) continue;
    const label = (link.textContent ?? "").replace(/\s+/gu, " ").trim();
    if (!label) continue;
    const normalized = normalizeXTimestampText(label);
    if (normalized) return normalized;
  }
  return undefined;
}

/**
 * Only accept stable aria-label / analytics counts. Unknown / non-numeric chrome
 * is ignored (never dumped into the body).
 */
function parseXEngagement(
  scope: ParentNode,
  excludedFrames: readonly Element[] = [],
): {
  likes?: string;
  replies?: string;
  reposts?: string;
  collects?: string;
  views?: string;
} {
  const out: {
    likes?: string;
    replies?: string;
    reposts?: string;
    collects?: string;
    views?: string;
  } = {};
  const like =
    parseAriaCount(scope, "[data-testid='like'], [data-testid='unlike']", /like|点赞|喜欢|赞/iu, excludedFrames)
    || parseNewXActionBarCount(scope, /like|点赞|喜欢|赞/iu, excludedFrames);
  const reply =
    parseAriaCount(scope, "[data-testid='reply']", /repl(?:y|ies)|回复|回应/iu, excludedFrames)
    || parseNewXActionBarCount(scope, /repl(?:y|ies)|回复|回应/iu, excludedFrames);
  const repost =
    parseAriaCount(
      scope,
      "[data-testid='retweet'], [data-testid='unretweet']",
      /repost|retweet|转帖|转发|转推/iu,
      excludedFrames,
    )
    || parseNewXActionBarCount(scope, /repost|retweet|转帖|转发|转推/iu, excludedFrames);
  const collects =
    parseAriaCount(
      scope,
      "[data-testid='bookmark'], [data-testid='removeBookmark']",
      /bookmark|书签|收藏/iu,
      excludedFrames,
    )
    || parseNewXActionBarCount(scope, /bookmark|书签|收藏/iu, excludedFrames);
  const views = parseXViewsCount(scope, excludedFrames);
  if (like) out.likes = like;
  if (reply) out.replies = reply;
  if (repost) out.reposts = repost;
  if (collects) out.collects = collects;
  if (views) out.views = views;
  return out;
}

function extractXCountFromAriaLabel(label: string, verb: RegExp): string | undefined {
  if (!label || !verb.test(label)) return undefined;
  // Examples: "123 Likes. Like", "206 次点赞。点赞", "448 次加入书签。已加入书签", "赞 1.2万"
  const match =
    label.match(/([\d.,]+ ?[KkMm万亿]?)\s*(?:次|条|个)?(?:加入)?\s*(?:Likes?|Replies|Reposts?|Retweets?|Bookmarks?|点赞|喜欢|赞|回复|回应|转帖|转发|转推|书签|收藏)/iu)
    || label.match(/(?:Likes?|Replies|Reposts?|Retweets?|Bookmarks?|点赞|喜欢|赞|回复|回应|转帖|转发|转推|书签|收藏)\s*([\d.,]+ ?[KkMm万亿]?)/iu);
  const value = match?.[1]?.replace(/\s+/gu, "").trim();
  if (!value || !/\d/u.test(value)) return undefined;
  return value;
}

function parseAriaCount(
  scope: ParentNode,
  selector: string,
  verb: RegExp,
  excludedFrames: readonly Element[] = [],
): string | undefined {
  const node = Array.from(scope.querySelectorAll(selector))
    .find((candidate) => !isWithinAnyElement(candidate, excludedFrames));
  if (!node) return undefined;
  const label =
    node.getAttribute("aria-label")?.trim()
    || node.closest?.("[aria-label]")?.getAttribute("aria-label")?.trim()
    || "";
  return extractXCountFromAriaLabel(label, verb);
}

function parseNewXActionBarCount(
  scope: ParentNode,
  verb: RegExp,
  excludedFrames: readonly Element[] = [],
): string | undefined {
  const buttons = Array.from(scope.querySelectorAll("[role='group'] button"))
    .filter((candidate) => !isWithinAnyElement(candidate, excludedFrames));
  for (const button of buttons) {
    const label = button.getAttribute("aria-label")?.trim() ?? "";
    const count = extractXCountFromAriaLabel(label, verb);
    if (!count) continue;
    // New X sets aria-label="0 条回复。回复" even when visible button text is empty.
    if (count === "0" && !(button.textContent ?? "").trim()) continue;
    return count;
  }
  return undefined;
}

function parseXViewsCount(
  scope: ParentNode,
  excludedFrames: readonly Element[] = [],
): string | undefined {
  const links = Array.from(scope.querySelectorAll("a[href$='/analytics']"))
    .filter((candidate) => !isWithinAnyElement(candidate, excludedFrames));
  for (const link of links) {
    const raw = ((link.textContent ?? "") || (link.getAttribute("aria-label") ?? ""))
      .replace(/\s+/gu, " ")
      .trim();
    const match = raw.match(/([\d.,]+\s*[KkMm万亿]?)\s*(?:次)?(?:浏览|查看|Views?)/iu);
    const value = match?.[1]?.replace(/\s+/gu, "").trim();
    if (value && /\d/u.test(value)) return value;
  }
  return undefined;
}

/**
 * 站点专属正文根。通用候选顺序在这些站点上会命中一个偏大的容器，把标题、时间
 * 和来源一起卷进正文（App 详情页已单独显示标题，正文里再来一遍是重复）。
 * 按站点收窄而不是调通用候选的先后：那个顺序同时服务所有未列站点，动它会波及
 * 没在真机上验过的场景。
 */
/**
 * 当前页面的站点档案。
 *
 * 从 href 解析而不是读 `location.hostname`：注入版和单测的 document 都保证有
 * href，hostname 则不一定，读它会让这个分支在测试里静默失效。
 */
function profileFor(documentLike: Document): SiteProfile | undefined {
  return siteProfileForDocument(documentLike);
}

/** 命中后仍要求文本够长，否则宁可退回下一候选，也不产出一个空壳正文。 */
function firstSubstantiveNode(
  documentLike: Document,
  selectors: readonly string[],
): Element | null {
  for (const selector of selectors) {
    const node = documentLike.querySelector(selector);
    if (node && (node.textContent?.trim().length ?? 0) >= 20) return node;
  }
  return null;
}

/** 常见网页视频播放器外壳的 class（xgplayer、video.js、plyr、jwplayer、dplayer 等）。 */
const PLAYER_SHELL_CLASS = /(?:^|[\s_-])(?:xgplayer|video-js|vjs-[a-z-]+|plyr|jwplayer|dplayer|prism-player|[a-z]*-?player)(?:$|[\s_-])/iu;

/**
 * 通用候选按顺序取，但同一个选择器命中多块时不再盲取第一块。
 *
 * arena.ai 博客（2026-10-02 Syc 反馈）：正文直接写在 `<main>` 里，页面上的九个
 * `<article>` 全是底部「推荐阅读」卡片——原来取第一张卡，1.2 万字的文章只存下
 * 七百字。多块命中时取字最多的一块；若它还不到 `<main>`（没有就是 body）的四分之一，
 * 说明这是卡片墙而不是正文，跳到下一个候选。只有一块时照旧，短文章不受影响。
 */
function genericContentRoot(documentLike: Document): Element | null {
  const textLength = (node: Element): number => (node.textContent ?? "").replace(/\s+/gu, "").length;
  const container = documentLike.querySelector("main") ?? documentLike.body;
  const containerLength = container ? textLength(container) : 0;
  // React 流式渲染没收尾：正文还躺在 `<div hidden id="S:n">` 里、`<main>` 是空的。
  // Safari 内核（App 的内置网页）打开 arena.ai 博客就是这样，只能取到推荐卡片
  // （2026-10-02 实测）。Chrome 里收尾后这些块会被移走，这条规则不会触发。
  const streamed = Array.from(documentLike.querySelectorAll("div[id^='S:']"))
    .filter((node) => node.getAttribute("hidden") !== null);
  if (streamed.length > 0) {
    const chunk = streamed.reduce((best, node) => (textLength(node) > textLength(best) ? node : best));
    if (textLength(chunk) >= 500 && textLength(chunk) > containerLength) return chunk;
  }
  for (const selector of GENERIC_CONTENT_ROOTS) {
    const nodes = Array.from(documentLike.querySelectorAll(selector))
      .filter((node) => (node.textContent?.trim().length ?? 0) >= 20);
    if (nodes.length === 0) continue;
    if (nodes.length === 1) return nodes[0] ?? null;
    const largest = nodes.reduce((best, node) => (textLength(node) > textLength(best) ? node : best));
    if (containerLength > 0 && textLength(largest) * 4 < containerLength) continue;
    return largest;
  }
  return null;
}

type ZhihuAnswerData = { content?: string; truncated: boolean; readMoreNeedsLogin: boolean };

/**
 * 知乎回答页自带的 `js-initialData` 里这条回答的数据：完整内容，以及知乎自己标的
 * 「内容是否被截断」（没登录时长回答只给开头，`contentNeedTruncated` 为 true）。
 */
function zhihuAnswerData(documentLike: Document): ZhihuAnswerData | undefined {
  const href = documentLike.location?.href ?? "";
  if (!isZhihuAnswerURL(href)) return undefined;
  const answerID = new URL(href).pathname.match(/\/answer\/(\d+)/u)?.[1];
  const raw = documentLike.querySelector?.("#js-initialData")?.textContent;
  if (!answerID || !raw) return undefined;
  try {
    const answer = (JSON.parse(raw) as {
      initialState?: {
        entities?: {
          answers?: Record<string, { content?: unknown; contentNeedTruncated?: unknown; forceLoginWhenClickReadMore?: unknown }>;
        };
      };
    })?.initialState?.entities?.answers?.[answerID];
    if (!answer) return undefined;
    return {
      ...(typeof answer.content === "string" && answer.content.trim() ? { content: answer.content } : {}),
      truncated: answer.contentNeedTruncated === true,
      readMoreNeedsLogin: answer.forceLoginWhenClickReadMore === true,
    };
  } catch {
    return undefined;
  }
}

/** 回答页上「这一条」回答的容器（页面下方还排着别人的回答，问题描述也是同样的富文本类名）。 */
function zhihuFocalAnswer(documentLike: Document): Element | null {
  const href = documentLike.location?.href ?? "";
  if (!isZhihuAnswerURL(href)) return null;
  const answerID = new URL(href).pathname.match(/\/answer\/(\d+)/u)?.[1];
  if (!answerID) return null;
  return documentLike.querySelector?.(
    `[data-answer-id='${answerID}'], [data-zop*='${answerID}'], [data-za-extra-module*='${answerID}']`,
  ) ?? null;
}

/**
 * 知乎回答页：先在「这一条」回答里点「阅读全文」，等正文展开再提取（2026-10-02：App 登录知乎后
 * 仍只存下 132 字的折叠预览——登录用户的全文不预先放在页面数据里，点了才加载）。知乎标明
 * 「点阅读全文要先登录」时不点，免得在用户的浏览器里弹登录框。
 */
export async function expandZhihuAnswer(documentLike: Document = document, waitMs = 4_000): Promise<void> {
  const focal = zhihuFocalAnswer(documentLike);
  if (!focal || zhihuAnswerData(documentLike)?.readMoreNeedsLogin) return;
  const readMore = Array.from(focal.querySelectorAll<HTMLElement>("button"))
    .find((button) => /^(?:展开)?阅读全文/u.test((button.textContent ?? "").replace(/\s+/gu, "")));
  if (!readMore) return;
  const length = () => (focal.textContent ?? "").replace(/\s+/gu, "").length;
  const before = length();
  readMore.click();
  const deadline = Date.now() + waitMs;
  while (Date.now() < deadline && length() <= before) {
    await new Promise((resolve) => setTimeout(resolve, 150));
  }
  // 展开后正文还会再渲染一小会儿。
  await new Promise((resolve) => setTimeout(resolve, 300));
}

/**
 * 知乎回答页：页面上的回答常是折叠预览（「……」，要点「阅读全文」），完整内容在页面自带的
 * `js-initialData` 里。用 DOMParser 解析成惰性文档（不加载图片、不执行任何东西），比页面上
 * 可见的多才用（2026-10-02：App 登录知乎后仍只存下 132 字的预览）。
 */
function zhihuAnswerRootFromInitialData(documentLike: Document, visibleRoot: Element | null): Element | null {
  const content = zhihuAnswerData(documentLike)?.content;
  if (!content || typeof DOMParser === "undefined") return null;
  const parsed = new DOMParser().parseFromString(`<div>${content}</div>`, "text/html").body.firstElementChild;
  if (!parsed) return null;
  const length = (node: Element | null) => (node?.textContent ?? "").replace(/\s+/gu, "").length;
  return length(parsed) > length(visibleRoot) ? parsed : null;
}

/**
 * 知乎没登录时长回答只给开头：按知乎自己的「内容被截断」标记，标成只含可见内容，阅读页会提示
 * 可能不是全文。不看登录框——短回答没登录也是全文，看登录框会误报。
 */
function zhihuAnswerTruncated(documentLike: Document): boolean {
  return zhihuAnswerData(documentLike)?.truncated === true;
}

function pickContentRoot(documentLike: Document): Element {
  // Non-X pages only. X status uses extractXStatusPage.
  //
  // 站点专属选择器先行，然后才是跨站点通用的语义标记。带站点色彩的类名一律
  // 住在 SITE_PROFILES 里——混进通用清单就等于通用路径认识具体站点。
  const profile = profileFor(documentLike);
  // 知乎回答页只从「这一条」回答里取，问题描述和下面别人的回答也用同样的富文本类名。
  const focalZhihu = zhihuFocalAnswer(documentLike);
  const focalRichText = focalZhihu && profile?.contentRoot
    ? profile.contentRoot
      .flatMap((selector) => Array.from(focalZhihu.querySelectorAll(selector)))
      .find((node) => (node.textContent?.trim().length ?? 0) >= 20) ?? null
    : null;
  const scoped = focalRichText ?? (profile?.contentRoot
    ? firstSubstantiveNode(documentLike, profile.contentRoot)
    : null);
  const zhihu = zhihuAnswerRootFromInitialData(documentLike, scoped);
  if (zhihu) return zhihu;
  if (scoped) return scoped;
  const generic = genericContentRoot(documentLike);
  if (generic) return generic;
  const legacy = documentLike.querySelector("article, main");
  if (legacy) return legacy;
  return documentLike.body ?? documentLike.documentElement;
}

/** 行内标签：类名再像「评论」「推荐」也是正文里的一句话，不是整块区域。 */
const INLINE_TEXT_TAGS = new Set(["span", "a", "strong", "b", "em", "i", "mark", "u", "s", "sub", "sup", "code", "font", "small", "q", "abbr"]);
/** 按标签名删的一定是杂项；按类名、id 删的只删整块。 */
const STRUCTURAL_NOISE_TAGS = new Set(["script", "style", "noscript", "template", "nav", "footer", "header", "aside", "form", "svg", "button"]);

/**
 * 删杂项。按类名、id 认出来的（评论区、推荐区、打赏……）只删整块，不删行内标签：知乎登录后
 * 开了「划线评论」，正文每句话包在类名带 comment 的 span 里，原来整段被当成评论区删掉，
 * 267 字的回答只剩 45 字（2026-10-02 App 登录知乎后实测）。
 */
export function scrubNoise(root: Element): void {
  root.querySelectorAll(NOISE_SELECTOR).forEach((node) => {
    const tag = (node.tagName ?? "").toLowerCase();
    if (!STRUCTURAL_NOISE_TAGS.has(tag) && INLINE_TEXT_TAGS.has(tag)) return;
    node.remove();
  });
}

/**
 * Reject a rendered page when the browser has exposed chrome or an error state,
 * not the content the user intended to save. A text selection bypasses this
 * gate earlier in `extractCurrentPage`, so users can still explicitly capture
 * a useful fragment from a web app without persisting the entire private UI.
 */
export function captureQualityIssue(
  documentLike: Document,
  root: Element,
): CaptureQualityIssueCode | undefined {
  let url: URL;
  try {
    url = new URL(documentLike.location.href);
  } catch {
    return undefined;
  }
  const host = url.hostname.toLowerCase();
  const rawText = (root.textContent ?? "").replace(/\s+/gu, " ").trim();
  const pageTitle = (documentLike.title ?? "").replace(/\s+/gu, " ").trim();

  // Gmail is an authenticated application shell, not a document. Full-page
  // capture previously stored the inbox chrome (and potentially private mail)
  // as a 51k-character "full article". Explicit selection remains available.
  if (host === "mail.google.com") return "CAPTURE_APP_SHELL";

  // Community sites commonly return a Cloudflare/Akamai/EdgeOne challenge or
  // throttle notice with HTTP 200. Status alone is not proof that a post was
  // rendered, and the generic picker must never archive that shell as content.
  const challengeTitle = /^(?:Just a moment(?:\.\.\.)?|Access Denied|安全验证|请求(?:已)?被拦截|提示信息)$/iu.test(pageTitle);
  const challengeBody = /(?:Enable JavaScript and cookies to continue|Sorry, you have been blocked|请求已被(?:站点的)?安全策略拦截|The requested URL was rejected|Reference\s*#\d+|Checking your browser before accessing)/iu.test(rawText);
  const knownThrottle = host === "hostloc.com" && /休息下[，,]?\s*一会见/iu.test(rawText);
  // Cloudflare 的拦截页标题五花八门（「Attention Required!」等），但正文的这两句是固定的：
  // App 里打开 Medium 时整页被拦，曾当成正文存下（2026-10-02 抓取完整度测试）。
  const cloudflareBlock = rawText.length <= 5_000
    && /Cloudflare Ray ID/iu.test(rawText)
    && /(?:Sorry, you have been blocked|you are unable to access|Checking your browser|Enable JavaScript and cookies to continue)/iu.test(rawText);
  if ((challengeTitle && rawText.length <= 5_000 && challengeBody) || knownThrottle || cloudflareBlock) {
    return "CAPTURE_SECURITY_CHALLENGE";
  }
  // Medium 服务端出错时给的是一张带导航的错误页，不是文章。
  if ((host === "medium.com" || host.endsWith(".medium.com"))
    && rawText.length <= 5_000
    && /Apologies, but something went wrong on our end/iu.test(rawText)) {
    return "CAPTURE_PAGE_LOAD_FAILED";
  }

  // 停在登录页上（知乎未登录时跳 /signin）：不是内容。
  if (/^\/(?:signin|login|signup|passport|sso)(?:\/|$)|\/flow\/login|\/account\/login/iu.test(url.pathname)) {
    return "CAPTURE_LOGIN_WALL";
  }
  // 知乎未登录 / 访问频繁会整页跳到 /account/unhuman，小红书打不开的笔记跳到 /404；
  // 两种都只剩站点外壳（导航、备案号），不能当正文存（2026-10-02 抓取完整度测试）。
  if ((host === "zhihu.com" || host.endsWith(".zhihu.com")) && url.pathname.startsWith("/account/unhuman")) {
    return "CAPTURE_SECURITY_CHALLENGE";
  }
  if (
    (host === "xiaohongshu.com" || host.endsWith(".xiaohongshu.com")
      || host === "rednote.com" || host.endsWith(".rednote.com"))
    && /^\/(?:404|website-login)/u.test(url.pathname)
  ) {
    return "CAPTURE_PAGE_LOAD_FAILED";
  }

  // GitHub blob viewers can render a sizeable navigation/file shell while the
  // actual file failed to load. Length alone is therefore not evidence of a
  // successful capture.
  if ((host === "github.com" || host === "www.github.com")
    && url.pathname.includes("/blob/")
    && /(?:Uh oh!\s*)?There was an error while loading\.\s*Please reload this page\.|加载(?:此页面|内容)时出错|请重新加载(?:此页面)?/iu.test(rawText)) {
    return "CAPTURE_PAGE_LOAD_FAILED";
  }

  // A password field plus login copy is a strong state signal. Do not archive
  // the form as article text; after login, reopening the concrete content is
  // the recovery path.
  if (documentLike.querySelector("input[type='password']")
    && /(?:登录|登入|sign\s*in|log\s*in|password|密码)/iu.test(rawText)) {
    return "CAPTURE_LOGIN_WALL";
  }

  // Only apply the link-density heuristic when no semantic article/main root
  // existed and extraction fell back to the whole document. Article pages with
  // many citations never enter this branch.
  const usedWholeDocument = root === documentLike.body || root === documentLike.documentElement;
  if (usedWholeDocument) {
    const links = Array.from(root.querySelectorAll("a"));
    const linkCharacters = links.reduce(
      (sum, link) => sum + (link.textContent ?? "").replace(/\s+/gu, " ").trim().length,
      0,
    );
    const visibleCharacters = rawText.length;
    if (links.length >= 12
      && visibleCharacters > 0
      && visibleCharacters <= 1_200
      && linkCharacters / visibleCharacters >= 0.8) {
      return "CAPTURE_NAVIGATION_ONLY";
    }
  }
  return undefined;
}

/** Resolve a GitHub blob title without trusting the global search-dialog h1. */
export function gitHubBlobTitle(documentLike: Document): string | null {
  let url: URL;
  try {
    url = new URL(documentLike.location.href);
  } catch {
    return null;
  }
  const host = url.hostname.toLowerCase();
  const segments = url.pathname.split("/").filter(Boolean);
  if ((host !== "github.com" && host !== "www.github.com")
    || segments.length < 5
    || segments[2] !== "blob") return null;

  for (const selector of [
    "article.markdown-body h1",
    ".markdown-body h1",
    "[data-testid='blob-viewer'] h1",
  ]) {
    const value = documentLike.querySelector(selector)?.textContent?.replace(/\s+/gu, " ").trim();
    if (value && !/^Search code, repositories/iu.test(value)) return value;
  }

  const filename = segments.at(-1);
  if (!filename) return null;
  try {
    return decodeURIComponent(filename);
  } catch {
    return filename;
  }
}

function resolveTitle(documentLike: Document): string {
  if (isXStatusURL(documentLike.location.href)) {
    const article = findFocalXArticle(documentLike, documentLike.location.href);
    const body = buildXStatusBody(documentLike, article, documentLike.location.href);
    const short = formatXDisplayTitle(firstProseFromMarkdown(body), documentLike.title ?? "");
    if (short) return short;
  }
  const blobTitle = gitHubBlobTitle(documentLike);
  if (blobTitle) return blobTitle;
  // GitHub repo roots keep hidden a11y headings (e.g. the search dialog's
  // "Search code, repositories…"); the canonical owner/repo slug is the title.
  const repoSlug = gitHubRepoSlug(documentLike.location.href);
  if (repoSlug) return repoSlug;
  // 站点专属标题选择器（如公众号的 #activity-name：页面 h1 常是空的或站点名）。
  const profile = profileFor(documentLike);
  if (profile?.title) {
    for (const selector of profile.title) {
      const value = documentLike.querySelector(selector)?.textContent?.trim();
      if (value) return value;
    }
  }
  const h1 = documentLike.querySelector("h1")?.textContent?.trim();
  if (h1 && h1.length >= 2) return h1;
  const og = documentLike.querySelector("meta[property='og:title']")?.getAttribute("content")?.trim();
  if (og) return og;
  return documentLike.title ?? "";
}

/**
 * "owner/repo" only for a repository root URL on github.com; deeper pages
 * (issues, blobs, search) keep their own headings.
 */
export function gitHubRepoSlug(href: string): string | null {
  try {
    const url = new URL(href);
    const host = url.hostname.toLowerCase();
    if (host !== "github.com" && host !== "www.github.com") return null;
    const [owner, repo, ...rest] = url.pathname.split("/").filter(Boolean);
    if (!owner || !repo || rest.length > 0) return null;
    const valid = /^[A-Za-z0-9_.-]+$/;
    if (!valid.test(owner) || !valid.test(repo)) return null;
    return `${owner}/${repo}`;
  } catch {
    return null;
  }
}

function metaContent(
  documentLike: Document,
  key: string,
  attr: "name" | "property" = "name",
): string | undefined {
  const value = documentLike.querySelector(`meta[${attr}='${key}']`)?.getAttribute("content")?.trim();
  return value && value.length > 0 ? value : undefined;
}

/** Lightweight YAML-like header (Tolaria/Obsidian style). */
export function buildCaptureFrontmatter(fields: {
  // Values are `| undefined` so DOM-resolved optionals (which are often absent)
  // can be passed straight through; every field is guarded before it serializes.
  author?: string | undefined;
  published?: string | undefined;
  coverImage?: string | undefined;
  likes?: string | undefined;
  comments?: string | undefined;
  shares?: string | undefined;
  collects?: string | undefined;
  views?: string | undefined;
  /** Legacy internal names from the X extractor; serialized canonically below. */
  replies?: string | undefined;
  reposts?: string | undefined;
}): string {
  const lines: string[] = ["---"];
  if (fields.author) lines.push(`author: ${JSON.stringify(fields.author)}`);
  if (fields.published) lines.push(`published: ${JSON.stringify(fields.published)}`);
  if (fields.coverImage) lines.push(`cover_image: ${JSON.stringify(fields.coverImage)}`);
  // Engagement is optional structured chrome — only when a stable parse succeeded.
  if (fields.likes) lines.push(`likes: ${JSON.stringify(fields.likes)}`);
  if (fields.comments ?? fields.replies) {
    lines.push(`comments: ${JSON.stringify(fields.comments ?? fields.replies)}`);
  }
  if (fields.shares ?? fields.reposts) {
    lines.push(`shares: ${JSON.stringify(fields.shares ?? fields.reposts)}`);
  }
  if (fields.collects) lines.push(`collects: ${JSON.stringify(fields.collects)}`);
  if (fields.views) lines.push(`views: ${JSON.stringify(fields.views)}`);
  // Intentionally omit meta/og:description: WeChat and many sites fill it with
  // promotional SEO blurbs that are not a faithful article abstract.
  if (lines.length === 1) return "";
  lines.push("---", "");
  return `${lines.join("\n")}\n`;
}

/**
 * Reads a single engagement count straight off the page as the site already
 * renders it (for example B站's "1.0亿" or 小红书's "9670"). Whitespace is
 * collapsed and a value is kept only when it actually contains a digit, so an
 * unrendered placeholder button never becomes a bogus `likes: ""`.
 */
function firstDomCount(scope: ParentNode, selector: string): string | undefined {
  const raw = scope.querySelector(selector)?.textContent?.replace(/\s+/gu, "").trim();
  return raw && /\d/u.test(raw) ? raw : undefined;
}

type ZhihuAnswerMetadata = {
  author?: string;
  published?: string;
  likes?: string;
  comments?: string;
  collects?: string;
};

function semanticCount(
  scope: ParentNode,
  selectors: string[],
  keyword: RegExp,
): string | undefined {
  const candidates: Element[] = [];
  const seen = new Set<Element>();
  for (const selector of selectors) {
    const node = scope.querySelector(selector);
    if (node && !seen.has(node)) {
      seen.add(node);
      candidates.push(node);
    }
  }
  // Class names drift on Zhihu. This bounded, answer-scoped fallback reads only
  // buttons/labels from the current answer, never question-level header stats.
  for (const node of Array.from(scope.querySelectorAll("button, [aria-label], [title]")).slice(0, 100)) {
    if (!seen.has(node)) {
      seen.add(node);
      candidates.push(node);
    }
  }
  for (const node of candidates) {
    const raw = [
      node.getAttribute("aria-label"),
      node.getAttribute("title"),
      node.textContent,
    ].filter(Boolean).join(" ").replace(/\s+/gu, " ").trim();
    if (!raw || !keyword.test(raw)) continue;
    const match =
      raw.match(new RegExp(`(?:${keyword.source})\\s*([\\d.,]+\\s*[KkMm万亿]?)`, "iu"))
      || raw.match(new RegExp(`([\\d.,]+\\s*[KkMm万亿]?)\\s*(?:条|个|次)?\\s*(?:${keyword.source})`, "iu"));
    const value = match?.[1]?.replace(/\s+/gu, "").trim();
    if (value && /\d/u.test(value)) return value;
  }
  return undefined;
}

/**
 * Reads metadata only from the answer identified by the current URL. Question
 * follower/view totals are deliberately excluded because they describe a
 * different object than the captured answer.
 */
export function resolveZhihuAnswerMetadata(documentLike: Document): ZhihuAnswerMetadata {
  if (!isZhihuAnswerURL(documentLike.location.href)) return {};
  const answerID = new URL(documentLike.location.href).pathname.match(/\/answer\/(\d+)/u)?.[1];
  const identified =
    (answerID
      ? documentLike.querySelector(
        `[data-answer-id='${answerID}'], [data-zop*='${answerID}'], [data-za-extra-module*='${answerID}']`,
      )
      : null);
  const scope =
    identified?.closest(".AnswerItem, [data-answer-id]")
    || identified
    || documentLike.querySelector(".AnswerItem")
    || documentLike.querySelector("main")
    || documentLike;

  const author =
    scope.querySelector(".AuthorInfo-name")?.textContent?.trim()
    || scope.querySelector(".UserLink-link")?.textContent?.trim()
    || scope.querySelector("[itemprop='name']")?.getAttribute("content")?.trim()
    || scope.querySelector("[itemprop='name']")?.textContent?.trim()
    || undefined;
  const publishedNode =
    scope.querySelector("time[datetime]")
    || scope.querySelector(".ContentItem-time")
    || scope.querySelector("[data-tooltip]");
  const publishedRaw =
    publishedNode?.getAttribute("datetime")?.trim()
    || publishedNode?.getAttribute("data-tooltip")?.trim()
    || publishedNode?.textContent?.trim()
    || "";
  const published = publishedRaw.replace(/^(?:编辑于|发布于)\s*/u, "").trim() || undefined;

  const metadata: ZhihuAnswerMetadata = {};
  if (author) metadata.author = author;
  if (published) metadata.published = published;
  const likes = semanticCount(
    scope,
    [".VoteButton--up", "[aria-label*='赞同']", "[title*='赞同']"],
    /赞同|赞成|upvote/u,
  );
  const comments = semanticCount(
    scope,
    ["[aria-label*='评论']", "[title*='评论']", ".ContentItem-action"],
    /评论|comment/iu,
  );
  const collects = semanticCount(
    scope,
    ["[aria-label*='收藏']", "[title*='收藏']", ".ContentItem-action"],
    /收藏|collect|favou?rite/iu,
  );
  if (likes) metadata.likes = likes;
  if (comments) metadata.comments = comments;
  if (collects) metadata.collects = collects;
  return metadata;
}

export function resolvePageMetadata(documentLike: Document): {
  author?: string;
  published?: string;
  coverImage?: string;
} {
  const profile = profileFor(documentLike);
  const fromProfile = (selectors: readonly string[] | undefined): string | undefined => {
    for (const selector of selectors ?? []) {
      for (const node of Array.from(documentLike.querySelectorAll(selector))) {
        const datetime = node.tagName.toLowerCase() === "time"
          ? node.getAttribute("datetime")?.trim()
          : undefined;
        if (datetime) return datetime;
        const value = node.textContent?.replace(/\s+/gu, " ").trim();
        if (value) return value;
      }
    }
    return undefined;
  };
  const author =
    fromProfile(profile?.author) ||
    metaContent(documentLike, "author") ||
    metaContent(documentLike, "article:author", "property") ||
    metaContent(documentLike, "og:article:author", "property") ||
    // GitHub repo pages expose no author meta; the owner is the author.
    gitHubRepoSlug(documentLike.location.href)?.split("/")[0];
  const published =
    fromProfile(profile?.published) ||
    metaContent(documentLike, "article:published_time", "property") ||
    metaContent(documentLike, "og:published_time", "property") ||
    metaContent(documentLike, "publish_date") ||
    metaContent(documentLike, "date");
  const metadata: { author?: string; published?: string; coverImage?: string } = {};
  if (author) metadata.author = author;
  if (published) metadata.published = published;
  const coverImage = resolveCoverImageURL(documentLike);
  if (coverImage) metadata.coverImage = coverImage;
  return metadata;
}

/** Card cover from page-declared image. HTTPS only, except official WeChat CDN http. */
export function resolveCoverImageURL(documentLike: Document): string | undefined {
  const raw =
    metaContent(documentLike, "og:image", "property")
    || metaContent(documentLike, "og:image:url", "property")
    || metaContent(documentLike, "twitter:image")
    || metaContent(documentLike, "twitter:image:src");
  if (!raw) return undefined;
  const absolute = absoluteUrl(raw, documentLike.location.href);
  if (!absolute) return undefined;
  try {
    const url = new URL(absolute);
    if (url.username || url.password) return undefined;
    if (url.protocol === "https:") {
      if (url.port && url.port !== "443") return undefined;
      return url.href;
    }
    if (
      url.protocol === "http:"
      && url.hostname.toLowerCase() === "mmbiz.qpic.cn"
      && (!url.port || url.port === "80")
    ) {
      return url.href;
    }
    return undefined;
  } catch {
    return undefined;
  }
}

function hasMarkdownHTTPSImage(markdown: string): boolean {
  return /!\[[^\]]*\]\(https:\/\//u.test(markdown);
}

function firstXVideoCoverURL(root: Element | null, baseHref: string): string | undefined {
  if (!root) return undefined;
  const candidates = Array.from(root.querySelectorAll("img, video"));
  for (const media of candidates) {
    const href =
      (media.tagName.toLowerCase() === "img" ? resolveResponsiveImageURL(media, baseHref) : null)
      || absoluteUrl(
        media.getAttribute("poster")
          || media.getAttribute("src")
          || "",
        baseHref,
      );
    if (href && isXVideoThumbnailURL(href)) return href;
  }
  return undefined;
}

export function absoluteUrl(href: string, baseHref: string): string | null {
  try {
    if (!href || href.startsWith("data:") || href.startsWith("file:") || href.startsWith("javascript:")) {
      return null;
    }
    const url = new URL(href, baseHref);
    if (url.protocol !== "http:" && url.protocol !== "https:") return null;
    return url.href;
  } catch {
    return null;
  }
}

/**
 * Keep the browser-observed declaration because some protected article pages
 * return a bot shell to the App's standalone HTTP fetcher. The App treats this
 * only as an untrusted candidate and re-applies URL, redirect, peer/TLS, byte
 * limit and image-magic validation before caching anything.
 */
export function resolveDocumentFaviconURL(documentLike: Document): string | undefined {
  const links = Array.from(documentLike.querySelectorAll("link[rel]"));
  const ordered = links.sort((left, right) => {
    const leftApple = /apple-touch-icon/iu.test(left.getAttribute("rel") ?? "") ? 1 : 0;
    const rightApple = /apple-touch-icon/iu.test(right.getAttribute("rel") ?? "") ? 1 : 0;
    return leftApple - rightApple;
  });
  for (const link of ordered) {
    const rel = (link.getAttribute("rel") ?? "").toLowerCase().split(/\s+/u);
    if (!rel.some((value) => value === "icon" || value === "shortcut" || value.startsWith("apple-touch-icon"))) {
      continue;
    }
    const raw = link.getAttribute("href")?.trim();
    if (!raw) continue;
    try {
      const url = new URL(raw, documentLike.location.href);
      if ((url.protocol !== "http:" && url.protocol !== "https:") || url.username || url.password) continue;
      if ((url.protocol === "http:" && url.port && url.port !== "80")
        || (url.protocol === "https:" && url.port && url.port !== "443")) continue;
      return url.href;
    } catch {
      continue;
    }
  }
  return undefined;
}

function imageCandidateScore(rawURL: string, descriptor: string | undefined, priority: number): number {
  const width = descriptor?.match(/^(\d+)w$/u)?.[1];
  if (width && Number(width) > 0) return Number(width) * 10 + priority;
  const density = descriptor?.match(/^(\d+(?:\.\d+)?)x$/u)?.[1];
  if (density && Number(density) > 0) return Number(density) * 10_000 + priority;
  const embeddedWidth = rawURL.match(/resize:(?:fit|fill):(\d+)(?::\d+)?/iu)?.[1];
  if (embeddedWidth && Number(embeddedWidth) > 0) return Number(embeddedWidth) * 10 + priority;
  return priority;
}

function srcsetDescriptor(token: string): string | undefined {
  const width = token.match(/^(\d+)w$/iu);
  if (width) {
    const value = Number(width[1]);
    return Number.isInteger(value) && value > 0 ? `${value}w` : undefined;
  }
  const density = token.match(/^(\d+(?:\.\d+)?)x$/iu);
  if (density) {
    const value = Number(density[1]);
    return Number.isFinite(value) && value > 0 ? density[0]!.toLowerCase() : undefined;
  }
  return undefined;
}

function isSrcsetAsciiWhitespace(ch: string): boolean {
  return ch === "\t" || ch === "\n" || ch === "\f" || ch === "\r" || ch === " ";
}

/**
 * HTML srcset candidates by character cursor. URL phase stops at ASCII
 * whitespace and keeps internal commas; a trailing comma yields a
 * descriptor-less candidate. Descriptor phase ends at a comma regardless of
 * following whitespace; more than one token discards the candidate.
 */
function parseSrcsetCandidates(raw: string | null | undefined): Array<{ url: string; descriptor?: string }> {
  const input = raw ?? "";
  const candidates: Array<{ url: string; descriptor?: string }> = [];
  let cursor = 0;
  const end = input.length;

  const skipSeparators = () => {
    while (cursor < end) {
      const ch = input[cursor] ?? "";
      if (!isSrcsetAsciiWhitespace(ch) && ch !== ",") break;
      cursor += 1;
    }
  };

  while (cursor < end) {
    skipSeparators();
    if (cursor >= end) break;

    let url = "";
    while (cursor < end && !isSrcsetAsciiWhitespace(input[cursor] ?? "")) {
      url += input[cursor];
      cursor += 1;
    }
    if (!url) continue;
    if (url.endsWith(",")) {
      const stripped = url.replace(/,+$/u, "");
      if (stripped) candidates.push({ url: stripped });
      continue;
    }

    const tokens: string[] = [];
    let token = "";
    let depth = 0;
    while (cursor < end) {
      const ch = input[cursor] ?? "";
      if (ch === "," && depth === 0) {
        cursor += 1;
        break;
      }
      if (isSrcsetAsciiWhitespace(ch) && depth === 0) {
        if (token) {
          tokens.push(token);
          token = "";
        }
        cursor += 1;
        continue;
      }
      if (ch === "(") depth += 1;
      else if (ch === ")" && depth > 0) depth -= 1;
      token += ch;
      cursor += 1;
    }
    if (token) tokens.push(token);
    if (tokens.length > 1) continue;
    if (tokens.length === 0) {
      candidates.push({ url });
      continue;
    }
    const descriptor = srcsetDescriptor(tokens[0] ?? "");
    if (!descriptor) continue;
    candidates.push({ url, descriptor });
  }
  return candidates;
}

/**
 * Chooses the highest-quality real URL exposed by lazy/responsive image
 * markup. Medium commonly puts a small placeholder in `src` and the useful
 * article image in `srcset` or a surrounding `<picture>`.
 */
export function resolveResponsiveImageURL(image: Element, baseHref: string): string | null {
  const candidates: Array<{ href: string; score: number }> = [];
  const add = (raw: string | null | undefined, descriptor: string | undefined, priority: number) => {
    const trimmed = raw?.trim();
    if (!trimmed) return;
    if (descriptor && !srcsetDescriptor(descriptor)) return;
    const href = absoluteUrl(trimmed, baseHref);
    if (href) candidates.push({ href, score: imageCandidateScore(trimmed, descriptor, priority) });
  };
  const addSrcset = (raw: string | null | undefined, priority: number) => {
    for (const candidate of parseSrcsetCandidates(raw)) {
      add(candidate.url, candidate.descriptor, priority);
    }
  };

  addSrcset(image.getAttribute("data-srcset"), 60);
  addSrcset(image.getAttribute("srcset"), 50);
  const picture = image.closest("picture");
  picture?.querySelectorAll("source").forEach((source) => {
    addSrcset(source.getAttribute("data-srcset"), 40);
    addSrcset(source.getAttribute("srcset"), 30);
  });
  add(image.getAttribute("data-src"), undefined, 25);
  add(image.getAttribute("data-actualsrc"), undefined, 22);
  add(image.getAttribute("data-original"), undefined, 20);
  add(image.getAttribute("data-lazy-src"), undefined, 15);
  add(image.getAttribute("src"), undefined, 10);

  return candidates.sort((a, b) => b.score - a.score)[0]?.href ?? null;
}

export function isMediumProfileChromeImageURL(href: string): boolean {
  try {
    const url = new URL(href);
    const host = url.hostname.toLowerCase();
    if (host !== "miro.medium.com" && !host.endsWith(".miro.medium.com")) return false;
    const size = url.pathname.match(/resize:fill:(\d+):(\d+)/iu);
    return Boolean(size && Number(size[1]) <= 128 && Number(size[2]) <= 128);
  } catch {
    return false;
  }
}

export function htmlElementToMarkdown(root: Element, baseHref: string): string {
  const TEXT_NODE = 3;
  const ELEMENT_NODE = 1;
  const walk = (node: {
    nodeType: number;
    textContent?: string | null;
    tagName?: string;
    childNodes?: ArrayLike<Node>;
    getAttribute?: (n: string) => string | null;
  }): string => {
    if (node.nodeType === TEXT_NODE) {
      return (node.textContent ?? "").replace(/\u00a0/g, " ");
    }
    if (node.nodeType !== ELEMENT_NODE) return "";
    const el = node as Element;
    const tag = el.tagName.toLowerCase();
    // 脚注区的「返回正文」按钮是导航控件，不是内容。离线阅读里它跳不回去，
    // 只会在每条注释前留下一个孤零零的 ↑，21 条注释就是 21 个。
    if (isFootnoteBacklink(el)) return "";
    if (tag === "iframe" || tag === "video" || tag === "lite-youtube") {
      return articleVideoMarkdown(el, baseHref) ?? "";
    }
    // 播放器外壳里除了 <video> 全是控件文字：头条的 xgplayer 会把「重播 暂停 00:06 /
    // 09:58 进入全屏 点击按住可拖动视频」整串写进正文（2026-10-02 抓取完整度测试）。
    const playerVideo = PLAYER_SHELL_CLASS.test(String(el.getAttribute?.("class") ?? ""))
      ? el.querySelector?.("video")
      : null;
    if (playerVideo) return articleVideoMarkdown(playerVideo, baseHref) ?? "";
    // 两段强调首尾相接（「**…own.**」后面紧跟「***So…***」）时，星号会粘成一串、阅读器认不出，
    // 原样露在正文里（arena.ai，2026-10-02）。中间补一个空格隔开。
    const inner = Array.from(el.childNodes).map(walk).reduce(
      (joined, part) => (joined.endsWith("*") && part.startsWith("*") ? `${joined} ${part}` : joined + part),
      "",
    );

    if (tag === "br") return "\n";
    if (/^h[1-6]$/.test(tag)) {
      const level = Number(tag[1]);
      const heading = collapseInline(inner);
      // 只装了图片或空白的标题：原来会留下一行孤零零的「#」（公众号常见）。
      if (!heading.trim()) return inner.trim() ? `\n\n${inner.trim()}\n\n` : "";
      return `\n\n${"#".repeat(level)} ${heading}\n\n`;
    }
    if (tag === "p") {
      const body = collapseInline(inner);
      return body ? `\n\n${body}\n\n` : "\n";
    }
    // 段落里的 span 是行内文字，原样接上。按块处理会在包起来的地方补空格：知乎登录后
    // 「划线评论」把句子包进 span，中文正文冒出「记 得」「不好的 。」（2026-10-02 实测）。
    if (tag === "span" && isRunningTextSpan(el)) return inner;
    if (tag === "div" || tag === "section" || tag === "figure" || tag === "span") {
      if (hasBlockChild(el)) return `\n${inner}\n`;
      const body = collapseInline(inner);
      return body ? `\n\n${body}\n\n` : "\n";
    }
    if (tag === "li") {
      const body = collapseInline(inner);
      return body ? `\n- ${body}` : "";
    }
    if (tag === "hr") return "\n\n---\n\n";
    // 图注不是正文。压成普通段落之后它和上下文等权，读起来像作者突然说了
    // 一句没头没尾的话；斜体一行是阅读区已经认得的最轻记号。
    if (tag === "figcaption") {
      const body = collapseInline(inner);
      return body ? `\n\n*${body}*\n\n` : "";
    }
    if (tag === "table") {
      const table = tableToMarkdown(el, (cell) => collapseInline(walk(cell)));
      if (!table) return `\n${inner}\n`;
      // 格子里的图提到表格前面：阅读器把图片单独拆成一段显示，图留在格子里会把表格
      // 拦腰截断，后半截没了表头，整张表退化成一行竖线（维基信息框，2026-10-02）。
      const images = table.match(/!\[[^\]]*\]\([^)\s]+\)/gu) ?? [];
      if (images.length === 0) return `\n\n${table}\n\n`;
      const textOnly = table.replace(/ ?!\[[^\]]*\]\([^)\s]+\) ?/gu, " ").replace(/\| +\|/gu, "| |");
      return `\n\n${images.join("\n\n")}\n\n${textOnly}\n\n`;
    }
    // 表格的结构标签由 `tableToMarkdown` 统一处理；单独落到这里说明它在表格外
    // （残缺 DOM），此时按透传处理，不要再走 div 那条会补空行的分支。
    if (tag === "thead" || tag === "tbody" || tag === "tfoot" || tag === "tr" || tag === "td" || tag === "th") {
      return inner;
    }
    if ((tag === "ul" || tag === "ol") && /code-snippet__line-index/.test(el.getAttribute?.("class") ?? "")) {
      return ""; // WeChat code line numbers are chrome, not content.
    }
    if (tag === "ul" || tag === "ol") {
      const items = Array.from(el.childNodes ?? []).filter(
        (child) =>
          (child as Node).nodeType === ELEMENT_NODE &&
          ((child as Element).tagName ?? "").toLowerCase() === "li",
      );
      if (!items.length) return `\n${inner}\n`;
      const ordered = tag === "ol";
      const parsedStart = Number(el.getAttribute?.("start") ?? "1");
      const start = Number.isFinite(parsedStart) && parsedStart > 0 ? Math.trunc(parsedStart) : 1;
      const lines: string[] = [];
      let emitted = 0;
      for (const item of items) {
        // 逐个子节点走，而不是 `walk(item)`——后者会命中 `li` 分支再补一个
        // `- `，有序列表就变成 `1. - 正文`。子列表单独收着，好缩进一层。
        const nested: string[] = [];
        let own = "";
        for (const child of Array.from((item as Element).childNodes ?? [])) {
          const childTag = ((child as Element).tagName ?? "").toLowerCase();
          if (childTag === "ul" || childTag === "ol") nested.push(walk(child));
          else own += walk(child);
        }
        const body = collapseInline(own);
        if (body) {
          // 编号按**实际产出的行**递增，不按 li 下标：空 li 不产出行，按下标会
          // 留下 1、3、4 这种看得见的跳号。
          lines.push(ordered ? `${start + emitted}. ${body}` : `- ${body}`);
          emitted += 1;
        }
        // 每层缩进两个空格，与阅读区 `listDepth` 的折算一致。
        for (const block of nested) {
          for (const line of block.split("\n")) {
            const value = line.trimEnd();
            if (value.trim()) lines.push(`  ${value}`);
          }
        }
      }
      return lines.length ? `\n\n${lines.join("\n")}\n\n` : `\n${inner}\n`;
    }
    if (tag === "blockquote") {
      // 逐行加前缀，**不要**先 collapseInline：那会把内层引用自带的换行压掉，
      // 两层引用挤成 `> 外层 > 内层` 一行，读者分不清哪句是谁说的。
      // 内层已经带了 `>`，这里再补一层就成了 `>> 内层`——标准的嵌套写法。
      const quoted = inner
        .split("\n")
        .map((line) => line.trim())
        .filter(Boolean)
        .map((line) => (line.startsWith(">") ? `>${line}` : `> ${line}`))
        .join("\n");
      return quoted ? `\n\n${quoted}\n\n` : "";
    }
    // ③ 定义列表：术语和解释压平后黏成一团，看不出哪句在解释哪个词。
    //    术语加粗单独成行，解释跟在下一行——不引入新语法，阅读区已经认得。
    if (tag === "dl") {
      const lines: string[] = [];
      for (const child of Array.from(el.childNodes ?? [])) {
        if ((child as Node).nodeType !== ELEMENT_NODE) continue;
        const childTag = ((child as Element).tagName ?? "").toLowerCase();
        const body = collapseInline(walk(child));
        if (!body) continue;
        // 术语里本来就有 `*` 时不能直接包 `**`——`*星号*开头` 会拼成
        // `***星号*开头**`，解析器当成粗斜体，配对全乱。这种情况退回纯文本，
        // 靠独立成行区分术语与解释。
        if (childTag === "dt") lines.push(body.includes("*") ? body : `**${body}**`);
        else if (childTag === "dd") lines.push(body);
      }
      return lines.length ? `\n\n${lines.join("\n\n")}\n\n` : `\n${inner}\n`;
    }
    if (tag === "dt" || tag === "dd") return inner;
    // ④ 折叠块：`<summary>` 是这一块的标题，压成正文后会变成「点击展开」这种
    //    没头没尾的一句话。抬成小标题，折叠里的正文跟在后面——离线阅读本来就
    //    没有「折叠」这回事，内容不该因此丢失或错位。
    if (tag === "details") {
      const summaryNode = Array.from(el.childNodes ?? []).find(
        (child) =>
          (child as Node).nodeType === ELEMENT_NODE &&
          ((child as Element).tagName ?? "").toLowerCase() === "summary",
      );
      const rawHeading = summaryNode ? collapseInline(walk(summaryNode)) : "";
      // summary 偶尔是一整段说明而不是标题。抬成标题会污染文档大纲，也难看。
      // 超长或含换行的按普通段落处理，只保留「它在折叠块开头」这个位置关系。
      const headingIsTitleLike =
        rawHeading.length > 0 && rawHeading.length <= 40 && !rawHeading.includes("\n");
      const heading = headingIsTitleLike ? rawHeading : "";
      const leadParagraph = headingIsTitleLike ? "" : rawHeading;
      const rest = Array.from(el.childNodes ?? [])
        .filter((child) => child !== summaryNode)
        .map((child) => walk(child))
        .join("");
      const head = heading ? `\n\n#### ${heading}\n\n` : "\n\n";
      const lead = leadParagraph ? `${leadParagraph}\n\n` : "";
      return `${head}${lead}${rest}\n\n`;
    }
    if (tag === "summary") return collapseInline(inner);
    if (tag === "pre") {
      // WeChat code-snippet renders one <code> per line; joining them with
      // newlines restores the original block. Other sites keep newlines in
      // the <pre> text itself.
      const preChildren = Array.from(el.childNodes ?? []);
      const codeLines = preChildren.filter(
        (child) =>
          (child as Node).nodeType === ELEMENT_NODE &&
          ((child as Element).tagName ?? "").toLowerCase() === "code",
      );
      const rawCode =
        codeLines.length > 1
          ? codeLines.map((line) => ((line as Node).textContent ?? "").replace(/\n+$/g, "")).join("\n")
          : (el.textContent ?? "");
      const cleanedCode = rawCode.replace(/\r\n/g, "\n").replace(/^\n+|\n+$/g, "");
      if (!cleanedCode.trim()) return "";
      const longestBackticks = Math.max(0, ...(cleanedCode.match(/`+/g) ?? []).map((run) => run.length));
      const fence = "`".repeat(Math.max(3, longestBackticks + 1));
      // 语言标注要带出来：阅读区的 `.code(language:)` 早就支持按语言渲染，缺的
      // 一直是抓取侧没把它传过去，于是所有代码块都退化成无高亮的纯文本。
      // 只认 `language-xxx` / `lang-xxx` 这类约定类名，不猜。
      const languageSource = codeLines[0] ?? el.querySelector?.("code") ?? el;
      const classNames = ((languageSource as Element)?.getAttribute?.("class") ?? "").split(/\s+/);
      const languageClass = classNames.find((name) => /^(?:language|lang)-[\w+#.-]+$/i.test(name));
      const language = languageClass ? languageClass.replace(/^(?:language|lang)-/i, "").toLowerCase() : "";
      return `\n\n${fence}${language}\n${cleanedCode}\n${fence}\n\n`;
    }
    // 空的加粗/斜体（排版用的空 <strong>）原来会在正文里留下「****」。
    // 标签里头尾的空格挪到标记外面：「<strong>competitive. </strong>Pi」原来变成「competitive.Pi」。
    if (tag === "strong" || tag === "b" || tag === "em" || tag === "i") {
      const value = collapseInline(inner);
      if (!value) return inner ? " " : "";
      const marker = tag === "strong" || tag === "b" ? "**" : "*";
      const lead = /^\s/u.test(inner) ? " " : "";
      const trail = /\s$/u.test(inner) ? " " : "";
      return `${lead}${marker}${value}${marker}${trail}`;
    }
    if (tag === "code") return `\`${collapseInline(inner)}\``;
    // 删除线不能丢：划掉的字和正常的字混在一起会把意思**反过来**——技术文里
    // 「~~已废弃的做法~~」读成推荐做法。阅读区的 AttributedString(markdown:)
    // 原生认 `~~`（实测 inlinePresentationIntent = strikethrough）。
    if (tag === "del" || tag === "s" || tag === "strike") {
      const body = collapseInline(inner);
      if (!body) return "";
      // 相邻两段删除线会拼出 `~~甲~~~~乙~~`——四个连续波浪号被解析成一个空标记，
      // 两个词都显示不出来。用零宽不换行空格把它们隔开：不占版面、不影响复制，
      // 但足以让解析器把两段各自配对。
      return `~~${body}~~\u2060`;
    }
    // 上下标改用 Unicode 字符，不引入新语法：`E=mc<sup>2</sup>` 压成 `E=mc2` 是
    // **算错的公式**，`10<sup>6</sup>` 压成 `106` 更离谱。Unicode 到哪都对，
    // 导出、复制、检索都不会退化。无法映射的字符按原样留下，不猜。
    // 作者主动标黄的句子往往是全文最要紧的，丢掉可惜。用 `==` 而不是降级成
    // `**`：后者会和原文真正的强调混在一起，读者分不出哪个是哪个。
    if (tag === "mark") {
      const body = collapseInline(inner);
      return body ? `==${body}==` : "";
    }
    if (tag === "sup") {
      // 相邻两个上标（维基百科连着的两条脚注 [43][44]）转成 Unicode 后会粘成「⁴³⁴⁴」，
      // 读起来像一个数。中间垫一个窄空格分开（2026-10-07 检查）。
      const mapped = toUnicodeScript(collapseInline(inner), SUPERSCRIPTS);
      const siblings = Array.from(el.parentNode?.childNodes ?? []);
      const previous = siblings[siblings.indexOf(el) - 1] as Element | undefined;
      const followsSup = (previous?.tagName ?? "").toLowerCase() === "sup";
      return followsSup && mapped ? `\u2009${mapped}` : mapped;
    }
    if (tag === "sub") return toUnicodeScript(collapseInline(inner), SUBSCRIPTS);
    if (tag === "a") {
      // 内含图片就不做链接包裹，原样放行。
      //
      // 图片语法本身带方括号，而链接标签必须清掉方括号（否则嵌套的 `[` 会把
      // 链接语法截断）。两条规则撞在一起，`![alt](src)` 会先被削成 `!alt(src)`，
      // 再包进 `[...](href)`，产出一段既不是图片也不是链接的畸形文本。
      // `<a><img></a>` 在真实页面里极常见——logo、缩略图、信息框、卡片。
      // 保住图片比保住这一个链接地址重要。
      if (inner.includes("![")) return inner;
      const label = collapseInline(inner).replace(/[[\]]/g, "");
      if (!label) return "";
      const href = (el.getAttribute?.("href") ?? "").trim();
      // 页内锚点与 javascript: 对离线阅读没有意义，留文字即可。
      if (!href || /^(?:javascript:|#)/i.test(href)) return label;
      let absolute: string;
      try {
        absolute = new URL(href, baseHref).toString();
      } catch {
        return label;
      }
      // 只保留 http(s)：mailto/tel/自定义 scheme 进正文既点不开也脏。
      return /^https?:/i.test(absolute) ? `[${label}](${absolute})` : label;
    }
    if (tag === "img") {
      const alt = (el.getAttribute("alt") ?? el.getAttribute("data-alt") ?? "图像").trim() || "图像";
      const inlineText = inlineImageText(el, alt);
      if (inlineText != null) return inlineText;
      const href = resolveResponsiveImageURL(el, baseHref);
      // 取不到地址的图只留页面自己写的说明；没有说明时原来会留下一行孤零零的「图像」（arena.ai 顶部，2026-10-02）。
      const pageAlt = (el.getAttribute("alt") ?? el.getAttribute("data-alt") ?? "").trim();
      if (!href) return pageAlt ? `\n\n${pageAlt}\n\n` : "";
      if (isXProfileChromeImageURL(href) || isMediumProfileChromeImageURL(href)) return "";
      if (isDecorativeImage(el, href, baseHref)) return "";
      const safeAlt = alt.replace(/[[\]]/g, "");
      return `\n\n![${safeAlt}](${href})\n\n`;
    }
    return inner;
  };

  return normalizeMarkdownWhitespace(walk(root));
}

/**
 * 头像、logo、图标和占位像素不是正文配图。少数派文章把作者头像（还是 GIF）和
 * 「Matrix 精选」标签图标一起抓进了正文；Paul Graham 的页面混进 1×1 透明占位图
 * （2026-10-02 抓取完整度测试）。只看确凿的信号：class/祖先 class 的语义词、
 * 声明的宽高、地址里写明的小尺寸缩略参数。
 */
function isDecorativeImage(image: Element, href: string, pageHref: string): boolean {
  const DECORATIVE = /(?:^|[\s_-])(?:avatar|portrait|headimg|logo|icon|badge|emoji)(?:$|[\s_-]|s\b)/iu;
  let node: Element | null = image;
  for (let depth = 0; node && depth < 3; depth += 1) {
    if (DECORATIVE.test(node.getAttribute("class") ?? "")) return true;
    node = node.parentElement;
  }
  // 导航热区图（usemap/ismap）和链回网站首页的 logo 不是配图：Paul Graham 的文章页混进了
  // 左侧导航竖条和顶部站名图（2026-10-02 抓取完整度测试）。
  if (image.getAttribute("usemap") !== null || image.getAttribute("ismap") !== null) return true;
  const link = image.closest?.("a[href]");
  if (link) {
    try {
      const target = new URL(link.getAttribute("href") ?? "", pageHref);
      if (/^\/(?:index\.html?)?$/u.test(target.pathname) && !target.search) return true;
    } catch {
      // 链接写坏了就按普通图处理。
    }
  }
  const declared = [image.getAttribute("width"), image.getAttribute("height")]
    .map((value) => Number.parseInt(value ?? "", 10))
    .filter((value) => Number.isFinite(value));
  if (declared.length > 0 && declared.every((value) => value <= 48)) return true;
  if (/(?:^|[/_.-])(?:spacer|pixel|blank|trans_?1x1|1x1)(?:[/_.-]|$)/iu.test(href)) return true;
  const sized = href.match(/(?:^|[^\d])(\d{2,3})x(\d{2,3})(?:r|[^\d]|$)/u);
  if (sized && Number(sized[1]) <= 100 && Number(sized[2]) <= 100) return true;
  return false;
}

/**
 * Emoji sprites are typography, not article media. Discourse renders them as
 * 20x20 `img.emoji` nodes with shortcode alt text; serializing those as
 * `![...](...)` turns a single facial expression into a full-width lightbox.
 */
function inlineImageText(image: Element, alt: string): string | null {
  const classes = (image.getAttribute("class") ?? "").split(/\s+/u);
  const source = image.getAttribute("src") ?? "";
  const isEmoji = classes.includes("emoji") || /\/(?:emoji|twemoji)\//iu.test(source);
  if (!isEmoji) return null;
  const semantic = (alt || image.getAttribute("title") || "").trim();
  return semantic || "";
}

const SUPERSCRIPTS: Record<string, string> = {
  "0": "\u2070", "1": "\u00B9", "2": "\u00B2", "3": "\u00B3", "4": "\u2074",
  "5": "\u2075", "6": "\u2076", "7": "\u2077", "8": "\u2078", "9": "\u2079",
  "+": "\u207A", "-": "\u207B", "=": "\u207C", "(": "\u207D", ")": "\u207E", n: "\u207F",
};

const SUBSCRIPTS: Record<string, string> = {
  "0": "\u2080", "1": "\u2081", "2": "\u2082", "3": "\u2083", "4": "\u2084",
  "5": "\u2085", "6": "\u2086", "7": "\u2087", "8": "\u2088", "9": "\u2089",
  "+": "\u208A", "-": "\u208B", "=": "\u208C", "(": "\u208D", ")": "\u208E",
};

/**
 * 逐字符映射成 Unicode 上/下标。
 *
 * 只要有一个字符映射不了就整体放弃——半转的结果（`x\u00B2yz`）比不转更难读，
 * 而且看不出哪部分原本是上标。脚注引用 `[1]` 这类内容因此保持原样。
 */
function toUnicodeScript(value: string, table: Record<string, string>): string {
  if (!value) return "";
  let out = "";
  for (const character of value) {
    const mapped = table[character];
    if (!mapped) return value;
    out += mapped;
  }
  return out;
}

/**
 * 表格是正文里唯一「压平就毁掉语义」的结构。
 *
 * 其余块压平只是难看：段落连成一片仍然读得懂。表格不是——列的归属一旦消失，
 * `| 12 ms | 8k/s |` 就退化成 `12 ms8k/s`，读者再也分不出哪个数字属于哪一列。
 * 阅读区本来就认 GFM 管道表（`MarkdownPresentation.Block.table`），缺的只是
 * 抽取侧这一段序列化。
 *
 * 行的收集只走 childNodes，不用 `querySelectorAll("tr")`：后者会把嵌套表格的
 * 行一并捞进来，拼出一张行数对不上的表。
 *
 * 已知不处理 `colspan` / `rowspan`：跨列单元格会按单格对齐。GFM 本身表达不了
 * 合并单元格，硬补只会产出一张假表。
 */
function tableRows(table: Element): Element[][] {
  const elementChildren = (node: Element): Element[] =>
    Array.from(node.childNodes ?? []).filter(
      (child) => (child as Node).nodeType === 1,
    ) as unknown as Element[];
  const rows: Element[] = [];
  for (const child of elementChildren(table)) {
    const tag = (child.tagName ?? "").toLowerCase();
    if (tag === "tr") {
      rows.push(child);
      continue;
    }
    if (tag !== "thead" && tag !== "tbody" && tag !== "tfoot") continue;
    for (const row of elementChildren(child)) {
      if ((row.tagName ?? "").toLowerCase() === "tr") rows.push(row);
    }
  }
  return rows.map((row) =>
    elementChildren(row).filter((cell) => {
      const tag = (cell.tagName ?? "").toLowerCase();
      return tag === "td" || tag === "th";
    }),
  );
}

function tableToMarkdown(table: Element, cellText: (cell: Element) => string): string {
  const rows = tableRows(table).filter((cells) => cells.length > 0);
  // 一行的表和单列的表多半是布局表格（导航条、图文并排），当成表格渲染反而
  // 更糟；退回原路径按普通内容处理。
  if (rows.length < 2) return "";
  const width = Math.max(...rows.map((cells) => cells.length));
  if (width < 2) return "";
  const line = (cells: Element[]): string => {
    const values = Array.from({ length: width }, (_, index) => {
      const cell = cells[index];
      return cell ? cellText(cell).replace(/\|/g, "\\|") : "";
    });
    return `| ${values.join(" | ")} |`;
  };
  const [header, ...body] = rows;
  if (!header) return "";
  // 列对齐是表格语义的一部分：数字列右对齐、状态列居中，都是作者排版时的决定。
  // 统一输出 `---` 会把它抹平，长表格里数字左右参差就很难扫读。
  const alignments = Array.from({ length: width }, (_, index) => columnAlignment(rows, index));
  const separator = alignments.map((align) => {
    if (align === "center") return ":---:";
    if (align === "right") return "---:";
    if (align === "left") return ":---";
    return "---";
  });
  return [
    line(header),
    `| ${separator.join(" | ")} |`,
    ...body.map(line),
  ].join("\n");
}

/**
 * 一列的对齐方式。
 *
 * 只认**明确写出来**的对齐：`align` 属性或行内 `text-align`。CSS 类名带来的
 * 对齐读不到（要算样式表，代价太大且不可靠），这种情况按默认处理——宁可不标，
 * 也不要标错一列。
 *
 * 表头那格优先：作者通常只在表头声明一次对齐，数据格跟着继承。
 */
function columnAlignment(rows: Element[][], index: number): string {
  for (const cells of rows) {
    const cell = cells[index];
    if (!cell) continue;
    const attribute = (cell.getAttribute?.("align") ?? "").trim().toLowerCase();
    if (attribute === "center" || attribute === "right" || attribute === "left") return attribute;
    const style = (cell.getAttribute?.("style") ?? "").toLowerCase();
    const match = /text-align\s*:\s*(left|right|center)/.exec(style);
    if (match?.[1]) return match[1];
  }
  return "";
}

/**
 * 脚注注释前的「跳转回正文」控件。
 *
 * 不按站点写死类名：这个模式在维基、学术站、文档站上到处都是，只是类名各不
 * 相同。按**语义特征**认——元素本身内容只有一个返回箭头/脱字符，且带着指回
 * 页内锚点的链接或公认的 backlink 类名。
 *
 * 判据要求内容极短，正文里正常出现的箭头字符（比如「A ↑ B」这种表格标记）
 * 不会被误伤，因为它们不会独占一个带 backlink 语义的元素。
 */
function isFootnoteBacklink(el: Element): boolean {
  const text = (el.textContent ?? "").trim();
  if (!text || text.length > 2) return false;
  if (!/^[\u2191\u21A9\u02C4^]+$/.test(text)) return false;
  const className = (el.getAttribute?.("class") ?? "").toLowerCase();
  if (/backlink|back-to|cite-back|footnote-back|reversefootnote/.test(className)) return true;
  // 没有约定类名时，看它是不是一个指回页内锚点的链接。
  const href = (el.getAttribute?.("href") ?? "").trim();
  if (href.startsWith("#")) return true;
  const inner = el.querySelector?.("a[href^='#']");
  return inner != null;
}

/** span 在段落、标题、列表项里，或紧挨着一段文字：它是一句话的一部分，不是单独一块。 */
function isRunningTextSpan(el: Element): boolean {
  const parent = el.parentNode as Element | null;
  if (!parent) return false;
  if (/^(p|h[1-6]|li)$/.test((parent.tagName ?? "").toLowerCase())) return true;
  const siblings = Array.from(parent.childNodes ?? []);
  const index = siblings.indexOf(el);
  const isText = (node: Node | undefined) => node?.nodeType === 3 && Boolean(node.textContent?.trim());
  return isText(siblings[index - 1]) || isText(siblings[index + 1]);
}

function hasBlockChild(el: Element): boolean {
  return Array.from(el.childNodes).some((child) => {
    if (child.nodeType !== 1) return false;
    const tag = (child as Element).tagName.toLowerCase();
    return (
      tag === "p" ||
      tag === "div" ||
      tag === "section" ||
      tag === "figure" ||
      tag === "ul" ||
      tag === "ol" ||
      tag === "li" ||
      tag === "blockquote" ||
      tag === "pre" ||
      // 表格与分隔线也是块级。漏了它们，外面套一层 div 的表格会被父元素当成
      // 内联内容压平——换行没了，整张表挤成一行，`| --- |` 跑到行中间，
      // 阅读区就再也认不出这是表格。真实页面（维基的导航模板）里就是这样。
      tag === "table" ||
      tag === "hr" ||
      // 和 table 同理：这几个也是块级。漏掉就会被父元素当内联内容压平，
      // 定义列表的配对、折叠块的小标题、引用的层级全部糊成一行。
      tag === "dl" ||
      tag === "details" ||
      (tag === "img" && inlineImageText(child as Element, (child as Element).getAttribute("alt") ?? "") == null) ||
      tag === "iframe" ||
      tag === "video" ||
      tag === "lite-youtube" ||
      /^h[1-6]$/.test(tag)
    );
  });
}

function collapseInline(value: string): string {
  return value
    .replace(/[ \t\u00a0]+/g, " ")
    .replace(/\n+/g, " ")
    .trim();
}

function normalizeMarkdownWhitespace(value: string): string {
  // Space collapsing must not touch fenced code lines, or indentation-based
  // code (directory trees, Python) is destroyed.
  const lines = value.replace(/\r\n/g, "\n").replace(/[ \t]+\n/g, "\n").split("\n");
  let inFence = false;
  const kept = lines.map((line) => {
    if (/^\s*`{3,}/.test(line)) {
      inFence = !inFence;
      return line;
    }
    if (inFence) return line;
    // 行首缩进有语义（列表层级），只压行内的连续空格。整行一起压会把嵌套
    // 列表的两格缩进压成一格，层级在阅读区就还原不出来了。
    const indent = /^[ \t]*/.exec(line)?.[0] ?? "";
    return indent + line.slice(indent.length).replace(/[ \t]{2,}/g, " ");
  });
  return kept.join("\n").replace(/\n{3,}/g, "\n\n").trim();
}

/**
 * 把正文里的标题层级整体重基到 h2 起。
 *
 * 出口归一化的一部分：**不管来源页面怎么写标题，产出的层级结构必须一致**。
 * 阅读区已经把条目标题按 h1 显示了，正文里再出现 h1 就是第二个「文档标题」——
 * 实测 support.claude.com 一篇 852 字的帮助页里有 4 个 h1，全部渲染成 23pt，
 * 一篇小短文被切成四段巨标题。
 *
 * 只做平移，不压缩：所有标题同时下移相同的量，原有的相对层级差完整保留。
 * 已经从 h2 或更深开始的文档一个字都不动。
 *
 * 围栏代码块里的 `#` 是代码不是标题，必须跳过——否则 Python / Shell 注释会被
 * 当成标题改写，那是**破坏内容**，比排版难看严重得多。
 */
export function rebaseHeadingLevels(markdown: string): string {
  const lines = markdown.split("\n");
  const headingAt: number[] = [];
  let inFence = false;
  let shallowest = 7;

  lines.forEach((line, index) => {
    if (/^\s*(?:```|~~~)/.test(line)) {
      inFence = !inFence;
      return;
    }
    if (inFence) return;
    const match = /^(#{1,6})\s+\S/.exec(line);
    const hashes = match?.[1];
    if (!hashes) return;
    headingAt.push(index);
    shallowest = Math.min(shallowest, hashes.length);
  });

  if (!headingAt.length || shallowest >= 2) return markdown;
  const shift = 2 - shallowest;

  for (const index of headingAt) {
    const line = lines[index];
    if (line === undefined) continue;
    lines[index] = line.replace(/^(#{1,6})(\s+)/, (_, hashes: string, gap: string) => {
      // 上限 6：再深就不是合法 ATX 标题了，宁可让最深的几级挤在一起，
      // 也不能产出 `#######` 这种渲染不出来的东西。
      const level = Math.min(hashes.length + shift, 6);
      return `${"#".repeat(level)}${gap}`;
    });
  }
  return lines.join("\n");
}

const BACK_NAVIGATION_LINK = /^\[(?:←\s*)?(?:back to\b[^\]]{0,40}|返回[^\]]{0,12})\]\([^)]*\)$/iu;

export function stripBoilerplateLines(markdown: string): string {
  const lines = markdown.split("\n");
  const kept = lines.filter((line) => {
    const trimmed = line.trim();
    if (!trimmed) return true;
    if (trimmed.startsWith("![") && trimmed.includes("](")) return true;
    // 整行只是一个「返回列表」的导航链接，不是正文（arena.ai 正文开头的
    // 「Back to All Articles」，2026-10-03 阅读页走查）。
    if (BACK_NAVIGATION_LINK.test(trimmed)) return false;
    for (const marker of BOILERPLATE_LINE_MARKERS) {
      if (trimmed === marker) return false;
      if (trimmed.startsWith(marker) && trimmed.length <= marker.length + 16) return false;
      if (trimmed.includes(marker) && trimmed.length <= marker.length + 8) return false;
    }
    return true;
  });
  return normalizeMarkdownWhitespace(kept.join("\n"));
}

/**
 * Injected: read only single-item metadata from the open Douyin tab.
 * Never walks document.body (that is how feed chrome was captured).
 */
export type DouyinSingleItemMeta = {
  awemeId: string;
  canonicalURL: string;
  title: string;
  author: string | null;
  publishedAt?: string;
  description: string;
  pageURL: string;
  mediaDescriptor?: MediaDescriptor;
  /** True only when the selected DOM <video> proved identity for `awemeId`. */
  mediaIdentityVerified?: boolean;
  stats?: { likes?: string; comments?: string; shares?: string; collects?: string };
  /** 图文帖（图集）的图片 CDN 地址，按页面渲染顺序；视频帖为空。 */
  imageURLs?: string[];
  /** Internal injection handoff only; never copied into ExtractedPage. */
  metadataDiagnostic?: DouyinMetadataDOMDiagnostic;
};

export function extractDouyinSingleItemMetaInPage(): DouyinSingleItemMeta | null {
  const href = document.location.href;
  let awemeId = "";
  try {
    const url = new URL(href);
    for (const key of ["modal_id", "aweme_id", "item_id", "video_id", "group_id"]) {
      const value = url.searchParams.get(key);
      if (value && /^\d{8,25}$/u.test(value)) {
        awemeId = value;
        break;
      }
    }
    if (!awemeId) {
      const pathMatch = url.pathname.match(/\/(?:video|note|share\/video|share\/note)\/(\d{8,25})(?:\/|$)/u);
      if (pathMatch?.[1]) awemeId = pathMatch[1];
    }
  } catch {
    return null;
  }
  if (!awemeId) {
    const modal = href.match(/[?&#]modal_id=(\d{8,25})/u);
    if (modal?.[1]) awemeId = modal[1];
  }

  // Active-video anchoring. Douyin's URL modal_id and page-level
  // og:title/og:description reflect the SSR/first feed item and lag behind
  // vertical scrolling, so anchoring on them captures the previous video. The
  // clip the viewer is actually watching is the reliable anchor: pick the
  // largest visible <video> (currentTime>0 and !paused only break ties, so the
  // main player wins over muted side previews), then read the item id and, via
  // `activeVideoContainer`, the caption/author from its nearest container.
  // Mirrors the shipped douyin-detector getBestVisibleVideo heuristic. Any miss
  // falls back to the URL/og values. Kept fully inline: browser.scripting
  // serializes this function body without module-level helpers.
  let activeVideoContainer: Element | null = null;
  // Distinguishes "no safe scope at all" from "stopped early at a conflicting
  // ancestor but kept a deeper proven-safe one", so the popup diagnostic says
  // which of the two happened instead of collapsing both into one code.
  let identityConflictStoppedClimb = false;
  let dominantVisibleVideo: HTMLVideoElement | null = null;
  let positiveVisibleVideoCount = 0;
  let initialVideoNodeLimit = false;
  try {
    const viewW = document.defaultView?.innerWidth ?? 0;
    const viewH = document.defaultView?.innerHeight ?? 0;
    const videoEls = Array.from(document.querySelectorAll("video")) as HTMLVideoElement[];
    initialVideoNodeLimit = videoEls.length > 1000;
    let bestVideo: HTMLVideoElement | null = null;
    let bestScore = Number.NEGATIVE_INFINITY;
    for (const candidate of videoEls) {
      const rect = candidate.getBoundingClientRect();
      const visibleWidth = Math.max(0, Math.min(rect.right, viewW) - Math.max(rect.left, 0));
      const visibleHeight = Math.max(0, Math.min(rect.bottom, viewH) - Math.max(rect.top, 0));
      if (visibleWidth * visibleHeight > 0 && positiveVisibleVideoCount < 1000) positiveVisibleVideoCount += 1;
      const score = visibleWidth * visibleHeight
        + (candidate.currentTime > 0 ? 1000 : 0)
        + (!candidate.paused && !candidate.ended && candidate.readyState > 0 ? 2000 : 0);
      if (score > bestScore) {
        bestScore = score;
        bestVideo = candidate;
      }
    }
    if (bestVideo && bestScore > 0) {
      dominantVisibleVideo = bestVideo;
      let node: Element | null = bestVideo;
      for (let depth = 0; node && depth < 12; depth += 1) {
        if (node === document.body || node === document.documentElement) break;
        let foundId = "";
        for (const attr of [
          "data-aweme-id", "data-aweme_id", "data-item-id", "data-item_id",
          "data-video-id", "data-video_id", "data-modal-id", "data-group-id",
        ]) {
          const raw = node.getAttribute(attr)?.trim();
          if (raw && /^\d{8,25}$/u.test(raw)) { foundId = raw; break; }
        }
        if (!foundId) {
          const link = node.querySelector(
            "a[href*='/video/'],a[href*='/note/'],a[href*='modal_id='],a[href*='aweme_id=']",
          );
          const linkHref = link?.getAttribute("href") ?? node.getAttribute("href") ?? "";
          const linkMatch = linkHref.match(
            /\/(?:video|note)\/(\d{8,25})|[?&#](?:modal_id|aweme_id|item_id|video_id|group_id)=(\d{8,25})/u,
          );
          if (linkMatch) foundId = linkMatch[1] ?? linkMatch[2] ?? "";
        }
        if (foundId && /^\d{8,25}$/u.test(foundId)) {
          if (!awemeId || foundId === awemeId) {
            awemeId = foundId;
            activeVideoContainer = node;
            break;
          }
          // A neighbouring feed card owns this ancestor. Everything found below
          // it was already proven to name only the locked aweme, so stop the
          // climb and keep it — discarding it here is what left `safeItemScopes`
          // empty and dropped published time and every engagement count on a
          // capture whose title, video and id were all correct.
          identityConflictStoppedClimb = true;
          break;
        }
        if (
          !activeVideoContainer
          && !foundId
          && node.querySelector("[data-e2e='video-desc'],[data-e2e='feed-video-desc'],[data-e2e='browse-video-desc']")
        ) {
          activeVideoContainer = node;
        }
        node = node.parentElement;
      }
    }
  } catch {
    // Keep the URL-derived awemeId and page-level metadata on any DOM error.
  }

  if (!awemeId) return null;

  const shell = new Set([
    "精选", "AI抖音", "关注", "朋友", "我的", "直播", "放映厅", "短剧",
    "推荐", "搜索", "充钻石", "下载电脑客户端", "壁纸", "通知", "消息",
    "投稿", "登录", "客户端", "读屏标签已关闭",
  ]);
  const cleanLines = (raw: string) =>
    raw
      .split(/\n+/u)
      .map((line) => line.trim())
      .filter((line) => {
        if (!line || shell.has(line)) return false;
        if (/^(?:朋友|关注|消息|通知)\s*\d+$/u.test(line)) return false;
        return true;
      })
      .join("\n")
      .trim();

  // Prefer text scoped to the active video's container (so caption/author follow
  // the scrolled clip); fall back to page-level meta only when the container has
  // none. `scopedText` returns the first non-empty match inside the container.
  const scopedText = (selectors: string): string => {
    const scoped = activeVideoContainer?.querySelector(selectors)?.textContent?.trim();
    return scoped || "";
  };
  // Canonical image-post pages use a separate note detail panel rather than
  // the video's old data-e2e caption nodes. Its classes are hashed, but the
  // publish-time row is stable text and sits immediately after the caption.
  // Only use this structural fallback on the exact canonical /note/{id} route:
  // the same panel also contains recommendations, so a broader page-level text
  // search could silently attach another post's caption.
  const dedicatedNoteMetadata = (() => {
    try {
      const url = new URL(href);
      const host = url.hostname.toLowerCase();
      if (host !== "douyin.com" && !host.endsWith(".douyin.com")) return null;
      if (url.pathname !== `/note/${awemeId}`) return null;
      const recognizedItemValues = ["modal_id", "aweme_id", "item_id", "video_id", "group_id"]
        .flatMap((key) => url.searchParams.getAll(key));
      if (recognizedItemValues.some((value) => value !== awemeId)) return null;

      const detail = document.querySelector("[data-e2e='note-detail']");
      if (!detail) return null;
      const timeCandidates = detail.querySelectorAll("span,time");
      // A canonical detail panel normally has only dozens of spans. Refuse an
      // unexpectedly huge tree rather than scanning an unbounded recommendation
      // feed and calling a prefix match proof of identity.
      if (timeCandidates.length > 1_000) return null;
      for (const node of timeCandidates) {
        const value = node.textContent?.trim() ?? "";
        if (!/^发布时间[:：]\s*\d/u.test(value)) continue;
        const captionNode = node.parentElement?.previousElementSibling;
        if (!captionNode) continue;
        const caption = (captionNode.textContent ?? "")
          .replace(/(?:…|\.{3})?\s*展开\s*$/u, "")
          .trim();
        // 不配文字的图文（2026-09-29 实测 /note/7686679401953826553）：文案节点在但是空的。
        // 作者和发布时间照样可信，不能因为没有文案连它们一起丢掉。
        if ((caption.length === 0 || caption.length >= 2) && caption.length <= 5_000 && !/发布时间[:：]/u.test(caption)) {
          const authorBlock = node.parentElement?.parentElement?.parentElement?.previousElementSibling;
          const authorLinks = authorBlock?.querySelectorAll("a[href*='/user/']") ?? [];
          let author = "";
          if (authorLinks.length <= 20) {
            for (const link of authorLinks) {
              const candidate = link.textContent?.replace(/\s+/gu, " ").trim() ?? "";
              if (candidate) { author = candidate; break; }
            }
          }
          return {
            caption,
            ...(author ? { author } : {}),
            publishedRaw: value.replace(/^发布时间[:：]\s*/u, "").trim(),
          };
        }
      }
    } catch {
      // Keep the established active-player and metadata fallbacks below.
    }
    return null;
  })();
  // 视频详情页 /video/{id}（2026-09-29 弹窗实测）：播放器、文案、发布时间都在
  // `video-detail` 面板里，作者卡片在右侧 `related-video` 顶部的 `user-info`。页面上有两个
  // <video>，按播放候选选不出唯一一条，作者、时间、时长因此全丢。只在精确的规范路由上启用，
  // 作者要求页面上所有 `user-info` 指向同一个人，避免把推荐视频的作者安到这条上。
  const dedicatedVideoMetadata = (() => {
    try {
      const url = new URL(href);
      const host = url.hostname.toLowerCase();
      if (host !== "douyin.com" && !host.endsWith(".douyin.com")) return null;
      if (url.pathname !== `/video/${awemeId}` && url.pathname !== `/video/${awemeId}/`) return null;
      const recognizedItemValues = ["modal_id", "aweme_id", "item_id", "video_id", "group_id"]
        .flatMap((key) => url.searchParams.getAll(key));
      if (recognizedItemValues.some((value) => value !== awemeId)) return null;
      const detail = document.querySelector("[data-e2e='video-detail']");
      if (!detail) return null;
      const timeText = detail.querySelector("[data-e2e='detail-video-publish-time']")?.textContent?.trim() ?? "";
      const publishedRaw = /^发布时间[:：]\s*\d/u.test(timeText) ? timeText.replace(/^发布时间[:：]\s*/u, "").trim() : "";
      const authorLinks = Array.from(document.querySelectorAll("[data-e2e='user-info'] a[href*='/user/']"));
      let author = "";
      if (authorLinks.length > 0 && authorLinks.length <= 8) {
        const owners = new Set(authorLinks.map((link) => (link.getAttribute("href") ?? "").split("?")[0]));
        if (owners.size === 1) {
          for (const link of authorLinks) {
            const candidate = link.textContent?.replace(/\s+/gu, " ").trim() ?? "";
            if (candidate) { author = candidate; break; }
          }
        }
      }
      const playerVideos = Array.from(detail.querySelectorAll("[data-e2e='player-container'] video"));
      const durations = playerVideos
        .map((node) => (node as HTMLVideoElement).duration)
        .filter((value) => Number.isFinite(value) && value > 0);
      const durationSeconds = playerVideos.length > 0
        && durations.length === playerVideos.length
        && durations.every((value) => Math.abs(value - durations[0]!) < 1)
        ? durations[0]
        : undefined;
      return {
        ...(author ? { author } : {}),
        ...(publishedRaw ? { publishedRaw } : {}),
        ...(durationSeconds ? { durationSeconds } : {}),
      };
    } catch {
      return null;
    }
  })();
  const ogTitle = document.querySelector("meta[property='og:title']")?.getAttribute("content")?.trim();
  const ogDesc = document.querySelector("meta[property='og:description']")?.getAttribute("content")?.trim();
  const scopedDesc = dedicatedNoteMetadata?.caption || scopedText(
    "[data-e2e='video-desc'],[data-e2e='feed-video-desc'],[data-e2e='browse-video-desc'],[data-e2e='video-desc-content'],[data-e2e='video-desc-text']",
  );
  const stripCaptionChrome = (value: string): string =>
    value.replace(/\s+-\s+抖音.*$/u, "").replace(/(?:…|\.{3})?\s*展开$/u, "").trim();
  // 详情页把长文案折叠成「…展开」，scoped 抓到的只是截断版——末尾常留一个孤零零
  // 的 #（tag 被切掉一半）。og:title 是完整文案，但正如上面所述，信息流里它可能
  // 仍指向 SSR 首条而不是当前条，直接采用会把别的视频标题安到这条上。所以只在
  // 确认 og 版本是这段截断文案的扩展时才升级。
  //
  // 比较必须先归一化：DOM 里的话题是「#日落🌄」（emoji 是真字符），og 里是
  // 「#日落」，逐字前缀匹配必然失败。只留字母数字（含汉字）后再比。
  const captionKey = (value: string): string =>
    value.replace(/[^\p{L}\p{N}]/gu, "").toLowerCase();
  const scopedLooksTruncated = /(?:…|\.{3})?\s*展开$|…$/u.test(scopedDesc.trim());
  const expandedCaption = (() => {
    if (!scopedLooksTruncated) return "";
    const scopedKey = captionKey(stripCaptionChrome(scopedDesc));
    if (!scopedKey) return "";
    for (const candidate of [ogTitle, ogDesc]) {
      const cleaned = stripCaptionChrome(candidate ?? "");
      if (!cleaned) continue;
      const candidateKey = captionKey(cleaned);
      // 必须严格更长，否则拿回来的只是同一段截断文案。
      if (candidateKey.startsWith(scopedKey) && candidateKey.length > scopedKey.length) return cleaned;
    }
    return "";
  })();
  // On the feed the caption is the item's title; only trust og:title when the
  // active container yields no caption of its own.
  const rawTitle = expandedCaption || scopedDesc || ogTitle || document.querySelector("h1")?.textContent?.trim() || document.title || "抖音视频";
  const unprefixedTitle = stripCaptionChrome(rawTitle);
  const description = cleanLines(
    expandedCaption
      || scopedDesc
      || ogDesc
      || document.querySelector("[data-e2e='video-desc']")?.textContent?.trim()
      || document.querySelector("[data-e2e='browse-video-desc']")?.textContent?.trim()
      || document.querySelector("[class*='video-info-detail']")?.textContent?.trim()
      || "",
  );

  // Metadata may live in a sibling action bar rather than inside the player
  // container. Walk only a few common ancestors and accept one only when every
  // explicit aweme identity in that scope names the currently locked item.
  // This keeps a neighboring feed card from lending its author/time/stats.
  const safeItemScopes: Element[] = [];
  const identityAttributeNames = [
    "data-aweme-id", "data-aweme_id", "data-item-id", "data-item_id",
    "data-video-id", "data-video_id", "data-modal-id", "data-group-id",
  ];
  const identityDescendantSelector = [
    "[data-aweme-id]", "[data-aweme_id]", "[data-item-id]", "[data-item_id]",
    "[data-video-id]", "[data-video_id]", "[data-modal-id]", "[data-group-id]",
    "a[href*='/video/']", "a[href*='/note/']", "a[href*='/share/video/']", "a[href*='/share/note/']",
    "a[href*='modal_id=']", "a[href*='aweme_id=']", "a[href*='item_id=']",
    "a[href*='video_id=']", "a[href*='group_id=']",
  ].join(",");
  const addAwemeIDs = (raw: string | null, ids: Set<string>) => {
    if (!raw) return;
    const trimmed = raw.trim();
    if (/^\d{8,25}$/u.test(trimmed)) ids.add(trimmed);
    for (const pattern of [
      /\/(?:video|note|share\/video)\/(\d{8,25})(?:\/|$|[?#])/gu,
      /[?&#](?:modal_id|aweme_id|item_id|video_id|group_id)=(\d{8,25})(?:[&#]|$)/gu,
    ]) {
      let match: RegExpExecArray | null;
      while ((match = pattern.exec(raw)) !== null) if (match[1]) ids.add(match[1]);
    }
  };
  if (activeVideoContainer) {
    let scope: Element | null = activeVideoContainer;
    for (let depth = 0; scope && depth < 6; depth += 1) {
      if (scope === document.body || scope === document.documentElement) break;
      const ids = new Set<string>();
      for (const attributeName of identityAttributeNames) {
        addAwemeIDs(scope.getAttribute(attributeName), ids);
      }
      addAwemeIDs(scope.getAttribute("href"), ids);
      const descendants = typeof scope.querySelectorAll === "function"
        ? scope.querySelectorAll(identityDescendantSelector)
        : [];
      // Do not inspect a prefix and call the ancestor safe: a 121st identity
      // could be another aweme. Refuse this scope and all broader ancestors.
      if (descendants.length > 120) break;
      for (const node of descendants) {
        for (const attributeName of identityAttributeNames) addAwemeIDs(node.getAttribute(attributeName), ids);
        addAwemeIDs(node.getAttribute("href"), ids);
      }
      if (ids.size > 0 && [...ids].every((id) => id === awemeId)) safeItemScopes.push(scope);
      if (ids.size > 0 && [...ids].some((id) => id !== awemeId)) break;
      scope = scope.parentElement;
    }
  }

  // A canonical /video/{id} page sometimes keeps the date/action rail beside
  // an otherwise identity-less player subtree. That is safe to use only when
  // the viewport itself proves there is one dominant video. This is deliberately
  // separate from safeItemScopes: author identity is never relaxed.
  const dedicatedMetadataScopes: Element[] = [];
  let dedicatedIdentityConflict = false;
  let isDedicatedMetadataRoute = false;
  let uniquelyDominantDedicatedVideo = false;
  try {
    const url = new URL(href);
    const host = url.hostname.toLowerCase();
    const canonicalPath = new RegExp(`^/video/${awemeId}$`, "u");
    const recognizedItemQueryKeys = ["modal_id", "aweme_id", "item_id", "video_id", "group_id"];
    const recognizedItemValues = recognizedItemQueryKeys.flatMap((key) => url.searchParams.getAll(key));
    // A feed/modal route is eligible only when every recognized item identity
    // it exposes agrees with the ID already locked from the current player.
    // Multiple parameters are intentionally fail-closed: one neighbouring ID
    // is enough to make this identity-less fallback unsafe.
    const hasOnlyLockedQueryIDs = recognizedItemValues.length > 0
      && recognizedItemValues.every((value) => value === awemeId);
    isDedicatedMetadataRoute = (host === "douyin.com" || host.endsWith(".douyin.com"))
      && ((canonicalPath.test(url.pathname) && recognizedItemValues.length === 0) || hasOnlyLockedQueryIDs);
  } catch {
    // URL parsing already failed above for an invalid page URL.
  }
  if (isDedicatedMetadataRoute && dominantVisibleVideo) {
    const viewportWidth = document.defaultView?.innerWidth ?? 0;
    const viewportHeight = document.defaultView?.innerHeight ?? 0;
    const viewportArea = viewportWidth * viewportHeight;
    const visibleArea = (video: HTMLVideoElement): number => {
      const rect = video.getBoundingClientRect();
      return Math.max(0, Math.min(rect.right, viewportWidth) - Math.max(rect.left, 0))
        * Math.max(0, Math.min(rect.bottom, viewportHeight) - Math.max(rect.top, 0));
    };
    const visibleVideoNodes = document.querySelectorAll("video");
    // Do not materialize an adversarially large NodeList merely to decide if
    // this optional identity-less fallback is available.
    if (visibleVideoNodes.length <= 1000) {
      const visibleVideos = Array.from(visibleVideoNodes) as HTMLVideoElement[];
      const rankedAreas = visibleVideos.map(visibleArea).filter((area) => area > 0).sort((a, b) => b - a);
      const dedicatedVideo = visibleVideos.find((video) => visibleArea(video) === rankedAreas[0]);
      const dominantArea = dedicatedVideo ? visibleArea(dedicatedVideo) : 0;
      const uniquelyDominant = rankedAreas.length === 1
        || (rankedAreas.length > 1
          && dominantArea === rankedAreas[0]
          && dominantArea >= rankedAreas[1]! * 4
          && viewportArea > 0
          && dominantArea >= viewportArea * 0.2);
      if (uniquelyDominant && dedicatedVideo) {
      uniquelyDominantDedicatedVideo = true;
      // Metadata belongs to the player/card, never to the bare <video> node.
      // Starting at the parent also prevents a lower node from looking proven
      // before its actual metadata container has been checked in full.
      let scope: Element | null = dedicatedVideo.parentElement;
      for (let depth = 0; scope && depth < 6; depth += 1) {
        if (scope === document.body || scope === document.documentElement) break;
        // This fallback needs complete identity and sibling-video checks. If a
        // malformed DOM node cannot enumerate descendants, fail closed.
        if (typeof scope.querySelectorAll !== "function") break;
        const ids = new Set<string>();
        for (const attributeName of identityAttributeNames) addAwemeIDs(scope.getAttribute(attributeName), ids);
        addAwemeIDs(scope.getAttribute("href"), ids);
        const descendants = scope.querySelectorAll(identityDescendantSelector);
        // The whole fixed list must fit. A 121st node could carry a conflicting
        // identity, so neither this scope nor any wider scope is usable.
        if (descendants.length > 120) break;
        for (const node of descendants) {
          for (const attributeName of identityAttributeNames) addAwemeIDs(node.getAttribute(attributeName), ids);
          addAwemeIDs(node.getAttribute("href"), ids);
        }
        if ([...ids].some((id) => id !== awemeId)) {
          if (dedicatedMetadataScopes.length === 0) dedicatedIdentityConflict = true;
          break;
        }
        const videosInScope = [
          ...((scope.tagName ?? "").toLowerCase() === "video" ? [scope as HTMLVideoElement] : []),
          ...(Array.from(scope.querySelectorAll("video")) as HTMLVideoElement[]),
        ];
        if (videosInScope.some((video) => video !== dedicatedVideo && visibleArea(video) > 0)) {
          break;
        }
        // An explicit locked identity belongs to safeItemScopes. This fallback
        // exists only for the verified identity-less canonical-player layout.
        if (ids.size === 0) dedicatedMetadataScopes.push(scope);
        scope = scope.parentElement;
      }
      }
    }
  }
  const metadataScopes: ParentNode[] = [...safeItemScopes, ...dedicatedMetadataScopes];
  const author = dedicatedNoteMetadata?.author || dedicatedVideoMetadata?.author || (() => {
    // The nickname element also carries screen-reader-only badge labels
    // ("认证徽章" and friends) as real text nodes, so textContent alone yields
    // "王自如AI认证徽章". Prefer the element's own direct text nodes — the
    // nickname itself — and strip badge wording from whatever remains.
    const cleanNickname = (raw: string): string => {
      let value = raw
        .replace(/(?:官方|企业|个人|机构)?认证(?:徽章|信息|标识)?/gu, "")
        .replace(/已认证/gu, "")
        .replace(/\s+/gu, " ")
        .trim();
      const carriesProfileCounters = /(?:粉丝|获赞)\s*[\d.,]+\s*[万千亿]?/u.test(value);
      if (carriesProfileCounters) {
        value = value.replace(/(?:已(?:关注)?|关注)\s*$/u, "").trim();
      }
      // 作者信息块把昵称与「粉丝 2918 获赞 76.4万 关注」连在一起，textContent
      // 会拼成「迟遇粉丝2918获赞76.4万关注」。只从尾部逐段剥，避免误伤本身
      // 带「关注」「喜欢」字样的昵称。
      let previous = "";
      while (value && value !== previous) {
        previous = value;
        value = value
          .replace(/(?:粉丝|获赞|关注|作品|喜欢|朋友)\s*[\d.,]*\s*[万千亿]?\s*$/u, "")
          .trim();
      }
      return value;
    };
    // 逗号选择器返回的是文档顺序第一个匹配，不是这里的书写顺序——宽泛的
    // `user-info`（整块作者信息）会因此赢过专用昵称节点。必须逐个按优先级试。
    const nicknameSelectors = [
      "[data-e2e='feed-video-nickname']",
      "[data-e2e='video-author-info-nickname']",
      "[data-e2e='user-info']",
    ];
    for (const scope of safeItemScopes) {
      let node: Element | null = null;
      for (const selector of nicknameSelectors) {
        node = scope.querySelector(selector);
        if (node) break;
      }
      if (!node) continue;
      const directText = Array.from(node.childNodes ? node.childNodes : [])
        .filter((child) => child.nodeType === 3)
        .map((child) => child.textContent ?? "")
        .join("")
        .trim();
      const value = cleanNickname(directText || node.textContent?.trim() || "");
      if (value) return value;
    }
    return null;
  })();
  // Caption elements in some feed layouts include the author/time row as a
  // leading text node. The selector above avoids that broad container; this
  // second guard keeps a stored title clean when the DOM shape still joins it.
  // 与 douyin-detect.ts 的 stripTrailingDouyinHashtags 同一条规则。这个函数是
  // 用 `func:` 注入的，够不着模块作用域，只能内联一份。
  const stripTrailingHashtags = (value: string): string => {
    const stripped = value
      .replace(/\s+#\s*$/u, "")
      // `#` 紧跟 ASCII 字母/数字时不当标签：那是 `C#`、`F#` 这类名字的一部分。
      // 判据的完整理由见 douyin-detect.ts 的同名函数。
      .replace(/(?<![0-9A-Za-z])(?:\s*#[^\s#]+)+\s*$/u, "")
      .trim();
    return stripped || value;
  };
  const title = stripTrailingHashtags((() => {
    if (!unprefixedTitle) return "抖音视频";
    // 没写文案的作品，抖音拿「{作者}在抖音记录美好生活{日期}」当标题（2026-09-29 实测）。
    // 这句没有信息量，换成谁的作品；作者和日期另有字段。
    const placeholder = /^\s*@?(.*?)\s*在抖音[,，]?记录美好生活\s*\d{0,8}\s*$/u.exec(unprefixedTitle);
    if (placeholder) {
      const owner = (author || placeholder[1] || "").trim();
      return owner ? `${owner}的抖音作品` : "抖音作品";
    }
    if (!author) return unprefixedTitle;
    const escapedAuthor = author.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
    const authorPrefix = new RegExp(`^\\s*@?${escapedAuthor.replace(/^@/u, "@?")}\\s*`, "u");
    const withoutAuthor = unprefixedTitle.replace(authorPrefix, "");
    if (withoutAuthor === unprefixedTitle) return unprefixedTitle;
    const withoutRelativeTime = withoutAuthor.replace(
      /^(?:[·•|｜,，]\s*)?(?:(?:\d+\s*(?:秒|分钟|小时|天|周|月|年)\s*前)|刚刚|昨天|前天)(?:\s*[·•|｜,，])?\s*/u,
      "",
    ).trim();
    return withoutRelativeTime || unprefixedTitle;
  })());
  let publishedSelectorHit = false;
  // Inline copy of normalizeDouyinPublishedText: the injected function must
  // stay self-contained (browser.scripting serializes only this body).
  const normalizePublished = (raw: string): string | undefined => {
    const cleaned = String(raw || "").replace(/^[\s·•|｜,，]+|[\s·•|｜,，]+$/gu, "").trim();
    if (!cleaned) return undefined;
    if (/^\d{4}-\d{2}-\d{2}T/.test(cleaned)) return cleaned;
    const now = new Date();
    const dayMs = 86400000;
    const dateText = (year: number, month: number, day: number) => `${year}年${month}月${day}日`;
    const fromOffset = (milliseconds: number) => {
      const shifted = new Date(now.getTime() - milliseconds);
      return dateText(shifted.getFullYear(), shifted.getMonth() + 1, shifted.getDate());
    };
    const parseSegment = (segment: string): string | undefined => {
      let match = segment.match(/^(\d{4})[年.-](\d{1,2})[月.-](\d{1,2})日?$/u);
      if (match) return dateText(Number(match[1]), Number(match[2]), Number(match[3]));
      match = segment.match(/^(\d{1,2})[月.-](\d{1,2})日?$/u);
      if (match) {
        let year = now.getFullYear();
        const candidate = new Date(year, Number(match[1]) - 1, Number(match[2]));
        if (candidate.getTime() - now.getTime() > dayMs) year -= 1;
        return dateText(year, Number(match[1]), Number(match[2]));
      }
      if (/^刚刚$/u.test(segment)) return dateText(now.getFullYear(), now.getMonth() + 1, now.getDate());
      match = segment.match(/^(\d+)\s*秒前$/u);
      if (match) return fromOffset(Number(match[1]) * 1000);
      match = segment.match(/^(\d+)\s*分钟前$/u);
      if (match) return fromOffset(Number(match[1]) * 60000);
      match = segment.match(/^(\d+)\s*小时前$/u);
      if (match) return fromOffset(Number(match[1]) * 3600000);
      if (/^昨天/u.test(segment)) return fromOffset(dayMs);
      if (/^前天/u.test(segment)) return fromOffset(2 * dayMs);
      match = segment.match(/^(\d+)\s*天前$/u);
      if (match) return fromOffset(Number(match[1]) * dayMs);
      match = segment.match(/^(\d+)\s*周前$/u);
      if (match) return fromOffset(Number(match[1]) * 7 * dayMs);
      return undefined;
    };
    const segments = cleaned.split(/[·•|｜]/u).map((part) => part.trim()).filter(Boolean);
    for (const segment of segments) {
      const parsed = parseSegment(segment);
      if (parsed) return parsed;
    }
    return cleaned;
  };
  const publishedAt = (() => {
    if (dedicatedNoteMetadata?.publishedRaw) return normalizePublished(dedicatedNoteMetadata.publishedRaw);
    if (dedicatedVideoMetadata?.publishedRaw) return normalizePublished(dedicatedVideoMetadata.publishedRaw);
    for (const scope of metadataScopes) {
      const datetimeNode = scope.querySelector("time[datetime]");
      if (datetimeNode) publishedSelectorHit = true;
      const datetime = datetimeNode?.getAttribute("datetime")?.trim();
      if (datetime) return normalizePublished(datetime);
      const textNode = scope.querySelector("[data-e2e*='publish'],[data-e2e*='create-time'],[class*='publish-time'],[class*='create-time']");
      if (textNode) publishedSelectorHit = true;
      const text = textNode?.textContent?.trim();
      if (text) return normalizePublished(text);
    }
    return undefined;
  })();

  const canonicalKind: "video" | "note" = /\/(?:share\/)?note\//u.test(
    (() => {
      try { return new URL(href).pathname; } catch { return ""; }
    })(),
  ) ? "note" : "video";
  let canonicalURL = `https://www.douyin.com/${canonicalKind}/${awemeId}`;
  const videoNodes = document.querySelectorAll("video");
  let mediaDescriptor: MediaDescriptor | undefined;
  let mediaIdentityVerified = false;
  // Keep this bound inside the injected function: browser.scripting serializes
  // the function body without module-level helpers or constants.
  const maximumMediaCandidates = 1000;
  if (videoNodes.length > maximumMediaCandidates) {
    mediaDescriptor = {
      kind: "unsupported",
      pageURL: href,
      canonicalURL,
      platform: "douyin",
      transcriptionCapability: "unavailable",
      failureReason: "multiple_candidates",
      selectionReason: "ambiguous",
      playbackState: "unknown",
      ...(author ? { author } : {}),
    };
  } else if (videoNodes.length > 0) {
    const videos = Array.from(videoNodes) as HTMLVideoElement[];
    const viewportWidth = document.defaultView?.innerWidth ?? 0;
    const viewportHeight = document.defaultView?.innerHeight ?? 0;
    const activeElement = document.activeElement;
    const identityAttributeNames = [
      "data-aweme-id", "data-aweme_id", "data-item-id", "data-item_id",
      "data-video-id", "data-video_id", "data-modal-id", "data-group-id",
    ];
    const addAwemeIds = (raw: string | null | undefined, ids: Set<string>) => {
      if (!raw) return;
      const trimmed = raw.trim();
      if (/^\d{8,25}$/u.test(trimmed)) ids.add(trimmed);
      for (const pattern of [
        /\/(?:video|note|share\/video|share\/note)\/(\d{8,25})(?:\/|$|[?#])/gu,
        /[?&#](?:modal_id|aweme_id|item_id|video_id|group_id)=(\d{8,25})(?:[&#]|$)/gu,
      ]) {
        let match: RegExpExecArray | null;
        while ((match = pattern.exec(raw)) !== null) {
          if (match[1]) ids.add(match[1]);
        }
      }
    };
    const boundedAwemeIdsForVideo = (video: HTMLVideoElement): string[] => {
      let current: Element | null = video;
      // Nearest identity-bearing container wins. The fixed depth and two
      // querySelector probes per level avoid whole-page/card-grid traversal.
      for (let depth = 0; current && depth < 12; depth += 1) {
        if (current === document.body || current === document.documentElement) break;
        const ids = new Set<string>();
        for (const attributeName of identityAttributeNames) {
          addAwemeIds(current.getAttribute(attributeName), ids);
        }
        addAwemeIds(current.getAttribute("href"), ids);
        const matchingLink = current.querySelector(
          `a[href*='/video/${awemeId}'],a[href*='modal_id=${awemeId}'],a[href*='aweme_id=${awemeId}']`,
        );
        addAwemeIds(matchingLink?.getAttribute("href"), ids);
        const identityLink = current.querySelector(
          "a[href*='/video/'],a[href*='modal_id='],a[href*='aweme_id=']",
        );
        addAwemeIds(identityLink?.getAttribute("href"), ids);
        if (ids.size > 0) return [...ids];
        current = current.parentElement;
      }
      return [];
    };
    const candidates = videos.map((video) => {
      const rect = video.getBoundingClientRect();
      const visibleWidth = Math.max(0, Math.min(rect.right, viewportWidth) - Math.max(rect.left, 0));
      const visibleHeight = Math.max(0, Math.min(rect.bottom, viewportHeight) - Math.max(rect.top, 0));
      const centerX = (rect.left + rect.right) / 2;
      const centerY = (rect.top + rect.bottom) / 2;
      const playbackState: NonNullable<MediaDescriptor["playbackState"]> = video.ended
        ? "ended"
        : video.readyState === 0
          ? "notLoaded"
          : video.paused
            ? "paused"
            : "playing";
      return {
        video,
        playing: !video.paused && !video.ended && video.readyState > 0,
        recentlyInteracted: activeElement === video || (activeElement != null && video.contains(activeElement)),
        visibleArea: visibleWidth * visibleHeight,
        viewportCenterDistance: Math.hypot(centerX - viewportWidth / 2, centerY - viewportHeight / 2),
        playbackState,
        boundAwemeIds: boundedAwemeIdsForVideo(video),
      };
    });

    let pool = candidates.map((_, index) => index);
    let selectedIndex: number | undefined;
    let selectionReason: NonNullable<MediaDescriptor["selectionReason"]> = "ambiguous";
    const identityMatches = pool.filter((index) => {
      const ids = candidates[index]!.boundAwemeIds;
      return ids.length > 0 && ids.every((id) => id === awemeId);
    });
    const activeDetailContainer = (() => {
      try {
        const url = new URL(href);
        const host = url.hostname.toLowerCase();
        if (host !== "douyin.com" && !host.endsWith(".douyin.com")) return null;
        if (url.pathname !== `/video/${awemeId}` && url.pathname !== `/video/${awemeId}/`) return null;
        const recognizedItemValues = ["modal_id", "aweme_id", "item_id", "video_id", "group_id"]
          .flatMap((key) => url.searchParams.getAll(key));
        if (recognizedItemValues.some((value) => value !== awemeId)) return null;
        const detailNodes = typeof document.querySelectorAll === "function"
          ? Array.from(document.querySelectorAll("[data-e2e='video-detail']"))
          : [];
        if (detailNodes.length === 1) return detailNodes[0]!;
        if (detailNodes.length > 1) return null;
        return document.querySelector("[data-e2e='video-detail']");
      } catch {
        return null;
      }
    })();
    const isVideoInContainer = (container: Element, video: HTMLVideoElement): boolean => {
      if (typeof container.contains === "function" && container.contains(video)) return true;
      if (typeof container.querySelectorAll === "function") {
        if (Array.from(container.querySelectorAll("video")).includes(video)) return true;
      }
      let current: Element | null = video;
      for (let depth = 0; current && depth < 16; depth += 1) {
        if (current === container) return true;
        current = current.parentElement;
      }
      return false;
    };
    let detailContainerMatches: number[] = [];
    if (identityMatches.length === 0 && activeDetailContainer) {
      const containerIds = new Set<string>();
      if (typeof activeDetailContainer.getAttribute === "function") {
        for (const attributeName of identityAttributeNames) {
          addAwemeIds(activeDetailContainer.getAttribute(attributeName), containerIds);
        }
        addAwemeIds(activeDetailContainer.getAttribute("href"), containerIds);
      }
      const containerHasOtherId = [...containerIds].some((id) => id !== awemeId);
      if (!containerHasOtherId) {
        const inDetail = pool.filter((index) => isVideoInContainer(activeDetailContainer, candidates[index]!.video));
        const detailHasOtherIdentity = inDetail.some((index) =>
          candidates[index]!.boundAwemeIds.some((id) => id !== awemeId),
        );
        if (inDetail.length === 1 && !detailHasOtherIdentity) {
          detailContainerMatches = inDetail;
        }
      }
    }

    // 只有能证明属于当前作品的 <video>（boundAwemeIds 明确指向当前 awemeId，
    // 或在规范 /video/{id} 详情页的唯一激活详情容器内且仅此一条）才允许进入候选。
    // 没有身份证据时绝不按 playing/可见面积/屏幕中心猜直链，返回 multiple_candidates 交给后台兜底。
    if (identityMatches.length > 0) {
      pool = identityMatches;
      mediaIdentityVerified = true;
    } else if (detailContainerMatches.length === 1) {
      pool = detailContainerMatches;
      mediaIdentityVerified = true;
    } else {
      pool = [];
      mediaIdentityVerified = false;
    }

    if (pool.length === 0) {
      // No identity-verified <video> for the locked aweme; leave selectedIndex undefined.
    } else if (pool.length === 1) {
      selectedIndex = pool[0];
      selectionReason = "singleCandidate";
    } else {
      const playing = pool.filter((index) => candidates[index]!.playing);
      if (playing.length === 1) {
        selectedIndex = playing[0];
        selectionReason = "playing";
      } else {
        if (playing.length > 1) pool = playing;
        const interacted = pool.filter((index) => candidates[index]!.recentlyInteracted);
        if (interacted.length === 1) {
          selectedIndex = interacted[0];
          selectionReason = "recentInteraction";
        } else {
          if (interacted.length > 1) pool = interacted;
          let maxArea = Number.NEGATIVE_INFINITY;
          for (const index of pool) maxArea = Math.max(maxArea, candidates[index]!.visibleArea);
          const largest = pool.filter((index) => candidates[index]!.visibleArea === maxArea);
          if (largest.length === 1) {
            selectedIndex = largest[0];
            selectionReason = "largestVisibleArea";
          } else {
            pool = largest;
            let minDistance = Number.POSITIVE_INFINITY;
            for (const index of pool) {
              minDistance = Math.min(minDistance, candidates[index]!.viewportCenterDistance);
            }
            const nearest = pool.filter((index) => candidates[index]!.viewportCenterDistance === minDistance);
            if (nearest.length === 1) {
              selectedIndex = nearest[0];
              selectionReason = "nearestViewportCenter";
            }
          }
        }
      }
    }

    if (selectedIndex === undefined) {
      mediaIdentityVerified = false;
      mediaDescriptor = {
        kind: "unsupported",
        pageURL: href,
        canonicalURL,
        platform: "douyin",
        transcriptionCapability: "unavailable",
        failureReason: "multiple_candidates",
        candidateCount: candidates.length,
        selectionReason: "ambiguous",
        playbackState: "unknown",
        ...(author ? { author } : {}),
      };
    } else {
      const selected = candidates[selectedIndex]!;
      const video = selected.video;
      const sourceNode = video.querySelector("source");
      const source = (video.currentSrc || video.src || video.getAttribute("src") || sourceNode?.getAttribute("src") || "").trim();
      const mimeType = video.getAttribute("type") || sourceNode?.getAttribute("type") || undefined;
      let kind: MediaDescriptor["kind"] = "unsupported";
      let transcriptionCapability: MediaDescriptor["transcriptionCapability"] = "unavailable";
      let failureReason: MediaDescriptor["failureReason"];
      let ephemeralPlaybackURL: string | undefined;
      if (video.mediaKeys != null) {
        failureReason = "drm_or_encrypted";
      } else if (/^(?:blob|mediasource|data):/u.test(source)) {
        kind = "browserSessionOnly"; failureReason = "blob_or_mse";
      } else if (!source) {
        kind = "browserSessionOnly"; failureReason = video.readyState === 0 ? "video_not_loaded" : "no_transferable_source";
      } else {
        try {
          const parsed = new URL(source, href);
          const type = (mimeType ?? "").toLowerCase().split(";", 1)[0]?.trim() ?? "";
          if (parsed.protocol !== "https:") {
            kind = "browserSessionOnly"; failureReason = "browser_session_required";
          } else if (parsed.pathname.toLowerCase().endsWith(".m3u8") || type.includes("mpegurl")) {
            kind = "hls"; transcriptionCapability = "conditional"; ephemeralPlaybackURL = parsed.toString();
          } else {
            const path = parsed.pathname.toLowerCase();
            const hostname = parsed.hostname.toLowerCase();
            const isDouyinVODHost = hostname === "douyinvod.com" || hostname.endsWith(".douyinvod.com");
            const isDouyinPlayPath = /^\/aweme\/v1\/(?:web\/)?play(?:\/|$)/u.test(path);
            if (/\.(?:mp4|mov)$/u.test(path) || type === "video/mp4" || type === "video/quicktime" || isDouyinVODHost || isDouyinPlayPath) {
              kind = "directFile"; transcriptionCapability = "supported"; ephemeralPlaybackURL = parsed.toString();
            } else {
              failureReason = "unsupported_media_type";
            }
          }
        } catch {
          failureReason = "unknown";
        }
      }
      mediaDescriptor = {
        kind,
        pageURL: href,
        canonicalURL,
        platform: "douyin",
        ...(ephemeralPlaybackURL ? { ephemeralPlaybackURL } : {}),
        ...(mimeType ? { mimeType } : {}),
        ...(author ? { author } : {}),
        transcriptionCapability,
        ...(failureReason ? { failureReason } : {}),
        ...(Number.isFinite(video.duration) && video.duration > 0 ? { durationSeconds: video.duration } : {}),
        candidateCount: candidates.length,
        selectionReason,
        playbackState: selected.playbackState,
      };
    }
  }
  if (mediaDescriptor && !mediaDescriptor.durationSeconds && dedicatedVideoMetadata?.durationSeconds) {
    mediaDescriptor = { ...mediaDescriptor, durationSeconds: dedicatedVideoMetadata.durationSeconds };
  }

  // DOM-based stats extraction (fallback for when __INITIAL_STATE__ is unavailable).
  // Multi-video feeds must stay scoped to the active item's identity container;
  // never fill missing fields from the whole document, even with one <video>.
  const statScopes: ParentNode[] = metadataScopes;
  const dedicatedStatPanel: ParentNode | null = statScopes.length > 0
    ? null
    : dedicatedNoteMetadata
      ? document.querySelector("[data-e2e='note-detail']")
      : dedicatedVideoMetadata
        ? document.querySelector("[data-e2e='video-detail']")
        : null;
  let statSelectorHitMask = 0;
  const countFrom = (raw: string): string | undefined => {
    const match = raw.trim().match(/[\d][\d,.]*(?:\s*[万亿wWkKmM])?/u);
    return match?.[0]?.replace(/\s+/gu, "");
  };
  const readStat = (bit: number, selectors: string[], ariaKeyword: RegExp): string | undefined => {
    const semanticSignal = (node: Element): boolean => {
      const candidates: Element[] = [];
      let current: Element | null = node;
      for (let depth = 0; current && depth <= 3; depth += 1) {
        candidates.push(current);
        if (current.previousElementSibling) candidates.push(current.previousElementSibling);
        if (current.nextElementSibling) candidates.push(current.nextElementSibling);
        current = current.parentElement;
      }
      return candidates.some((candidate) => ariaKeyword.test([
        candidate.getAttribute("aria-label") ?? "",
        candidate.getAttribute("title") ?? "",
        candidate.getAttribute("data-e2e") ?? "",
        candidate.getAttribute("class") ?? "",
      ].join(" ")));
    };
    // 规范详情页（/note/{id}、/video/{id}，上面两段已验过路由与条目号）没有带身份的 scope，
    // 但互动栏就在详情面板里。面板也装着推荐列表，所以同一个选择器在面板里只能命中一个节点。
    if (dedicatedStatPanel) {
      for (const selector of selectors) {
        const nodes = dedicatedStatPanel.querySelectorAll(selector);
        if (nodes.length !== 1) continue;
        statSelectorHitMask |= bit;
        const value = countFrom(nodes[0]!.textContent ?? "");
        if (value) return value;
      }
    }
    for (const scope of statScopes) {
      for (const selector of selectors) {
        const node = scope.querySelector(selector);
        if (node) statSelectorHitMask |= bit;
        const value = countFrom(node?.textContent ?? "");
        if (value) return value;
      }
      for (const node of Array.from(scope.querySelectorAll("[aria-label]"))) {
        const label = node.getAttribute("aria-label")?.trim() ?? "";
        if (!ariaKeyword.test(label)) continue;
        statSelectorHitMask |= bit;
        const value = countFrom(label);
        if (value) return value;
      }
    }
    // Selector names change frequently, but this fallback must never relax
    // item identity: unlike the established selector/aria path, it does not
    // inspect identity-less dedicated metadata scopes. First collect at most
    // 200 numeric candidates. Seeing a 201st discards the entire scope so a
    // favorable early node cannot bias an oversized action region.
    for (const scope of safeItemScopes) {
      const candidates: Element[] = [];
      const nodes = scope.querySelectorAll("*");
      let exceededCandidateLimit = false;
      for (let index = 0; index < nodes.length; index += 1) {
        const node = nodes[index]!;
        const raw = node.textContent ?? "";
        if (!/^\s*\d+(?:\.\d+)?\s*[万亿wWkKmM]?\s*$/u.test(raw)) continue;
        if (candidates.length === 200) {
          exceededCandidateLimit = true;
          break;
        }
        candidates.push(node);
      }
      if (exceededCandidateLimit) continue;
      for (const node of candidates) {
        if (!semanticSignal(node)) continue;
        statSelectorHitMask |= bit;
        const value = countFrom(node.textContent ?? "");
        if (value) return value;
      }
    }
    return undefined;
  };
  const domStats = {
    likes: readStat(1,
      ["[data-e2e='video-player-digg']", "[data-e2e='like-count']", "[data-e2e='digg-count']", "[data-e2e='video-like-count']", "[data-e2e='feed-video-like-count']", "[data-e2e='feed-video-digg-count']", "[data-e2e='browse-video-like-count']"],
      /digg|like|praise|点赞|喜欢|赞/iu,
    ),
    comments: readStat(2,
      ["[data-e2e='video-player-comment']", "[data-e2e='feed-comment-icon']", "[data-e2e='comment-count']", "[data-e2e='video-comment-count']", "[data-e2e='feed-video-comment-count']", "[data-e2e='browse-video-comment-count']"],
      /评论|comment/iu,
    ),
    shares: readStat(4,
      ["[data-e2e='video-player-share']", "[data-e2e='share-count']", "[data-e2e='video-share-count']", "[data-e2e='feed-video-share-count']", "[data-e2e='browse-video-share-count']"],
      /分享|转发|share/iu,
    ),
    collects: readStat(8,
      ["[data-e2e='video-player-collect']", "[data-e2e='collect-count']", "[data-e2e='favorite-count']", "[data-e2e='video-collect-count']", "[data-e2e='video-favorite-count']", "[data-e2e='feed-video-collect-count']", "[data-e2e='feed-video-favorite-count']", "[data-e2e='browse-video-collect-count']", "[data-e2e='browse-video-favorite-count']"],
      /收藏|collect|favou?rite/iu,
    ),
  };
  const definedDomStats: { likes?: string; comments?: string; shares?: string; collects?: string } = {};
  if (domStats.likes !== undefined) definedDomStats.likes = domStats.likes;
  if (domStats.comments !== undefined) definedDomStats.comments = domStats.comments;
  if (domStats.shares !== undefined) definedDomStats.shares = domStats.shares;
  if (domStats.collects !== undefined) definedDomStats.collects = domStats.collects;
  const hasDomStats = Object.keys(definedDomStats).length > 0;
  const scopeRejectCode: DouyinMetadataDOMDiagnostic["scopes"]["rejectCode"] =
    dedicatedMetadataScopes.length > 0
      ? "dominant_video_proof"
      : safeItemScopes.length > 0
        ? (identityConflictStoppedClimb ? "identity_conflict_stopped" : "none")
        : dedicatedIdentityConflict || activeVideoContainer ? "identity_conflict" : "not_dedicated";
  const routeRejectCode: DouyinMetadataDOMDiagnostic["route"]["rejectCode"] = isDedicatedMetadataRoute
    ? "none"
    : "non_canonical_route";
  const videoRejectCode: DouyinMetadataDOMDiagnostic["video"]["rejectCode"] = initialVideoNodeLimit
    ? "video_node_limit"
    : positiveVisibleVideoCount === 0
      ? "no_visible_video"
      : isDedicatedMetadataRoute && !uniquelyDominantDedicatedVideo
        ? "not_uniquely_dominant"
        : "none";

  // 图文帖（图集）的图片只从 DOM 读。SSR 水合数据实测在弹层页和详情页都不
  // 含这条 aweme（精确命中恒为否），而同源 detail API 需要 session cookie，
  // V1 信封的契约又把 usedCookie 锁死为 false。页面渲染出来的 <img> 是唯一
  // 既拿得到、又不动用 cookie 的来源。
  const imageURLs: string[] = [];
  try {
    const galleryURL = (raw: string | null | undefined): string => {
      const trimmed = (raw ?? "").trim();
      if (!trimmed || trimmed.length > 2048) return "";
      try {
        const url = new URL(trimmed, href);
        if (url.protocol !== "https:") return "";
        const host = url.hostname.toLowerCase();
        if (host !== "douyinpic.com" && !host.endsWith(".douyinpic.com")) return "";
        // 抖音自己在图片地址上标了用途，这比任何 DOM 位置启发式都准：
        // 图文帖正片图是 biz_tag=aweme_images（路径同时带 tplv-dy-aweme-images），
        // 评论区配图是 biz_tag=aweme_comment，头像与推荐位封面没有这个标记。
        // 实测同一页面上三类混在一起：只收正片图，7 张的帖子才不会收成 19 张。
        const isGalleryImage = url.searchParams.get("biz_tag") === "aweme_images"
          || /tplv-dy-aweme-images/u.test(url.pathname);
        if (!isGalleryImage) return "";
        return url.href;
      } catch {
        return "";
      }
    };
    // 抖音图文帖本身最多 35 张。收得比这还多，说明圈进的不是这条帖子的图集。
    const maximumGallery = 35;
    const addImage = (raw: string | null | undefined) => {
      if (imageURLs.length >= maximumGallery) return;
      const url = galleryURL(raw);
      if (url && !imageURLs.includes(url)) imageURLs.push(url);
    };
    const collectFrom = (root: ParentNode): string[] => {
      const found: string[] = [];
      if (typeof root.querySelectorAll !== "function") return found;
      const nodes = root.querySelectorAll("img");
      if (nodes.length > 200) return found;
      for (const node of nodes) {
        // 懒加载版式把真实地址放在 srcset 的第一个候选里。
        const srcset = node.getAttribute("srcset");
        for (const raw of [
          node.getAttribute("src"),
          srcset ? srcset.split(",")[0]?.trim().split(/\s+/u)[0] : null,
        ]) {
          const url = galleryURL(raw);
          if (url && !found.includes(url)) found.push(url);
        }
      }
      return found;
    };
    // metadataScopes 是从内到外的祖先链。只认最靠内、第一个出图的那层：再往外
    // 一层就会把右侧推荐列表的封面圈进来（实测 7 张的帖子一路收到 30 张）。
    // 某层一次收超过 35 张就是已经越界，更外层只会更宽，直接放弃 scope 路径。
    for (const scope of metadataScopes) {
      const found = collectFrom(scope);
      if (found.length > maximumGallery) break;
      if (found.length > 0) {
        for (const url of found) addImage(url);
        break;
      }
    }
    if (imageURLs.length === 0) {
      // 搜索页弹层没有任何通过身份校验的 scope（实测 safeCount 0）。biz_tag 已经
      // 精确到正片图，所以这里按 DOM 顺序全页收即可——不能按可见面积筛，轮播里
      // 还没滚到的 slide 面积为 0，那正是要保住的几张。
      const nodes = document.querySelectorAll("img");
      if (nodes.length <= 1000) {
        for (const node of nodes) {
          addImage(node.getAttribute("src"));
          const srcset = node.getAttribute("srcset");
          if (srcset) addImage(srcset.split(",")[0]?.trim().split(/\s+/u)[0]);
        }
      }
    }
  } catch {
    // 图片是增量信息，读取失败不影响这条抓取的其余部分。
  }

  if (imageURLs.length > 0) {
    canonicalURL = `https://www.douyin.com/note/${awemeId}`;
    mediaDescriptor = undefined;
  }

  return {
    awemeId,
    canonicalURL,
    title,
    author,
    ...(publishedAt ? { publishedAt } : {}),
    description,
    pageURL: href,
    ...(mediaDescriptor ? { mediaDescriptor, mediaIdentityVerified } : {}),
    ...(hasDomStats ? { stats: definedDomStats } : {}),
    ...(imageURLs.length > 0 ? { imageURLs } : {}),
    metadataDiagnostic: {
      route: { eligible: isDedicatedMetadataRoute, rejectCode: routeRejectCode },
      video: {
        positiveVisibleCount: positiveVisibleVideoCount,
        dominantVideoCount: dominantVisibleVideo ? 1 : 0,
        rejectCode: videoRejectCode,
      },
      scopes: { safeCount: safeItemScopes.length, dedicatedCount: dedicatedMetadataScopes.length, rejectCode: scopeRejectCode },
      dom: {
        publishedSelectorHit,
        statSelectorHitMask,
        statAcceptedCount: Object.keys(definedDomStats).length,
      },
    },
  };
}
