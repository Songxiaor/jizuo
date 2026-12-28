import { describe, expect, it, vi } from "vitest";
import {
  attachDetectedMedia,
  captureBodyLacksProse,
  enrichXCaptureWithTitleFallback,
  extractBilibiliPage,
  extractCurrentPage,
  extractXiaohongshuPage,
  formatXDisplayTitle,
  gitHubBlobTitle,
  gitHubRepoSlug,
  formatXPostProse,
  isXProfileChromeImageURL,
  isXVideoThumbnailURL,
  isMediumProfileChromeImageURL,
  isRedditPostURL,
  communityPlatformForURL,
  resolveResponsiveImageURL,
  resolveZhihuAnswerMetadata,
  stripDouyinCaptionPrefix,
  stripBoilerplateLines,
  xMediaDedupeKey,
} from "../src/content/extract";
import { validateCapture } from "../src/contract";

type FakeNode = {
  nodeType: number;
  textContent?: string | null;
  tagName?: string;
  childNodes?: FakeNode[];
  parentNode?: FakeNode | null;
  attrs?: Record<string, string>;
  getAttribute?: (name: string) => string | null;
  querySelectorAll?: (selector: string) => FakeNode[];
  querySelector?: (selector: string) => FakeNode | null;
  cloneNode?: (deep?: boolean) => FakeNode;
  closest?: (selector: string) => FakeNode | null;
  remove?: () => void;
  contains?: (node: FakeNode | null) => boolean;
  getBoundingClientRect?: () => { left: number; top: number; right: number; bottom: number };
  paused?: boolean;
  ended?: boolean;
  readyState?: number;
  duration?: number;
  poster?: string;
  mediaKeys?: unknown;
};

const TEXT = 3;
const ELEMENT = 1;

function text(value: string): FakeNode {
  return { nodeType: TEXT, textContent: value };
}

function el(tag: string, children: FakeNode[] = [], attrs: Record<string, string> = {}): FakeNode {
  const node: FakeNode = {
    nodeType: ELEMENT,
    tagName: tag.toUpperCase(),
    childNodes: children,
    parentNode: null,
    attrs: { ...attrs },
    textContent: children.map((c) => c.textContent ?? "").join(""),
    getAttribute: (name) => attrs[name] ?? null,
    querySelectorAll: (selector) => collectMatching(node, selector),
    querySelector: (selector) => collectMatching(node, selector)[0] ?? null,
    cloneNode: () => structuredCloneNode(node),
    closest: (selector) => {
      let current: FakeNode | null = node;
      const groups = selector.split(",").map((value) => value.trim()).filter(Boolean);
      while (current) {
        if (groups.some((group) => matchesSimple(current!, group))) return current;
        current = current.parentNode ?? null;
      }
      return null;
    },
    remove: () => {
      const parent = node.parentNode;
      if (!parent?.childNodes) return;
      parent.childNodes = parent.childNodes.filter((child) => child !== node);
      parent.textContent = parent.childNodes.map((c) => c.textContent ?? "").join("");
      node.parentNode = null;
    },
    contains: (target) => target === node || (node.childNodes ?? []).some((child) => child.contains?.(target) ?? child === target),
    getBoundingClientRect: () => ({ left: 100, top: 100, right: 740, bottom: 460 }),
    paused: true,
    ended: false,
    readyState: 4,
    duration: 42,
    poster: attrs.poster ?? "",
    mediaKeys: null,
  };
  for (const child of children) child.parentNode = node;
  return node;
}

function structuredCloneNode(node: FakeNode): FakeNode {
  if (node.nodeType === TEXT) return text(node.textContent ?? "");
  const children = (node.childNodes ?? []).map(structuredCloneNode);
  return el((node.tagName ?? "div").toLowerCase(), children, { ...(node.attrs ?? {}) });
}

function collectMatching(root: FakeNode, selector: string): FakeNode[] {
  // Real querySelectorAll returns matches in tree order; comma is OR, not group-concat.
  const groups = selector.split(",").map((s) => s.trim()).filter(Boolean);
  const results: FakeNode[] = [];
  const seen = new Set<FakeNode>();
  // Support descendant combinators (`.a .b`): match the final simple selector on
  // the node, then satisfy the preceding parts against any ancestor chain, the
  // way a real querySelector does. Single-segment selectors stay a plain match.
  const matchesGroup = (node: FakeNode, group: string): boolean => {
    const path = group.split(/\s+/).filter(Boolean);
    if (path.length === 0 || !matchesSimple(node, path[path.length - 1]!)) return false;
    let index = path.length - 2;
    let ancestor = node.parentNode ?? null;
    while (index >= 0 && ancestor) {
      if (matchesSimple(ancestor, path[index]!)) index -= 1;
      ancestor = ancestor.parentNode ?? null;
    }
    return index < 0;
  };
  const matchesAny = (node: FakeNode): boolean =>
    groups.some((group) => matchesGroup(node, group));
  const walk = (node: FakeNode) => {
    if (node.nodeType === ELEMENT && matchesAny(node) && !seen.has(node)) {
      seen.add(node);
      results.push(node);
    }
    for (const child of node.childNodes ?? []) walk(child);
  };
  walk(root);
  return results;
}

function matchesSimple(node: FakeNode, selector: string): boolean {
  if (node.nodeType !== ELEMENT) return false;
  const tag = (node.tagName ?? "").toLowerCase();
  const attrs = node.attrs ?? {};
  const classNames = new Set((attrs.class ?? "").split(/\s+/u).filter(Boolean));

  const idMatch = selector.match(/^([a-z0-9-]+)?#([a-z0-9_-]+)$/iu);
  if (idMatch) {
    if (idMatch[1] && idMatch[1].toLowerCase() !== tag) return false;
    return (attrs.id ?? "") === idMatch[2];
  }

  const classMatch = selector.match(/^([a-z0-9-]+)?((?:\.[a-z0-9_-]+)+)$/iu);
  if (classMatch) {
    if (classMatch[1] && classMatch[1].toLowerCase() !== tag) return false;
    return classMatch[2]!.split(".").filter(Boolean).every((name) => classNames.has(name));
  }

  // tag[attr='value'], [attr*='value'], tag, or a[href]
  const re = /^([a-z0-9-]+)?(?:\[([a-z0-9_-]+)(?:([*^$]?=)['"]([^'"]*)['"])?\])?$/i;
  const m = selector.match(re);
  if (!m) {
    // fallback: plain tag
    return selector.toLowerCase() === tag;
  }
  const [, tagPart, attrName, operator, attrValue] = m;
  if (tagPart && tagPart.toLowerCase() !== tag) return false;
  if (attrName) {
    const actual = attrs[attrName];
    if (actual == null) return false;
    if (operator === "=" && actual !== attrValue) return false;
    if (operator === "*=" && !actual.includes(attrValue ?? "")) return false;
    if (operator === "^=" && !actual.startsWith(attrValue ?? "")) return false;
    if (operator === "$=" && !actual.endsWith(attrValue ?? "")) return false;
  }
  return true;
}

function makeDocument(options: {
  title: string;
  href: string;
  root: FakeNode;
  selection?: string;
  activityName?: string;
  /** When set, document-level tweetText query returns this text (legacy simple tests). */
  tweetText?: string;
}): Document {
  const body = el("body", [options.root]);

  const docQuery = (selector: string): FakeNode | null => {
    if (selector === "#js_content") {
      if ((options.root as { __id?: string }).__id === "js_content") return options.root;
      if (options.root.getAttribute?.("id") === "js_content") return options.root;
      return null;
    }
    if (selector === "#img-content") return null;
    if (selector === "#activity-name") {
      return options.activityName ? el("span", [text(options.activityName)]) : null;
    }
    if (selector === "[data-testid='tweetText']" && options.tweetText) {
      return el("span", [text(options.tweetText)], { "data-testid": "tweetText" });
    }
    if (selector === "h1") return collectMatching(body, "h1")[0] ?? null;
    if (selector === "meta[property='og:title']") return null;
    if (selector === "[itemprop='articleBody']") return null;
    if (selector === "article, main") {
      return collectMatching(body, "article")[0] ?? collectMatching(body, "main")[0] ?? null;
    }
    return collectMatching(body, selector)[0] ?? null;
  };

  const doc = {
    title: options.title,
    location: { href: options.href },
    defaultView: {
      getSelection: () => ({ toString: () => options.selection ?? "" }),
      innerWidth: 1280,
      innerHeight: 720,
    },
    activeElement: null,
    querySelector: docQuery,
    querySelectorAll: (selector: string) => {
      if (selector === "[data-testid='tweetText']" && options.tweetText) {
        return [el("span", [text(options.tweetText)], { "data-testid": "tweetText" })];
      }
      return collectMatching(body, selector);
    },
    body,
    documentElement: body,
  };
  return doc as unknown as Document;
}

describe("page extraction", () => {
  it("recognizes only concrete community post URLs", () => {
    expect(communityPlatformForURL("https://news.ycombinator.com/item?id=123")).toBe("hacker-news");
    expect(communityPlatformForURL("https://www.v2ex.com/t/123")).toBe("v2ex");
    expect(communityPlatformForURL("https://stackoverflow.com/questions/123/example")).toBe("stack-overflow");
    expect(communityPlatformForURL("https://dev.to/alice/a-post-123")).toBe("dev-to");
    expect(communityPlatformForURL("https://linux.do/t/topic/2756623")).toBe("discourse");
    expect(communityPlatformForURL("https://news.ycombinator.com/news")).toBeUndefined();
  });

  it("captures a Hacker News story and the comments rendered in the current page", () => {
    const root = el("main", [
      el("div", [el("a", [text("Show HN: A local-first reader")], { href: "https://example.test/project" })], { class: "titleline" }),
      el("div", [el("span", [text("alice")], { class: "hnuser" }), el("span", [text("2 hours ago")], { class: "age" })], { class: "subtext" }),
      el("div", [el("p", [text("This story explains the design and the tradeoffs in enough detail.")])], { class: "toptext" }),
      el("tr", [
        el("span", [text("bob")], { class: "hnuser" }),
        el("span", [text("1 hour ago")], { class: "age" }),
        el("div", [text("The comment adds an important implementation detail.")], { class: "commtext" }),
      ], { class: "comtr", id: "987" }),
    ]);
    const result = extractCurrentPage(makeDocument({
      title: "Show HN: A local-first reader | Hacker News",
      href: "https://news.ycombinator.com/item?id=123&utm_source=test",
      root,
    }));
    expect(result.title).toBe("Show HN: A local-first reader");
    expect(result.url).toBe("https://news.ycombinator.com/item?id=123");
    expect(result.text).toContain("author: \"alice\"");
    expect(result.text).toContain("## 评论与回复（当前页面已加载 1）");
    expect(result.text).toContain("**bob**");
  });

  it("captures a V2EX topic and loaded replies without navigation cards", () => {
    const root = el("main", [
      el("h1", [text("怎样设计可靠的抓取器")]),
      el("div", [el("a", [text("alice")]), text(" · 3 小时前")], { class: "topic_info" }),
      el("div", [el("div", [el("p", [text("正文需要准确保留段落，同时不能把侧边栏卷进来。")])], { class: "markdown_body" })], { class: "topic_content" }),
      el("div", [
        el("a", [text("bob")], { class: "dark" }), el("span", [text("2 小时前")], { class: "ago" }),
        el("div", [text("回复补充了一个可复现的边界条件。")], { class: "reply_content" }),
      ], { class: "cell", id: "r_456" }),
    ]);
    const result = extractCurrentPage(makeDocument({ title: "V2EX Topic", href: "https://www.v2ex.com/t/123", root }));
    expect(result.text).toContain("# 怎样设计可靠的抓取器");
    expect(result.text).toContain("回复补充了一个可复现的边界条件");
    expect(result.text).not.toContain("V2EX Topic");
  });

  it("captures Stack Overflow question, answers and comments as one useful record", () => {
    const question = el("div", [
      el("div", [el("p", [text("How can I preserve article structure while extracting a page?")])], { class: "js-post-body" }),
      el("div", [
        el("span", [text("alice")], { class: "comment-user" }),
        el("span", [text("Use a semantic root first.")], { class: "comment-copy" }),
      ], { class: "comment" }),
      el("a", [text("questioner")], { class: "user-details" }),
      el("time", [text("2026-08-16")]),
    ], { id: "question" });
    const answer = el("div", [
      el("div", [el("p", [text("Start with platform-specific selectors, then use a generic fallback.")])], { class: "js-post-body" }),
      el("div", [el("a", [text("answerer")])], { class: "user-details" }),
      el("time", [text("2026-08-16")]),
    ], { class: "answer", "data-answerid": "55" });
    const root = el("main", [el("div", [el("h1", [text("Reliable DOM extraction")])], { id: "question-header" }), question, answer]);
    const result = extractCurrentPage(makeDocument({
      title: "Reliable DOM extraction - Stack Overflow",
      href: "https://stackoverflow.com/questions/123/reliable-dom-extraction",
      root,
    }));
    expect(result.title).toBe("Reliable DOM extraction");
    expect(result.text).toContain("Start with platform-specific selectors");
    expect(result.text).toContain("Use a semantic root first");
  });

  it("takes the Stack Overflow asker, not the last editor, as the author (2026-10-03)", () => {
    const signature = (name: string, classes: string) => el("div", [
      el("div", [el("a", [text(name)])], { class: "user-details" }),
    ], { class: classes });
    const question = el("div", [
      el("div", [el("p", [text("Why is processing a sorted array faster than an unsorted one?")])], { class: "js-post-body" }),
      signature("an-editor", "post-signature"),
      signature("the-asker", "post-signature owner"),
    ], { id: "question" });
    const root = el("main", [el("div", [el("h1", [text("Sorted array")])], { id: "question-header" }), question]);
    const result = extractCurrentPage(makeDocument({
      title: "Sorted array - Stack Overflow",
      href: "https://stackoverflow.com/questions/11227809/sorted-array",
      root,
    }));
    expect(result.text).toContain('author: "the-asker"');
    expect(result.text).not.toContain('author: "an-editor"');
  });

  it("captures dev.to and Discourse post bodies with their loaded discussion", () => {
    const dev = el("main", [
      el("header", [
        el("a", [], { href: "/alice" }),
        el("a", [text("Alice")], { class: "crayons-link fw-bold", href: "/alice" }),
        el("h1", [text("Building a robust content adapter")]),
        el("a", [text("#testing")], { class: "crayons-tag", href: "/t/testing" }),
      ], { id: "main-title", class: "crayons-article__header__meta" }),
      el("div", [el("p", [text("The article body contains the complete implementation rationale.")])], { id: "article-body" }),
      el("div", [
        el("div", [text("A useful comment about testing the adapter.")], { class: "comment__body" }),
        el("div", [el("a", [text("reader")])], { class: "comment__header" }),
      ], { class: "comment" }),
    ], { id: "comments-container" });
    const devResult = extractCurrentPage(makeDocument({ title: "dev.to article", href: "https://dev.to/alice/robust-adapter-123", root: dev }));
    expect(devResult.title).toBe("Building a robust content adapter");
    expect(devResult.text).toContain('author: "Alice"');
    expect(devResult.text).not.toContain("# Building a robust content adapter #testing");
    expect(devResult.text).toContain("complete implementation rationale");
    expect(devResult.text).toContain("A useful comment about testing");

    const discourse = el("main", [
      el("h1", [text("社区抓取的正确边界")]),
      el("article", [el("div", [text("首帖正文解释了为什么只抓当前已渲染内容。")], { class: "cooked" })], { id: "post_1" }),
      el("article", [
        el("a", [text("reply-user")], { "data-user-card": "reply-user" }),
        el("time", [text("2026-08-16")]),
        el("div", [text("这条回复给出了平台变化时的失败语义。")], { class: "cooked" }),
      ], { id: "post_2" }),
    ]);
    const discourseResult = extractCurrentPage(makeDocument({ title: "linux.do", href: "https://linux.do/t/topic/2756623", root: discourse }));
    expect(discourseResult.text).toContain("首帖正文解释了为什么");
    expect(discourseResult.text).toContain("这条回复给出了平台变化时的失败语义");
    expect(discourseResult.text).not.toContain("## 评论与回复（当前页面已加载 2）");
  });

  it("reports community login, security challenge and changed DOM states instead of archiving shells", () => {
    const login = extractCurrentPage(makeDocument({
      title: "登录 V2EX",
      href: "https://www.v2ex.com/t/123",
      root: el("main", [el("p", [text("请登录后继续阅读")]), el("input", [], { type: "password" })]),
    }));
    expect(login.captureIssue).toBe("CAPTURE_LOGIN_WALL");

    const challenge = extractCurrentPage(makeDocument({
      title: "Just a moment...",
      href: "https://linux.do/t/topic/2756623",
      root: el("main", [text("Checking your browser before accessing. Enable JavaScript and cookies to continue")]),
    }));
    expect(challenge.captureIssue).toBe("CAPTURE_SECURITY_CHALLENGE");

    const changed = extractCurrentPage(makeDocument({
      title: "Hacker News",
      href: "https://news.ycombinator.com/item?id=123",
      root: el("main", [el("div", [text("The expected story root is no longer present.")])]),
    }));
    expect(changed.captureIssue).toBe("CAPTURE_PAGE_LOAD_FAILED");
    expect(changed.completeness).toBe("unknown");
  });
  it("removes an author and relative-time prefix from a Douyin caption, but never returns empty", () => {
    expect(stripDouyinCaptionPrefix("@吴小杰 · 6天前为什么别人都是六改五？", "吴小杰"))
      .toBe("为什么别人都是六改五？");
    expect(stripDouyinCaptionPrefix("吴小杰 刚刚", "吴小杰")).toBe("吴小杰 刚刚");
  });

  it("keeps WeChat as an article/image capture even when the DOM contains video", () => {
    const page = {
      title: "公众号图文",
      url: "https://mp.weixin.qq.com/s/demo",
      text: "这是一篇包含正文图片和内嵌视频的公众号文章。",
      characterCount: 23,
      method: "rendered_dom" as const,
    };
    const media = {
      kind: "directFile" as const,
      pageURL: page.url,
      canonicalURL: page.url,
      platform: "wechat" as const,
      ephemeralPlaybackURL: "https://mmbiz.qpic.cn/video.mp4",
      transcriptionCapability: "supported" as const,
    };

    expect(attachDetectedMedia(page, media).mediaDescriptor).toBeUndefined();
    expect(attachDetectedMedia(page, { ...media, platform: "generic" }).mediaDescriptor).toBeDefined();
  });

  it("prefers article structure and keeps paragraphs instead of collapsing to one line", () => {
    const article = el("article", [
      el("h2", [text("一、先纠正一个认知")]),
      el("p", [text("本文用于验证 LinkDigest 的当前页面捕获链路。")]),
      el("p", [text("它不包含账号、Cookie 或真实私人内容。")]),
      el("ul", [el("li", [text("第一条")]), el("li", [text("第二条")])]),
    ]);
    const result = extractCurrentPage(
      makeDocument({
        title: "Fixed Test Article",
        href: "https://example.test/article",
        root: article,
      }),
    );
    expect(result.text).toContain("当前页面捕获链路");
    expect(result.text).toContain("## 一、先纠正一个认知");
    expect(result.text).toContain("- 第一条");
    expect(result.text).toContain("\n\n");
    expect(result.text.indexOf("当前页面捕获链路")).toBeLessThan(result.text.indexOf("它不包含账号"));
    expect(result.text.split("\n\n").length).toBeGreaterThan(1);
    expect(result.characterCount).toBe([...result.text].length);
    expect(result.completeness).toBeUndefined();
  });

  it("keeps YouTube and direct videos in article order and drops ad iframes", () => {
    const article = el("article", [
      el("p", [text("开头说明。")]),
      el("iframe", [], {
        src: "https://www.youtube.com/embed/8_JZehVSRAI",
        title: "产品演示",
      }),
      el("p", [text("中间说明。")]),
      el("video", [el("source", [], { src: "https://cdn.example.test/demo.mp4", type: "video/mp4" })]),
      el("p", [text("结尾说明。")]),
      el("iframe", [], { src: "https://ads.example.test/pixel" }),
    ]);
    const result = extractCurrentPage(
      makeDocument({
        title: "混排长文",
        href: "https://blog.example.test/mixed",
        root: article,
      }),
    );
    const intro = result.text.indexOf("开头说明。");
    const youtube = result.text.indexOf('<!--LDVIDEO kind="youtube"');
    const middle = result.text.indexOf("中间说明。");
    const direct = result.text.indexOf('<!--LDVIDEO kind="direct"');
    const ending = result.text.indexOf("结尾说明。");
    expect(intro).toBeGreaterThan(-1);
    expect(youtube).toBeGreaterThan(intro);
    expect(middle).toBeGreaterThan(youtube);
    expect(direct).toBeGreaterThan(middle);
    expect(ending).toBeGreaterThan(direct);
    expect(result.text).toContain('id="8_JZehVSRAI"');
    expect(result.text).toContain("https://www.youtube.com/watch?v=8_JZehVSRAI");
    expect(result.text).toContain("https://cdn.example.test/demo.mp4");
    expect(result.text).toContain('title="产品演示"');
    expect(result.text).not.toContain("ads.example.test");
  });

  it("does not persist signed playback URLs or duplicate a YouTube watch page player", () => {
    const signed = el("article", [
      el("p", [text("签名流不应入库。")]),
      el("video", [], {
        src: "https://cdn.example.test/clip.mp4?token=secret&expires=999",
      }),
    ]);
    const signedResult = extractCurrentPage(
      makeDocument({
        title: "签名视频",
        href: "https://blog.example.test/signed",
        root: signed,
      }),
    );
    expect(signedResult.text).toContain('<!--LDVIDEO kind="unknown"');
    expect(signedResult.text).not.toContain("token=secret");
    expect(signedResult.text).not.toContain("cdn.example.test/clip.mp4");

    const watch = el("article", [
      el("iframe", [], { src: "https://www.youtube.com/embed/8_JZehVSRAI" }),
      el("p", [text("观看页说明。")]),
    ]);
    const watchResult = extractCurrentPage(
      makeDocument({
        title: "YouTube",
        href: "https://www.youtube.com/watch?v=8_JZehVSRAI",
        root: watch,
      }),
    );
    expect(watchResult.text).toContain("观看页说明。");
    expect(watchResult.text).not.toContain("<!--LDVIDEO");
  });

  it("keeps a WeChat article video in the body instead of promoting the page to a video capture", () => {
    const article = el("div", [
      el("p", [text("公众号正文里夹着一段演示。")]),
      el("video", [], { src: "https://mmbiz.qpic.cn/demo.mp4" }),
      el("p", [text("后面还有文字。")]),
    ], { id: "js_content" });
    const result = extractCurrentPage(
      makeDocument({
        title: "公众号图文",
        href: "https://mp.weixin.qq.com/s/demo",
        root: article,
      }),
    );
    expect(result.text).toContain("公众号正文里夹着一段演示。");
    expect(result.text).toContain('<!--LDVIDEO kind="direct"');
    expect(result.text).toContain("https://mmbiz.qpic.cn/demo.mp4");
    expect(result.text.indexOf("公众号正文里夹着一段演示。"))
      .toBeLessThan(result.text.indexOf("<!--LDVIDEO"));
    expect(result.mediaDescriptor).toBeUndefined();
  });

  it("marks a legitimate whole-document fallback as visible-only", () => {
    const result = extractCurrentPage(makeDocument({
      title: "Simple page",
      href: "https://example.test/simple",
      root: el("div", [
        el("p", [text("这是没有 article 或 main 标记、但仍有可读正文的简单页面。")]),
      ]),
    }));

    expect(result.text).toContain("仍有可读正文");
    expect(result.completeness).toBe("visible_only");
    expect(result.captureIssue).toBeUndefined();
  });

  it("rejects a Gmail application shell unless the user selected text", () => {
    const shell = el("main", [
      el("h1", [text("Gmail")]),
      el("p", [text("收件箱 2465 已加星标 已发邮件 正在提取邮件")]),
    ]);
    const blocked = extractCurrentPage(makeDocument({
      title: "Gmail",
      href: "https://mail.google.com/mail/u/0/#inbox/fixture",
      root: shell,
    }));
    expect(blocked.captureIssue).toBe("CAPTURE_APP_SHELL");

    const selected = extractCurrentPage(makeDocument({
      title: "Gmail",
      href: "https://mail.google.com/mail/u/0/#inbox/fixture",
      root: shell,
      selection: "用户明确选中的一小段文字",
    }));
    expect(selected.captureIssue).toBeUndefined();
    expect(selected.method).toBe("selection");
  });

  it("rejects GitHub blob load errors instead of saving the file chrome", () => {
    const result = extractCurrentPage(makeDocument({
      title: "08_Dynamic_workflows.ipynb",
      href: "https://github.com/example/repo/blob/main/08_Dynamic_workflows.ipynb",
      root: el("main", [
        el("p", [text("Uh oh! There was an error while loading. Please reload this page.")]),
        el("p", [text("Open in github.dev Collapse file tree Files Latest commit")]),
      ]),
    }));

    expect(result.captureIssue).toBe("CAPTURE_PAGE_LOAD_FAILED");
  });

  it("rejects login walls and navigation-only whole pages", () => {
    const login = extractCurrentPage(makeDocument({
      title: "Sign in",
      href: "https://example.test/login",
      root: el("main", [
        el("h1", [text("登录")]),
        el("input", [], { type: "password" }),
        el("p", [text("请输入密码后继续访问具体内容")]),
      ]),
    }));
    expect(login.captureIssue).toBe("CAPTURE_LOGIN_WALL");

    const links = Array.from({ length: 12 }, (_, index) =>
      el("a", [text(`导航${index}`)], { href: `/nav/${index}` }));
    const navigation = extractCurrentPage(makeDocument({
      title: "Directory",
      href: "https://example.test/directory",
      root: el("div", links),
    }));
    expect(navigation.captureIssue).toBe("CAPTURE_NAVIGATION_ONLY");
  });

  it("rejects security challenge and throttle shells instead of community posts", () => {
    const cloudflare = extractCurrentPage(makeDocument({
      title: "Just a moment...",
      href: "https://www.nodeseek.com/post-7922-1",
      root: el("main", [
        el("h1", [text("Just a moment...")]),
        el("p", [text("Enable JavaScript and cookies to continue")]),
      ]),
    }));
    expect(cloudflare.captureIssue).toBe("CAPTURE_SECURITY_CHALLENGE");

    const throttled = extractCurrentPage(makeDocument({
      title: "提示信息",
      href: "https://hostloc.com/thread-1175760-1-1.html",
      root: el("main", [el("p", [text("休息下，一会见")])]),
    }));
    expect(throttled.captureIssue).toBe("CAPTURE_SECURITY_CHALLENGE");
  });

  it("uses a GitHub blob document heading and falls back to its filename", () => {
    const markdown = el("article", [
      el("h1", [text("第 1 章 FDE 的崛起")]),
      el("p", [text("这是文件正文，不是全站搜索对话框。")]),
    ], { class: "markdown-body" });
    const root = el("main", [
      el("h1", [text("Search code, repositories, users, issues, pull requests...")]),
      markdown,
    ]);
    const documentLike = makeDocument({
      title: "Search code, repositories, users, issues, pull requests...",
      href: "https://github.com/xdash/book/blob/main/01-%E7%AC%AC1%E7%AB%A0.md",
      root,
    });
    const result = extractCurrentPage(documentLike);
    expect(gitHubBlobTitle(documentLike)).toBe("第 1 章 FDE 的崛起");
    expect(result.title).toBe("第 1 章 FDE 的崛起");

    const fallback = makeDocument({
      title: "GitHub",
      href: "https://github.com/example/repo/blob/main/notebooks/08_Dynamic_workflows.ipynb",
      root: el("main", [el("p", [text("Notebook content rendered successfully.")])]),
    });
    expect(gitHubBlobTitle(fallback)).toBe("08_Dynamic_workflows.ipynb");
  });

  it("captures only the linux.do first post and keeps emoji images inline", () => {
    const emoji = "https://cdn.ldstatic.com/images/emoji/twemoji/joy.png?v=15";
    const articleImage = "https://cdn3.ldstatic.com/optimized/article.png";
    const favicon = "https://cdn.example.net/favSD.ico";
    const cooked = el("div", [
      el("p", [text("正文开头，作者在这里说明申请软著的完整流程。")]),
      el("p", [
        text("不行就改一下 "),
        el("img", [], { class: "emoji", alt: ":joy:", title: ":joy:", src: emoji, width: "20", height: "20" }),
        text(" 然后继续。"),
      ]),
      el("img", [], { alt: "正文配图", src: articleImage, width: "690", height: "485" }),
    ], { class: "cooked" });
    const firstPost = el("div", [
      el("img", [], { alt: "作者头像", src: "https://cdn.example.net/avatar.png" }),
      el("div", [text("作者卡片和阅读时间")], { class: "topic-meta-data" }),
      cooked,
    ], { id: "post_1", class: "topic-post" });
    const root = el("main", [
      el("link", [], { rel: "shortcut icon", href: favicon, type: "image/x-icon" }),
      firstPost,
      el("div", [text("回复头像与互动区不属于首帖正文")], { class: "topic-post" }),
    ]);

    const result = extractCurrentPage(makeDocument({
      title: "全网最详细的软著申请指北",
      href: "https://linux.do/t/topic/2756623",
      root,
    }));

    expect(result.text).toContain("不行就改一下 :joy: 然后继续。");
    expect(result.text).toContain(`![正文配图](${articleImage})`);
    expect(result.text).not.toContain(emoji);
    expect(result.text).not.toContain("作者卡片和阅读时间");
    expect(result.text).not.toContain("回复头像与互动区");
    expect(result.faviconURL).toBe(favicon);
  });

  it("captures a Reddit single post plus the comments rendered in the current page", () => {
    const postImage = "https://preview.redd.it/workflow.png?width=1200&format=png";
    const postBody = el("div", [
      el("p", [text("I want to share how I interact with Claude Code.")]),
      el("ol", [
        el("li", [text("Always use Git and keep each task in its own context.")]),
        el("li", [text("Measure and audit instead of guessing from memory.")]),
      ]),
      el("img", [], { alt: "workflow screenshot", src: postImage }),
    ], { id: "t3_1vmey7d-post-rtjson-content" });
    const post = el("shreddit-post", [
      el("div", [postBody], { slot: "text-body" }),
    ], {
      id: "t3_1vmey7d",
      permalink: "/r/ClaudeCode/comments/1vmey7d/my_claude_code_workflow_after_months_of_daily_use/",
      "post-title": "My Claude Code workflow after months of daily use",
      author: "oxmannnn",
      "subreddit-prefixed-name": "r/ClaudeCode",
      score: "419",
      "created-timestamp": "2026-08-12T13:59:47.653000+0000",
      "comment-count": "3",
    });
    const firstComment = el("shreddit-comment", [
      el("div", [
        el("p", [text("I always maintain a MISTAKES.md file.")]),
      ], { slot: "comment" }),
    ], {
      thingid: "t1_p3cqx7l",
      author: "thabxi",
      depth: "0",
      score: "45",
      created: "2026-08-13T00:50:58.981000+0000",
      permalink: "/r/ClaudeCode/comments/1vmey7d/comment/p3cqx7l/",
      "aria-hidden": "false",
    });
    const reply = el("shreddit-comment", [
      el("div", [
        el("p", [text("Knowing the error in advance helps prioritize fixes.")]),
      ], { slot: "comment" }),
    ], {
      thingid: "t1_p3evfj0",
      author: "LividCan4323",
      depth: "1",
      score: "3",
      created: "2026-08-13T09:49:24.096000+0000",
      permalink: "/r/ClaudeCode/comments/1vmey7d/comment/p3evfj0/",
      "aria-hidden": "false",
    });
    const sidebarCard = el("article", [
      el("p", [text("you are out of usage credits.")]),
    ]);
    const recommendedPost = el("shreddit-post", [
      el("div", [el("p", [text("A neighboring recommendation that is not the current post.")])], { slot: "text-body" }),
    ], {
      id: "t3_neighbor",
      permalink: "/r/ClaudeCode/comments/neighbor/not_the_current_post/",
      "post-title": "Neighboring recommendation",
      author: "wrong-author",
    });
    const favicon = el("link", [], {
      rel: "icon shortcut",
      href: "https://www.redditstatic.com/shreddit/assets/favicon/64x64.png",
    });
    const documentLike = makeDocument({
      title: "My Claude Code workflow after months of daily use : r/ClaudeCode",
      href: "https://www.reddit.com/r/ClaudeCode/comments/1vmey7d/my_claude_code_workflow_after_months_of_daily_use/?utm_source=share",
      root: el("main", [sidebarCard, recommendedPost, post, firstComment, reply, favicon]),
    });

    expect(isRedditPostURL(documentLike.location.href)).toBe(true);
    const result = extractCurrentPage(documentLike);
    expect(result.title).toBe("My Claude Code workflow after months of daily use");
    expect(result.url).toBe("https://www.reddit.com/r/ClaudeCode/comments/1vmey7d/my_claude_code_workflow_after_months_of_daily_use/");
    expect(result.text).toContain('author: "oxmannnn"');
    expect(result.text).toContain('published: "2026-08-12T13:59:47.653000+00:00"');
    expect(result.text).toContain('comments: "3"');
    expect(result.text).toContain("> r/ClaudeCode · Reddit score 419");
    expect(result.text).toContain("I want to share how I interact with Claude Code.");
    expect(result.text).toContain(`![workflow screenshot](${postImage})`);
    expect(result.text).toContain("## 评论（当前页面已加载 2 / 页面显示 3）");
    expect(result.text).toContain("**u/thabxi** · score 45");
    expect(result.text).toContain("**u/LividCan4323** · score 3");
    expect(result.text).toContain("https://www.reddit.com/r/ClaudeCode/comments/1vmey7d/comment/p3evfj0/");
    expect(result.text).not.toContain("you are out of usage credits");
    expect(result.text).not.toContain("neighboring recommendation");
    expect(result.faviconURL).toBe("https://www.redditstatic.com/shreddit/assets/favicon/64x64.png");
    expect(result.completeness).toBe("visible_only");

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: documentLike,
    });
    try {
      expect(extractCurrentPage()).toEqual(result);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("captures a Reddit image post without inventing a text body", () => {
    const imageURL = "https://i.redd.it/eclipse.jpeg";
    const post = el("shreddit-post", [], {
      id: "t3_image",
      permalink: "/r/pics/comments/image/eclipse/",
      "post-title": "Solar eclipse",
      "post-type": "image",
      "content-href": imageURL,
      author: "photographer",
      "subreddit-prefixed-name": "r/pics",
      score: "5738",
      "comment-count": "51",
    });
    const documentLike = makeDocument({
      title: "Solar eclipse : r/pics",
      href: "https://www.reddit.com/r/pics/comments/image/eclipse/",
      root: el("main", [post]),
    });

    const result = extractCurrentPage(documentLike);
    expect(result.captureIssue).toBeUndefined();
    expect(result.text).toContain("> r/pics · Reddit score 5738");
    expect(result.text).toContain(`![Solar eclipse](${imageURL})`);
    expect(result.text).not.toContain("Reddit 帖子结构已变化");
  });

  it("rejects a Reddit login wall instead of capturing the page shell", () => {
    const documentLike = makeDocument({
      title: "Log in - Reddit",
      href: "https://www.reddit.com/r/private/comments/abc123/restricted/",
      root: el("main", [
        el("h1", [text("Log in")]),
        el("input", [], { type: "password" }),
        el("p", [text("Log in with your password to continue.")]),
      ]),
    });
    const result = extractCurrentPage(documentLike);
    expect(result.captureIssue).toBe("CAPTURE_LOGIN_WALL");
    expect(result.text).not.toContain("Log in with your password");
  });

  it("rejects a changed Reddit post body shape instead of falling back to a sidebar card", () => {
    const documentLike = makeDocument({
      title: "Reddit changed fixture",
      href: "https://www.reddit.com/r/ClaudeCode/comments/changed/post/",
      root: el("main", [
        el("article", [el("p", [text("you are out of usage credits.")])]),
        el("shreddit-post", [
          el("div", [text("Post chrome without a stable text-body slot")], { slot: "future-body" }),
        ], { id: "t3_changed", "post-title": "Changed post" }),
      ]),
    });
    const result = extractCurrentPage(documentLike);
    expect(result.captureIssue).toBe("CAPTURE_PAGE_LOAD_FAILED");
    expect(result.text).not.toContain("you are out of usage credits");
  });

  it("drops wechat-style chrome lines and related-reading tails", () => {
    const lazyImage = "https://mmbiz.qpic.cn/mmbiz_jpg/example/640?wx_fmt=jpeg";
    const root = el("div", [
      el("p", [text("正文章节：远程操控可以节省碎片时间。")]),
      el("img", [], { "data-src": lazyImage, alt: "正文配图" }),
      el("p", [text("相关阅读")]),
      el("p", [text("关注公众号获取更多")]),
      el("p", [text("广告")]),
    ]);
    (root as { __id?: string }).__id = "js_content";
    root.getAttribute = (name: string) => (name === "id" ? "js_content" : null);
    root.attrs = { id: "js_content" };

    const documentLike = makeDocument({
      title: "WeChat fixture",
      href: "https://mp.weixin.qq.com/s/demo",
      root,
      activityName: "分享一下我的远程操控方案",
    });
    const result = extractCurrentPage(documentLike);
    expect(result.title).toBe("分享一下我的远程操控方案");
    expect(result.text).toContain("远程操控可以节省碎片时间");
    expect(result.text).toContain(`![正文配图](${lazyImage})`);
    expect(result.text).not.toContain("相关阅读");
    expect(result.text).not.toContain("关注公众号");
    expect(result.text.split("\n").some((line) => line.trim() === "广告")).toBe(false);

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: documentLike,
    });
    try {
      const injected = extractCurrentPage();
      expect(injected.text).toContain("远程操控可以节省碎片时间");
      expect(injected.text).toContain(`![正文配图](${lazyImage})`);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("writes a WeChat og:image into cover_image instead of relying on the first body image", () => {
    const cover = "https://mmbiz.qpic.cn/mmbiz_jpg/cover/0?wx_fmt=jpeg";
    const bodyImage = "https://mmbiz.qpic.cn/mmbiz_jpg/example/640?wx_fmt=jpeg";
    const root = el("div", [
      el("meta", [], { property: "og:image", content: cover }),
      el("p", [text("正文章节：远程操控可以节省碎片时间。")]),
      el("img", [], { "data-src": bodyImage, alt: "正文配图" }),
    ]);
    (root as { __id?: string }).__id = "js_content";
    root.getAttribute = (name: string) => (name === "id" ? "js_content" : null);
    root.attrs = { id: "js_content" };
    const result = extractCurrentPage(makeDocument({
      title: "WeChat fixture",
      href: "https://mp.weixin.qq.com/s/demo",
      root,
      activityName: "分享一下我的远程操控方案",
    }));
    expect(result.text).toContain(`cover_image: "${cover}"`);
    expect(result.text).toContain(`![正文配图](${bodyImage})`);
  });

  it("captures item-scoped Zhihu answer metadata without leaking question totals", () => {
    const answerID = "2035509772494033394";
    const answer = el("div", [
      el("span", [text("Echo")], { class: "AuthorInfo-name" }),
      el("span", [text("发布于 2026-07-24 10:30")], { class: "ContentItem-time" }),
      el("div", [
        el("p", [text("AI Agent 落地效果差，不是方向错了，而是把模型当成了操作系统。")]),
      ], { class: "Post-RichText" }),
      el("button", [text("赞同 361")], { class: "VoteButton--up" }),
      el("button", [text("36 条评论")], { class: "ContentItem-action", "aria-label": "36 条评论" }),
      el("button", [text("收藏 616")], { class: "ContentItem-action", "aria-label": "收藏 616" }),
    ], { class: "AnswerItem", "data-answer-id": answerID });
    const root = el("main", [
      el("div", [text("关注者 4,466 被浏览 2,827,534")]),
      answer,
    ]);
    const documentLike = makeDocument({
      title: "如何评价当前的 AI Agent 落地效果普遍不佳的问题？",
      href: `https://www.zhihu.com/question/13476251758/answer/${answerID}`,
      root,
    });

    expect(resolveZhihuAnswerMetadata(documentLike)).toEqual({
      author: "Echo",
      published: "2026-07-24 10:30",
      likes: "361",
      comments: "36",
      collects: "616",
    });
    const testable = extractCurrentPage(documentLike);
    expect(testable.text).toContain('author: "Echo"');
    expect(testable.text).toContain('likes: "361"');
    expect(testable.text).toContain('comments: "36"');
    expect(testable.text).toContain('collects: "616"');
    expect(testable.text).not.toContain("2,827,534");

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: documentLike,
    });
    try {
      expect(extractCurrentPage().text).toBe(testable.text);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("keeps commas inside Substack srcset URLs and prefers the widest candidate", () => {
    const small =
      "https://substackcdn.com/image/fetch/w_424,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Ffixture.png";
    const large =
      "https://substackcdn.com/image/fetch/w_1456,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Ffixture.png";
    const image = el("img", [], {
      src: small,
      srcset: `${small} 424w, ${large} 1456w`,
    });
    expect(
      resolveResponsiveImageURL(image as unknown as Element, "https://letters.example.test/p/fixture"),
    ).toBe(large);
  });

  it("accepts density descriptors, descriptor-less comma URLs, and skips illegal srcset candidates", () => {
    const oneX = "https://cdn.example.test/hero.jpg";
    const twoX = "https://cdn.example.test/hero@2x.jpg";
    const density = el("img", [], {
      src: oneX,
      srcset: `${oneX} 1x, ${twoX} 2x`,
    });
    expect(resolveResponsiveImageURL(density as unknown as Element, "https://example.test/story")).toBe(twoX);

    const commaURL =
      "https://substackcdn.com/image/fetch/w_1456,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Fplain.png";
    const noDescriptor = el("img", [], {
      src: "https://cdn.example.test/small.png",
      srcset: commaURL,
    });
    expect(
      resolveResponsiveImageURL(noDescriptor as unknown as Element, "https://example.test/story"),
    ).toBe(commaURL);

    const valid = "https://cdn.example.test/ok.jpg";
    const mixed = el("img", [], {
      src: "https://cdn.example.test/fallback.jpg",
      srcset: `not-a-protocol:broken 100w, ${valid} 200w`,
    });
    expect(resolveResponsiveImageURL(mixed as unknown as Element, "https://example.test/story")).toBe(valid);

    const allIllegal = el("img", [], {
      src: "https://cdn.example.test/from-src.jpg",
      srcset: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7 100w, javascript:void(0) 200w",
    });
    expect(
      resolveResponsiveImageURL(allIllegal as unknown as Element, "https://example.test/story"),
    ).toBe("https://cdn.example.test/from-src.jpg");
  });

  it("scans srcset tokens and drops merged, spaced, zero-width, and glued density candidates", () => {
    const src = "https://cdn.example.test/from-src.jpg";
    const ok = "https://cdn.example.test/ok.png";
    const base = "https://example.test/story";

    const merged = el("img", [], {
      src,
      srcset: `https://cdn.example.test/a.png, ${ok} 200w`,
    });
    const mergedURL = resolveResponsiveImageURL(merged as unknown as Element, base);
    expect(mergedURL).toBe(ok);
    expect(mergedURL).not.toContain("%20");
    expect(mergedURL).not.toMatch(/a\.png,/u);

    const spaced = el("img", [], {
      src,
      srcset: "https://cdn.example.test/bad.png bogus 100w",
    });
    expect(resolveResponsiveImageURL(spaced as unknown as Element, base)).toBe(src);

    const zero = el("img", [], {
      src,
      srcset: "https://cdn.example.test/zero.png 0w",
    });
    expect(resolveResponsiveImageURL(zero as unknown as Element, base)).toBe(src);

    const glued = el("img", [], {
      src,
      srcset: "https://cdn.example.test/glued.png 1x2x",
    });
    const gluedURL = resolveResponsiveImageURL(glued as unknown as Element, base);
    expect(gluedURL).toBe(src);
    expect(gluedURL).not.toContain("%20");
    expect(gluedURL).not.toContain("1x2x");

    const multi = el("img", [], {
      src: "https://cdn.test/from-src.jpg",
      srcset: "https://cdn.test/b.png 1x 2x",
    });
    expect(resolveResponsiveImageURL(multi as unknown as Element, "https://cdn.test/story")).toBe(
      "https://cdn.test/from-src.jpg",
    );

    const tightComma = el("img", [], {
      src: "https://cdn.test/from-src.jpg",
      srcset: "https://cdn.test/a.png 1x,https://cdn.test/b.png 2x",
    });
    expect(resolveResponsiveImageURL(tightComma as unknown as Element, "https://cdn.test/story")).toBe(
      "https://cdn.test/b.png",
    );
  });

  it("does not merge a descriptor-less URL with the next srcset candidate", () => {
    const src = "https://cdn.test/from-src.jpg";
    const mixed = el("img", [], {
      src,
      srcset: "https://cdn.test/a.png, https://cdn.test/b.png 2x",
    });
    const mixedURL = resolveResponsiveImageURL(mixed as unknown as Element, "https://cdn.test/story");
    expect(mixedURL).toBe("https://cdn.test/b.png");
    expect(mixedURL).not.toContain("%20");
    expect(mixedURL).not.toMatch(/a\.png,/u);

    const manyBare = el("img", [], {
      src,
      srcset: "https://cdn.test/a.png, https://cdn.test/b.png",
    });
    const manyBareURL = resolveResponsiveImageURL(manyBare as unknown as Element, "https://cdn.test/story");
    expect(["https://cdn.test/a.png", "https://cdn.test/b.png"]).toContain(manyBareURL);
    expect(manyBareURL).not.toContain("%20");

    const bogus = el("img", [], {
      src,
      srcset: "https://cdn.test/bad.png bogus",
    });
    expect(resolveResponsiveImageURL(bogus as unknown as Element, "https://cdn.test/story")).toBe(src);

    const zeroRelative = el("img", [], {
      src,
      srcset: "a.png 0w",
    });
    const zeroURL = resolveResponsiveImageURL(zeroRelative as unknown as Element, "https://cdn.test/story");
    expect(zeroURL).toBe(src);
    expect(zeroURL).not.toContain("%20");

    const multiRelative = el("img", [], {
      src,
      srcset: "b.png 1x 2x",
    });
    const multiURL = resolveResponsiveImageURL(multiRelative as unknown as Element, "https://cdn.test/story");
    expect(multiURL).toBe(src);
    expect(multiURL).not.toContain("%20");
  });

  it("still prefers a surrounding picture source srcset over the img placeholder", () => {
    const small = "https://miro.medium.com/v2/resize:fit:212/1*article.png";
    const large = "https://miro.medium.com/v2/resize:fit:1200/1*article.png";
    const image = el("img", [], { src: small, alt: "文章插图" });
    el("picture", [
      el("source", [], { srcset: `${small} 212w, ${large} 1200w` }),
      image,
    ]);
    expect(
      resolveResponsiveImageURL(image as unknown as Element, "https://humanparts.medium.com/story"),
    ).toBe(large);
  });

  it("keeps a src-only path that contains a space", () => {
    const image = el("img", [], { src: "hero image.jpg" });
    expect(
      resolveResponsiveImageURL(image as unknown as Element, "https://example.test/"),
    ).toBe("https://example.test/hero%20image.jpg");
  });

  it("uses Medium responsive content images and drops the tiny author avatar", () => {
    const avatar = "https://miro.medium.com/v2/resize:fill:64:64/1*avatar.jpeg";
    const small = "https://miro.medium.com/v2/resize:fit:212/1*article.png";
    const large = "https://miro.medium.com/v2/resize:fit:1200/1*article.png";
    const image = el("img", [], {
      alt: "文章插图",
      src: small,
      srcset: `${small} 212w, ${large} 1200w`,
    });
    expect(resolveResponsiveImageURL(image as unknown as Element, "https://humanparts.medium.com/story")).toBe(large);
    expect(isMediumProfileChromeImageURL(avatar)).toBe(true);
    expect(isMediumProfileChromeImageURL(large)).toBe(false);

    const article = el("article", [
      el("img", [], { alt: "Lydia Sohn", src: avatar }),
      el("p", [text("I asked several people in their nineties what they regretted most.")]),
      image,
    ]);
    const documentLike = makeDocument({
      title: "What Do 90-Somethings Regret Most?",
      href: "https://humanparts.medium.com/what-its-like-to-be-90-something-368780082573",
      root: article,
    });
    const testable = extractCurrentPage(documentLike);
    expect(testable.text).toContain(`![文章插图](${large})`);
    expect(testable.text).not.toContain(avatar);

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: documentLike,
    });
    try {
      expect(extractCurrentPage().text).toBe(testable.text);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("captures a custom-domain Substack post by page fingerprint, not by host allowlist", () => {
    const small =
      "https://substackcdn.com/image/fetch/w_424,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Fa.png";
    const large =
      "https://substackcdn.com/image/fetch/w_1456,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Fa.png";
    const figureTwo =
      "https://substackcdn.com/image/fetch/w_1456,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fsubstack-post-media.s3.amazonaws.com%2Fpublic%2Fimages%2Fb.png";
    const avatar = "https://substackcdn.com/image/fetch/w_64,c_limit,f_auto,q_auto:good,fl_progressive:steep/https%3A%2F%2Fbucketeer.example.test%2Favatar.png";
    const root = el("article", [
      el("link", [], { rel: "preconnect", href: "https://substackcdn.com" }),
      el("div", [
        el("h1", [text("How to Fix Your Entire Life in 1 Day")], { class: "post-title" }),
        el("h3", [text("do this before 2026")], { class: "subtitle" }),
        el("div", [
          el("a", [el("img", [], { alt: "", src: avatar })], { href: "/people/123" }),
          el("a", [text("DAN KOE")], { href: "/people/123" }),
          el("time", [text("Dec 23, 2025")], { datetime: "2025-12-23T17:04:50.396Z" }),
        ], { class: "byline-wrapper" }),
      ], { class: "post-header" }),
      el("div", [
        el("div", [
          el("p", [text("Start with one constraint that actually changes how the day is spent.")]),
          el("p", [text("Write the list before opening any inbox or timeline.")]),
          el("h3", [text("The first hour")]),
          el("ul", [el("li", [text("Move the body")]), el("li", [text("Clear the desk")])]),
          el("blockquote", [el("p", [text("Do the work before you name the identity.")])]),
          el("img", [], { alt: "desk", src: small, srcset: `${small} 424w, ${large} 1456w` }),
          el("img", [], { alt: "window", src: figureTwo, srcset: `${figureTwo} 1456w` }),
        ], { class: "body markup" }),
      ], { class: "available-content" }),
      el("div", [el("p", [text("Subscribe to keep reading this newsletter.")])], { class: "subscribe" }),
      el("div", [
        el("p", [text("You might also like this unrelated recommended essay about shipping.")]),
      ], { class: "recommended" }),
    ]);
    const result = extractCurrentPage(makeDocument({
      title: "How to Fix Your Entire Life in 1 Day",
      href: "https://letters.custom-publisher.test/p/how-to-fix-your-entire-life-in-1",
      root,
    }));

    expect(result.platform).toBe("substack");
    expect(result.title).toBe("How to Fix Your Entire Life in 1 Day");
    expect(result.text).toContain('author: "DAN KOE"');
    expect(result.text).toContain('published: "2025-12-23T17:04:50.396Z"');
    expect(result.text).toContain("do this before 2026");
    expect(result.text).toContain("Start with one constraint");
    expect(result.text).toContain("The first hour");
    expect(result.text).toContain(`![desk](${large})`);
    expect(result.text).toContain(`![window](${figureTwo})`);
    expect(result.text).not.toContain(avatar);
    expect(result.text).not.toContain("Subscribe to keep reading this newsletter.");
    expect(result.text).not.toContain("unrelated recommended essay");
    expect(result.completeness).toBeUndefined();
  });

  it("marks a Substack paywall preview as visible-only instead of a full article", () => {
    const root = el("article", [
      el("link", [], { rel: "preconnect", href: "https://substackcdn.com" }),
      el("div", [
        el("h1", [text("Members-only fixture")], { class: "post-title" }),
        el("div", [el("a", [text("DAN KOE")])], { class: "byline-wrapper" }),
      ], { class: "post-header" }),
      el("div", [
        el("div", [
          el("p", [text("This preview is only the opening paragraph of a gated post.")]),
        ], { class: "body markup" }),
      ], { class: "available-content" }),
      el("div", [text("This post is for paying subscribers.")], { class: "paywall" }),
    ]);
    const result = extractCurrentPage(makeDocument({
      title: "Members-only fixture",
      href: "https://letters.custom-publisher.test/p/members-only-fixture",
      root,
    }));
    expect(result.platform).toBe("substack");
    expect(result.completeness).toBe("visible_only");
    expect(result.text).toContain("opening paragraph of a gated post");
    expect(result.text).not.toContain("This post is for paying subscribers.");
  });

  it("does not scrape recommended copy when a Substack body root is missing", () => {
    const root = el("div", [
      el("link", [], { rel: "preconnect", href: "https://substackcdn.com" }),
      el("div", [
        el("h1", [text("Header without article body")], { class: "post-title" }),
        el("div", [el("a", [text("DAN KOE")])], { class: "byline-wrapper" }),
      ], { class: "post-header" }),
      el("main", [
        el("article", [
          el("p", [text("You might also like this unrelated recommended essay about shipping.")]),
        ]),
      ]),
    ]);
    const result = extractCurrentPage(makeDocument({
      title: "Header without article body",
      href: "https://letters.custom-publisher.test/p/missing-body",
      root,
    }));
    expect(result.platform).toBe("substack");
    expect(result.completeness).toBe("unknown");
    expect(result.captureIssue).toBe("CAPTURE_CONTENT_EMPTY");
    expect(result.text).toBe("");
    expect(result.text).not.toContain("unrelated recommended essay");
    expect(result.text).not.toContain("DAN KOE");
  });

  it("does not treat an ordinary blog with a post-header as Substack", () => {
    const article = el("article", [
      el("div", [el("h1", [text("Not a Substack post")])], { class: "post-header" }),
      el("p", [text("An independent blog that happens to reuse a post-header class name.")]),
    ]);
    const result = extractCurrentPage(makeDocument({
      title: "Not a Substack post",
      href: "https://notes.example.test/not-substack",
      root: article,
    }));
    expect(result.platform).toBeUndefined();
    expect(result.text).toContain("independent blog that happens to reuse");
  });

  it("preserves WeChat code-snippet blocks as fenced code with one line per <code>", () => {
    const root = el("div", [
      el("p", [text("我把 Prompt 放在这里，有需要的朋友直接复制：")]),
      el("section", [
        el(
          "ul",
          [el("li", [text("1")]), el("li", [text("2")]), el("li", [text("3")])],
          { class: "code-snippet__line-index code-snippet__js" },
        ),
        el(
          "pre",
          [
            el("code", [text("# 横纵分析法 Deep Research Prompt")]),
            el("code", [text("研究对象 = 「此处替换为你的研究对象名」")]),
            el("code", [text("    indented line")]),
          ],
          { class: "code-snippet__js" },
        ),
      ]),
      el("p", [text("以上就是完整内容。")]),
    ]);
    root.getAttribute = (name: string) => (name === "id" ? "js_content" : null);
    root.attrs = { id: "js_content" };

    const result = extractCurrentPage(
      makeDocument({
        title: "代码块文章",
        href: "https://mp.weixin.qq.com/s/code-demo",
        root,
      }),
    );
    // One fenced block, one source line per <code>, indentation intact.
    expect(result.text).toContain(
      "```\n# 横纵分析法 Deep Research Prompt\n研究对象 = 「此处替换为你的研究对象名」\n    indented line\n```",
    );
    // The line-number rail must not leak as a bullet list.
    expect(result.text).not.toMatch(/- 1\b/);
    expect(result.text).toContain("以上就是完整内容。");
  });

  it("stripBoilerplateLines keeps long prose that merely mentions a marker", () => {
    const prose = "本文讨论广告与内容的边界，并不是运营位。";
    expect(stripBoilerplateLines(prose)).toContain("广告与内容");
  });

  it("uses a short X title, not the whole post wall", () => {
    const post = "这是已经登录后在当前页面看到的一条 X 帖文，用于验证只从渲染 DOM 交接内容。";
    const result = extractCurrentPage(
      makeDocument({
        title: "X",
        href: "https://x.com/syc/status/123456789",
        root: el("article", [el("div", [text(post)], { "data-testid": "tweetText" })], {
          "data-testid": "tweet",
        }),
      }),
    );
    expect(result.title.length).toBeLessThanOrEqual(48);
    expect(result.text).toContain(post);
  });

  it("X status keeps body text and tweet photos; drops avatar and shell chrome", () => {
    const post = "99% 的人没看出来的数字人口播实战攻略";
    const avatar = "https://pbs.twimg.com/profile_images/1/abc_normal.jpg";
    const media = "https://pbs.twimg.com/media/POST_MEDIA.jpg";
    const article = el(
      "article",
      [
        el("div", [el("img", [], { src: avatar, alt: "Rachel" })]),
        el(
          "div",
          [el("a", [text("Rachel")], { href: "/Zesee" }), el("a", [text("@Zesee")], { href: "/Zesee" })],
          { "data-testid": "User-Name" },
        ),
        el("time", [], { datetime: "2026-07-19T04:00:00.000Z" }),
        el("div", [text(post)], { "data-testid": "tweetText" }),
        el("div", [el("img", [], { src: media, alt: "配图" })], { "data-testid": "tweetPhoto" }),
        el("div", [
          el("button", [], { "data-testid": "like", "aria-label": "128 Likes. Like" }),
          el("button", [], { "data-testid": "reply", "aria-label": "4 Replies. Reply" }),
          el("button", [text("乱入的 999")], { "data-testid": "retweet" }),
        ]),
      ],
      { "data-testid": "tweet" },
    );

    const result = extractCurrentPage(
      makeDocument({
        title: `X 上的 Rachel：“${post}” / X`,
        href: "https://x.com/Zesee/status/723280534851786",
        root: article,
      }),
    );

    expect(result.text).toContain(post);
    expect(result.text).toContain(media);
    expect(result.text).not.toContain(avatar);
    expect(result.text).not.toContain("乱入的 999");
    const bodyOnly = result.text.replace(/^---[\s\S]*?---\n*/, "");
    expect(bodyOnly).not.toMatch(/@Zesee/);
    // Text should appear before the image marker (document order).
    expect(bodyOnly.indexOf(post)).toBeLessThan(bodyOnly.indexOf(media));
    expect(result.text).toContain('author: "Rachel (@Zesee)"');
    expect(result.text).toContain('likes: "128"');
    expect(result.text).toContain('comments: "4"');
    expect(result.text).not.toContain("replies:");
    expect(result.title).toBe(post);
    expect(result.title.length).toBeLessThanOrEqual(48);
  });

  it("interleaves text and photos in DOM order", () => {
    const a = "第一段文字";
    const b = "第二段文字";
    const img1 = "https://pbs.twimg.com/media/AAA?format=jpg&name=large";
    const img2 = "https://pbs.twimg.com/media/BBB?format=jpg&name=large";
    const article = el(
      "article",
      [
        el("div", [text(a)], { "data-testid": "tweetText" }),
        el("div", [el("img", [], { src: img1 })], { "data-testid": "tweetPhoto" }),
        el("div", [text(b)], { "data-testid": "tweetText" }),
        el("div", [el("img", [], { src: img2 })], { "data-testid": "tweetPhoto" }),
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({ title: "X", href: "https://x.com/s/status/1", root: article }),
    );
    const body = result.text.replace(/^---[\s\S]*?---\n*/, "");
    const iA = body.indexOf(a);
    const i1 = body.indexOf(img1);
    const iB = body.indexOf(b);
    const i2 = body.indexOf(img2);
    expect(iA).toBeGreaterThanOrEqual(0);
    expect(iA).toBeLessThan(i1);
    expect(i1).toBeLessThan(iB);
    expect(iB).toBeLessThan(i2);
  });

  it("never scrapes style sheets or the whole page when an X post has not rendered yet", () => {
    const css = "input::placeholder { user-select: none; -webkit-user-select: none; }";
    const shell = el("div", [el("style", [text(css)]), el("nav", [text("主页 探索 通知 聊天 发帖")])]);
    const doc = makeDocument({ title: "(1) X 上的 WY：“项目放到github上开源了” / X", href: "https://x.com/akokoi1/status/2104771886236553568", root: shell }) as unknown as { documentElement: unknown; body: unknown };
    doc.documentElement = el("html", [el("head", [el("style", [text(css)])]), doc.body as FakeNode]);
    const result = extractCurrentPage(doc as unknown as Document);
    expect(result.text).not.toContain("placeholder");
    expect(result.text).not.toContain("探索 通知");
  });

  it("keeps X long-form headings, code blocks, prose, and photos in read-view DOM order", () => {
    const title = "99% 的人没看出来的数字人口播实战攻略";
    const intro =
      "昨天发了一条数字人口播视频。这里是一段足够长的导语，用来证明长文章不能再退回到全文加全部图片的分组拼接。";
    const sectionHeading = "四、怎么放进 Codex 执行";
    const section = "我会把每个数字人项目都按同一个目录结构放：";
    const codeText =
      "project/\n├── inputs/\n│   ├── portrait.jpg\n│   └── script.md\n└── outputs/\n    └── final-1080p.mp4";
    const ending = "五、这个 Skill 固定了什么";
    const cover = "https://pbs.twimg.com/media/COVER?format=jpg&name=medium";
    const img1 = "https://pbs.twimg.com/media/INLINE1?format=jpg&name=large";
    const img2 = "https://pbs.twimg.com/media/INLINE2?format=jpg&name=large";
    const readView = el(
      "div",
      [
        el("div", [el("img", [], { src: cover })], { "data-testid": "tweetPhoto" }),
        el("div", [el("span", [text(title)])], { "data-testid": "twitter-article-title" }),
        el("div", [el("span", [text(intro)])]),
        el("div", [el("img", [], { src: img1 })], { "data-testid": "tweetPhoto" }),
        el("h2", [el("span", [text(sectionHeading)])]),
        el("div", [el("span", [text(section)])]),
        el(
          "div",
          [
            el("div", [text("markdown")]),
            el("section", [el("pre", [el("code", [text(codeText)], { class: "language-markdown" })])]),
          ],
          { "data-testid": "markdown-code-block" },
        ),
        el("div", [el("img", [], { src: img2 })], { "data-testid": "tweetPhoto" }),
        el("h2", [el("span", [text(ending)])]),
        // Read-view chrome after the body: must never enter the capture.
        // Real DOM renders it both merged and as two separate blocks.
        el("div", [el("span", [text("想发布自己的文章？")])]),
        el("div", [el("span", [text("升级为 Premium")])]),
      ],
      { "data-testid": "twitterArticleReadView" },
    );
    const article = el("article", [readView], { "data-testid": "tweet" });
    const documentLike = makeDocument({
      title: `X 上的 Rachel：“${title}” / X`,
      href: "https://x.com/Zesee/status/2077723280534851786",
      root: article,
    });

    expect(article.querySelector?.("[data-testid='twitterArticleReadView']")).toBe(readView);
    const testable = extractCurrentPage(documentLike);
    const body = testable.text.replace(/^---[\s\S]*?---\n*/, "");
    expect(body).toContain(`# ${title}`);
    expect(body).toContain(`## ${sectionHeading}`);
    expect(body).toContain(`\`\`\`markdown\n${codeText}\n\`\`\``);
    expect(body).not.toMatch(/\n\nmarkdown\n\n/);
    expect(body.indexOf(cover)).toBeLessThan(body.indexOf(title));
    expect(body.indexOf(title)).toBeLessThan(body.indexOf(img1));
    expect(body.indexOf(img1)).toBeLessThan(body.indexOf(sectionHeading));
    expect(body.indexOf(sectionHeading)).toBeLessThan(body.indexOf(codeText));
    expect(body.indexOf(codeText)).toBeLessThan(body.indexOf(img2));
    expect(body.indexOf(img2)).toBeLessThan(body.indexOf(ending));
    // Premium upsell chrome after the article body must be dropped.
    expect(body).not.toContain("升级为 Premium");
    expect(testable.title).toBe(title);
    expect(testable.title.length).toBeLessThanOrEqual(48);

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: documentLike,
    });
    try {
      const injected = extractCurrentPage();
      expect(injected.text).toBe(testable.text);
      expect(injected.title).toBe(testable.title);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("captures X article cover when it sits outside the read view", () => {
    const cover = "https://pbs.twimg.com/media/OUTSIDE_COVER.jpg";
    const readView = el(
      "div",
      [
        el("div", [el("span", [text("文章标题")])], { "data-testid": "twitter-article-title" }),
        el("div", [el("span", [text("第一段正文，用来证明封面被提到文首而不是丢掉。")])]),
      ],
      { "data-testid": "twitterArticleReadView" },
    );
    const article = el(
      "article",
      [
        el("div", [el("img", [], { src: cover })], { "data-testid": "tweetPhoto" }),
        readView,
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({
        title: "X",
        href: "https://x.com/thedankoe/status/2093051293078261973",
        root: article,
      }),
    );
    const body = result.text.replace(/^---[\s\S]*?---\n*/, "");
    expect(body.indexOf(cover)).toBeGreaterThanOrEqual(0);
    expect(body.indexOf(cover)).toBeLessThan(body.indexOf("文章标题"));
  });

  it("reads X photos from srcset when src is empty", () => {
    const large = "https://pbs.twimg.com/media/SRCSET_ONLY?format=jpg&name=large";
    const article = el(
      "article",
      [
        el("div", [el("span", [text("只有一张图")])], { "data-testid": "tweetText" }),
        el(
          "div",
          [el("img", [], { srcset: `${large} 1200w` })],
          { "data-testid": "tweetPhoto" },
        ),
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({ title: "X", href: "https://x.com/s/status/1", root: article }),
    );
    expect(result.text).toContain(large);
  });

  it("X status without User-Name still captures tweetText and omits author", () => {
    const post = "只有正文没有作者壳的帖子";
    const article = el(
      "article",
      [el("div", [text(post)], { "data-testid": "tweetText" })],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({
        title: "X",
        href: "https://x.com/someone/status/1",
        root: article,
      }),
    );
    expect(result.text).toContain(post);
    expect(result.text).not.toContain("author:");
    expect(result.text).not.toMatch(/^---/m);
  });

  it("detects X profile chrome image URLs", () => {
    expect(isXProfileChromeImageURL("https://pbs.twimg.com/profile_images/1/x_normal.jpg")).toBe(true);
    expect(isXProfileChromeImageURL("https://pbs.twimg.com/media/abc.jpg")).toBe(false);
  });


  it("detects X video thumbnails so a cover frame never doubles the video in the body", () => {
    for (const cover of [
      "https://pbs.twimg.com/amplify_video_thumb/2080486192186109952/img/cover.jpg",
      "https://pbs.twimg.com/ext_tw_video_thumb/123/pu/img/frame.jpg",
      "https://pbs.twimg.com/tweet_video_thumb/abc.jpg",
    ]) {
      expect(isXVideoThumbnailURL(cover)).toBe(true);
    }
    // 帖子里真正的配图仍旧要进正文。
    expect(isXVideoThumbnailURL("https://pbs.twimg.com/media/HN6_kUyaAAAlH_y?format=jpg")).toBe(false);
    expect(isXVideoThumbnailURL("not a url")).toBe(false);
  });

  it("stores an X video poster in cover_image and keeps it out of the body", () => {
    const cover = "https://pbs.twimg.com/amplify_video_thumb/2080486192186109952/img/cover.jpg";
    const article = el(
      "article",
      [
        el("div", [el("span", [text("只有视频的帖子")])], { "data-testid": "tweetText" }),
        el("video", [], { poster: cover }),
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({ title: "X", href: "https://x.com/s/status/2080486192186109952", root: article }),
    );
    expect(result.text).toContain(`cover_image: "${cover}"`);
    const body = result.text.replace(/^---[\s\S]*?---\n*/, "");
    expect(body).not.toContain(cover);
    expect(body).toContain("只有视频的帖子");
  });

  it("falls back to cleaned page title when tweetText is missing", () => {
    const post = "99% 的人没看出来的数字人口播实战攻略";
    const media = "https://pbs.twimg.com/media/HNWMh9eXQAAFCKW?format=jpg&name=medium";
    const article = el(
      "article",
      [
        el(
          "div",
          [el("a", [text("Rachel")], { href: "/Zesee" }), el("a", [text("@Zesee")], { href: "/Zesee" })],
          { "data-testid": "User-Name" },
        ),
        el("div", [el("img", [], { src: media })], { "data-testid": "tweetPhoto" }),
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({
        title: `X 上的 Rachel🥥：“${post}” / X`,
        href: "https://x.com/Zesee/status/2077723280534851786",
        root: article,
      }),
    );
    // Image still captured; short title comes from tab chrome.
    expect(result.text).toContain(media);
    expect(result.title).toBe(post);
  });

  it("dedupes X media variants of the same asset id", () => {
    const post = "一条带多尺寸配图的帖";
    const afterFirstPosition = "这段文字位于同一媒体的大图变体之前";
    const id = "HNWMh9eXQAAFCKW";
    const small = `https://pbs.twimg.com/media/${id}?format=jpg&name=small`;
    const large = `https://pbs.twimg.com/media/${id}?format=jpg&name=large`;
    const other = "https://pbs.twimg.com/media/OTHERID?format=jpg&name=medium";
    const article = el(
      "article",
      [
        el("div", [text(post)], { "data-testid": "tweetText" }),
        el("div", [el("img", [], { src: small })], { "data-testid": "tweetPhoto" }),
        el("div", [text(afterFirstPosition)], { "data-testid": "tweetText" }),
        el("div", [el("img", [], { src: large })], { "data-testid": "tweetPhoto" }),
        el("div", [el("img", [], { src: other })], { "data-testid": "tweetPhoto" }),
      ],
      { "data-testid": "tweet" },
    );
    const result = extractCurrentPage(
      makeDocument({ title: "X", href: "https://x.com/syc/status/99", root: article }),
    );
    const images = result.text.split("\n").filter((line) => line.trim().startsWith("!["));
    expect(images).toHaveLength(2);
    expect(result.text).toContain(large);
    expect(result.text).not.toContain("name=small");
    expect(result.text.indexOf(large)).toBeLessThan(result.text.indexOf(afterFirstPosition));
    expect(result.text.indexOf(afterFirstPosition)).toBeLessThan(result.text.indexOf(other));
    expect(xMediaDedupeKey(small)).toBe(xMediaDedupeKey(large));
  });

  it("formatXDisplayTitle stays short and prefers tab hooks", () => {
    const wall =
      "99% 的人没看出来的数字人口播实战攻略昨天发了一条数字人讲 FDE 的口播视频，很多人的第一反应不是问我用了哪个工具";
    expect(formatXDisplayTitle(wall, 'X 上的 R：“99% 的人没看出来的数字人口播实战攻略” / X')).toBe(
      "99% 的人没看出来的数字人口播实战攻略",
    );
    expect(formatXDisplayTitle(wall).length).toBeLessThanOrEqual(40);
    expect(formatXPostProse("甲。乙。丙。")).toContain("\n");
  });

  it("rejects unread-count tab chrome like “(1) X” and falls back to prose", () => {
    const article = "How Anthropic runs large-scale code migrations with Claude Code";
    expect(formatXDisplayTitle(article, "(1) X")).toBe("How Anthropic runs large-scale code…");
    expect(formatXDisplayTitle(article, "(3+) X")).not.toContain("(3+)");
    // Unread prefix is stripped but a real hook after it is kept.
    expect(formatXDisplayTitle(article, "(2) 一条真正的推文标题 / X")).toBe("一条真正的推文标题");
  });

  it("keeps full English hooks instead of cutting at the first space", () => {
    const tab = "How Anthropic runs large-scale code migrations with Claude Code / X";
    const title = formatXDisplayTitle("", tab);
    expect(title).not.toBe("How Anthropic");
    expect(title.length).toBeGreaterThan(20);
  });

  it("gitHubRepoSlug owns repo roots only and feeds title/author", () => {
    expect(gitHubRepoSlug("https://github.com/bojieli/ai-agent-book")).toBe("bojieli/ai-agent-book");
    expect(gitHubRepoSlug("https://github.com/bojieli/ai-agent-book/issues/1")).toBeNull();
    expect(gitHubRepoSlug("https://github.com/search?q=x")).toBeNull();
    expect(gitHubRepoSlug("https://gist.github.com/user/abc")).toBeNull();
  });

  it("enriches image-only X captures and keeps a short title", () => {
    const tabTitle = 'X 上的 Rachel🥥：“99% 的人没看出来的数字人口播实战攻略” / X';
    const media = "https://pbs.twimg.com/media/HNWMh9eXQAAFCKW?format=jpg&name=medium";
    const page = {
      title: tabTitle,
      url: "https://x.com/Zesee/status/2077723280534851786",
      text: `---\nauthor: "Rachel (@Zesee)"\n---\n\n![](${media})`,
      characterCount: 80,
      method: "rendered_dom" as const,
    };
    expect(captureBodyLacksProse(page.text)).toBe(true);
    const enriched = enrichXCaptureWithTitleFallback(page, tabTitle);
    expect(enriched.text).toContain("99% 的人没看出来的数字人口播实战攻略");
    expect(enriched.title).toBe("99% 的人没看出来的数字人口播实战攻略");
    expect(enriched.title.length).toBeLessThanOrEqual(48);
  });

  it("shortens an oversized title when body already has prose", () => {
    const wall =
      "99% 的人没看出来的数字人口播实战攻略昨天发了一条数字人讲 FDE 的口播视频，很多人的第一反应不是问我用了哪个工具";
    const page = {
      title: wall.slice(0, 97) + "…",
      url: "https://x.com/Zesee/status/1",
      text: `---\n---\n\n${wall}\n\n![](https://pbs.twimg.com/media/X.jpg)`,
      characterCount: 200,
      method: "rendered_dom" as const,
    };
    const enriched = enrichXCaptureWithTitleFallback(
      page,
      'X 上的 R：“99% 的人没看出来的数字人口播实战攻略” / X',
    );
    expect(enriched.title).toBe("99% 的人没看出来的数字人口播实战攻略");
    // Body should not get a second copy of the hook prepended.
    expect(enriched.text.split("99% 的人没看出来的数字人口播实战攻略").length - 1).toBe(1);
  });

  it("captures 2026-12 X Tailwind/Base-UI posts with expanded links, photos, LDQUOTE card, and zero footer chrome", () => {
    const mainPhoto = "https://pbs.twimg.com/media/HahBODlbAAAdy7B?format=jpg&name=large";
    const quotedPhoto = "https://pbs.twimg.com/media/HZyx3CJasAAlJLu?format=jpg&name=large";
    const avatar = "https://pbs.twimg.com/profile_images/1976552498564579328/SFfHx_IG_normal.jpg";

    const quotedFrame = el(
      "div",
      [
        el("a", [], { href: "/gengdaJ/status/2133803220481061167", "aria-hidden": "true" }),
        el("article", [
          el("div", [
            el(
              "div",
              [
                el("div", [el("img", [], { src: avatar, alt: "@gengdaJ" })], { class: "x-avatar" }),
                el("div", [
                  el("span", [el("div", [text("逸尘")], { dir: "auto" })]),
                  el("span", [el("span", [text("@gengdaJ")], { dir: "ltr" })]),
                ]),
              ],
              { "data-anchor-to-hovered-child": "" },
            ),
            el("span", [text("12月18日")], { "data-base-ui-tooltip-trigger": "" }),
          ]),
          el("div", [text("超级重磅开源！我的压箱底大招——Yichen Research Skill")], {
            dir: "auto",
            lang: "zh",
          }),
          el("a", [el("img", [], { src: quotedPhoto, alt: "图像" })], {
            href: "/gengdaJ/status/2133803220481061167/photo/1",
            "data-engagement-action": "media",
          }),
        ]),
      ],
      {
        "data-slot": "embedded-tweet-frame",
        "data-href": "/gengdaJ/status/2133803220481061167",
      },
    );

    const newXArticle = el(
      "article",
      [
        el("div", [], { "data-post-avatar": "true" }),
        el(
          "div",
          [
            el("a", [el("img", [], { src: avatar, alt: "@gengdaJ" })], { href: "/gengdaJ" }),
            el("a", [el("div", [text("逸尘")], { dir: "auto" })], { href: "/gengdaJ" }),
            el("a", [el("span", [text("@gengdaJ")], { dir: "ltr" })], { href: "/gengdaJ" }),
          ],
          { "data-anchor-to-hovered-child": "" },
        ),
        el(
          "div",
          [
            el("span", [
              text("我真是快把家底都掏出来开源了...再来个超级内容归档系统Yichen Content Archive（有配套Skill）！！！\n\n传送门："),
            ]),
            el("span", [
              el("a", [text("github.com/mcncarl/yichen…")], {
                href: "https://t.co/zVb4Ol0Gy2",
                title: "https://github.com/mcncarl/yichen-content-archive",
              }),
            ]),
          ],
          { dir: "auto", lang: "zh" },
        ),
        el("a", [el("img", [], { src: mainPhoto, alt: "图像" })], {
          href: "/gengdaJ/status/2137035275918594250/photo/1",
          "data-engagement-action": "media",
        }),
        quotedFrame,
        el("div", [
          el("a", [text("11:58 · 2026年12月27日")], { href: "/gengdaJ/status/2137035275918594250" }),
          el("a", [text("1.9万浏览")], { href: "/gengdaJ/status/2137035275918594250/analytics" }),
          el("a", [text("查看引用")], { href: "/gengdaJ/status/2137035275918594250/quotes" }),
        ]),
        el(
          "div",
          [
            el("button", [text("31")], { "aria-label": "31 条回复。回复" }),
            el("button", [text("32")], { "aria-label": "32 次转帖。转帖" }),
            el("button", [text("206")], { "aria-label": "206 次点赞。点赞" }),
            el("button", [text("448")], { "aria-label": "448 次加入书签。已加入书签" }),
          ],
          { role: "group" },
        ),
      ],
      { class: "flex flex-col gap-1" },
    );

    const result = extractCurrentPage(
      makeDocument({
        title:
          "X 上的 逸尘：“我真是快把家底都掏出来开源了...再来个超级内容归档系统Yichen Content Archive（有配套Skill）！！！” / X",
        href: "https://x.com/gengdaJ/status/2137035275918594250",
        root: newXArticle,
      }),
    );

    expect(result.title).not.toContain("Yichen C…");
    expect(result.text).toContain('author: "逸尘 (@gengdaJ)"');
    expect(result.text).toContain('published: "2026-12-27 11:58"');
    expect(result.text).toContain('likes: "206"');
    expect(result.text).toContain('comments: "31"');
    expect(result.text).toContain('shares: "32"');
    expect(result.text).toContain('collects: "448"');
    expect(result.text).toContain('views: "1.9万"');
    expect(result.text).toContain(
      "[github.com/mcncarl/yichen-content-archive](https://github.com/mcncarl/yichen-content-archive)",
    );
    expect(result.text).toContain(`![](${mainPhoto})`);
    expect(result.text).toContain(
      '<!--LDQUOTE author="逸尘 (@gengdaJ) · 12月18日" url="https://x.com/gengdaJ/status/2133803220481061167"-->',
    );
    expect(result.text).toContain(`![](${quotedPhoto})`);
    expect(result.text).toContain("<!--/LDQUOTE-->");

    const bodyOnly = result.text.replace(/^---[\s\S]*?---\n*/, "");
    expect(bodyOnly.startsWith("逸尘")).toBe(false);
    expect(bodyOnly).not.toContain("查看引用");
    expect(bodyOnly).not.toContain("1.9万浏览");
    expect(bodyOnly).not.toContain(avatar);
  });

  it("captures 2026-12 X long-form Articles with semantic headings, lists, links, images, and skips inline <style>", () => {
    const cover = "https://pbs.twimg.com/media/HXaE6OtbAAAcese?format=jpg&name=medium";
    const inlineImg = "https://pbs.twimg.com/media/HXaB2SSbsAAm8KK.jpg";
    const articleContainer = el("div", [
      el("img", [], { src: cover, alt: "文章封面图片" }),
      el("h1", [text("原生美国卡bin | Infini lite卡申请全攻略")]),
      el("div", [text("2 分钟阅读")]),
      el("style", [text("/*! tailwindcss v4.3 */ .foo { color: red; }")]),
      el("p", [text("今天开通了虚拟卡，下面一步一步带你走一遍。")]),
      el("h3", [text("开卡准备")]),
      el("ol", [
        el("li", [text("一个邮箱：用来注册")]),
        el("li", [
          text("官网入口："),
          el("a", [text("join.infini.money/personal/873VuNT")], {
            href: "https://join.infini.money/personal/873VuNT",
          }),
        ]),
      ]),
      el("img", [], { src: inlineImg, alt: "" }),
    ]);
    const xArticle = el("article", [
      el(
        "div",
        [
          el("a", [el("div", [text("雪踏乌云")], { dir: "auto" })], { href: "/Pluvio9yte" }),
          el("a", [el("span", [text("@Pluvio9yte")], { dir: "ltr" })], { href: "/Pluvio9yte" }),
        ],
        { "data-anchor-to-hovered-child": "" },
      ),
      articleContainer,
      el("section", [text("雪踏乌云 在职程序员 个人简介卡片")]),
      el("a", [text("20:28 · 2026年11月18日")], { href: "/Pluvio9yte/status/2123030650559299611" }),
    ]);

    const result = extractCurrentPage(
      makeDocument({
        title: "X 上的 雪踏乌云：“原生美国卡bin | Infini lite卡申请全攻略” / X",
        href: "https://x.com/Pluvio9yte/status/2123030650559299611",
        root: xArticle,
      }),
    );

    expect(result.title).toBe("原生美国卡bin | Infini lite卡申请全攻略");
    expect(result.text).toContain('author: "雪踏乌云 (@Pluvio9yte)"');
    expect(result.text).toContain('published: "2026-11-18 20:28"');
    expect(result.text).toContain(`![](${cover})`);
    expect(result.text).toContain("### 开卡准备");
    expect(result.text).toContain("[join.infini.money/personal/873VuNT](https://join.infini.money/personal/873VuNT)");
    expect(result.text).toContain(`![](${inlineImg})`);
    expect(result.text).not.toContain("tailwindcss");
    expect(result.text).not.toContain("2 分钟阅读");
    expect(result.text).not.toContain("个人简介卡片");
  });

  it("maps contract errors", () => {
    const base = {
      version: 1 as const,
      requestId: "x",
      createdAt: new Date().toISOString(),
      source: { kind: "browser_capture" as const, url: "https://example.test", title: null, platform: "generic" as const },
      capture: {
        method: "rendered_dom" as const,
        text: "x",
        characterCount: 1,
        completeness: "full_article" as const,
        capturedAt: new Date().toISOString(),
      },
      evidence: { sourceLabel: "test", usedCookie: false as const },
    };
    expect(validateCapture({ ...base, source: { ...base.source, url: "file:///tmp/x" } })).toBe("CAPTURE_URL_UNSUPPORTED");
    expect(validateCapture({ ...base, capture: { ...base.capture, characterCount: 2 } })).toBe("CAPTURE_COUNT_MISMATCH");
    expect(validateCapture({
      ...base,
      source: { ...base.source, faviconURL: "https://cdn.example.net/favicon.ico" },
    })).toBeNull();
    expect(validateCapture({
      ...base,
      source: { ...base.source, faviconURL: "file:///tmp/favicon.ico" },
    })).toBe("CAPTURE_SCHEMA_INVALID");
  });
});

describe("douyin media extraction", () => {
  it("extracts https video src and media block from a douyin-like document", () => {
    const video = el("video", [], {
      src: "https://cdn.example.test/clip.mp4",
      poster: "https://cdn.example.test/cover.jpg",
    });
    const root = el("div", [video, el("p", [text("口播描述")])]);
    const result = extractCurrentPage(
      makeDocument({
        title: "口播标题",
        href: "https://www.douyin.com/video/7123456789012345678",
        root,
      }),
    );
    expect(result.method).toBe("rendered_dom");
    expect(result.mediaDescriptor?.platform).toBe("douyin");
    expect(result.mediaDescriptor?.ephemeralPlaybackURL).toBe("https://cdn.example.test/clip.mp4");
    expect(result.text.length).toBeGreaterThan(0);
    expect(
      validateCapture({
        version: 2,
        requestId: "douyin-1",
        createdAt: new Date().toISOString(),
        source: {
          kind: "browser_capture",
          url: result.url,
          title: result.title,
          platform: "douyin",
        },
        capture: {
          method: result.method,
          text: result.text,
          characterCount: result.characterCount,
          completeness: "full_article",
          capturedAt: new Date().toISOString(),
        },
        evidence: { sourceLabel: "Current page DOM", usedCookie: false },
        media: result.mediaDescriptor,
      }),
    ).toBeNull();
  });

  it("captures a Bilibili video's author, publish time and toolbar engagement as frontmatter", () => {
    const root = el("div", [
      el("h1", [text("测试视频标题")]),
      el("div", [text("测试UP主")], { class: "up-name" }),
      el("div", [text("这是视频简介")], { class: "basic-desc-info" }),
      el("div", [text("2024-03-01 12:00:00")], { class: "pubdate-text" }),
      el("div", [text("10.5万")], { class: "view-text" }),
      el("div", [text("8000")], { class: "video-like-info" }),
      el("div", [text("1200")], { class: "video-fav-info" }),
      el("div", [text("300")], { class: "video-share-info" }),
    ]);
    const doc = makeDocument({
      title: "测试视频标题_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1xx411c7mD",
      root,
    });

    const result = extractBilibiliPage(doc);

    expect(result.url).toBe("https://www.bilibili.com/video/BV1xx411c7mD");
    expect(result.title).toBe("测试视频标题");
    expect(result.text).toContain('author: "测试UP主"');
    expect(result.text).toContain('published: "2024-03-01 12:00:00"');
    expect(result.text).toContain('likes: "8000"');
    expect(result.text).toContain('collects: "1200"');
    expect(result.text).toContain('shares: "300"');
    expect(result.text).toContain('views: "10.5万"');
    // 评论/弹幕 have no faithful in-page toolbar source; never fabricate them.
    expect(result.text).not.toContain("comments:");
    // Title is the detail header's job; it must not be duplicated as a body H1.
    expect(result.text).not.toContain("# 测试视频标题");
    expect(result.title).toBe("测试视频标题");
    expect(result.text).toContain("这是视频简介");
  });

  it("writes a Bilibili og:image into cover_image frontmatter", () => {
    const cover = "https://i0.hdslb.com/bfs/archive/cover.jpg";
    const doc = makeDocument({
      title: "测试视频标题_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1xx411c7mD",
      root: el("div", [
        el("h1", [text("测试视频标题")]),
        el("meta", [], { property: "og:image", content: cover }),
      ]),
    });
    const result = extractBilibiliPage(doc);
    expect(result.text).toContain(`cover_image: "${cover}"`);
    expect(result.text).not.toContain(`![](${cover})`);
  });

  it("keeps a Bilibili capture's body to the on-page description, never the SEO meta tail", () => {
    // 实测 og:description 的形状：真简介之后拼上统计、作者简介和一串推荐视频标题。
    const seoDescription =
      "爽！！！, 视频播放量 71312、弹幕量 184、点赞数 8962、投硬币枚数 2499、收藏人数 1264、转发人数 241,"
      + " 视频作者 柳知萧, 作者简介 月声配音社CV，努力配音！，相关视频：【小缘】鸣潮演唱会vlog，【KuroFest】鸣潮歌手的一日Vlog";
    const doc = makeDocument({
      title: "美美站上鸣潮演唱会舞台！_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1p8gy6oEGo",
      root: el("div", [
        el("h1", [text("美美站上鸣潮演唱会舞台！")]),
        el("div", [text("柳知萧")], { class: "up-name" }),
        el("div", [text("爽！！！")], { class: "basic-desc-info" }),
        el("meta", [], { property: "og:description", content: seoDescription }),
      ]),
    });

    const result = extractBilibiliPage(doc);

    expect(result.text).toContain("爽！！！");
    // 统计、作者简介、推荐位标题都不属于这条视频的正文。
    expect(result.text).not.toContain("视频播放量");
    expect(result.text).not.toContain("作者简介");
    expect(result.text).not.toContain("相关视频");
    expect(result.text).not.toContain("鸣潮歌手的一日Vlog");
  });

  it("falls back to the truncated meta description when the page has no description block", () => {
    const doc = makeDocument({
      title: "无简介视频_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1p8gy6oEGo",
      root: el("div", [
        el("h1", [text("无简介视频")]),
        el("meta", [], {
          property: "og:description",
          content: "只有一句简介, 视频播放量 100、弹幕量 2, 视频作者 某人, 作者简介 略，相关视频：别的视频",
        }),
      ]),
    });

    const result = extractBilibiliPage(doc);

    expect(result.text).toContain("只有一句简介");
    expect(result.text).not.toContain("视频播放量");
    expect(result.text).not.toContain("别的视频");
  });

  it("drops Bilibili's generic promo when an empty-description video falls back to OG metadata", () => {
    const genericPromo =
      "更多实用攻略教学，爆笑沙雕集锦，你所不知道的游戏知识，热门游戏视频7*24小时持续更新，"
      + "尽在哔哩哔哩bilibili, 视频播放量 100、弹幕量 2, 视频作者 某人";
    const doc = makeDocument({
      title: "没有填写简介的视频_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1SyKp6AEKk",
      root: el("div", [
        el("h1", [text("没有填写简介的视频")]),
        el("meta", [], { property: "og:description", content: genericPromo }),
      ]),
    });

    const testable = extractBilibiliPage(doc);
    expect(testable.text).toBe("哔哩哔哩公开视频");
    expect(testable.text).not.toContain("更多实用攻略教学");
    expect(testable.text).not.toContain("尽在哔哩哔哩");

    const previousDocument = globalThis.document;
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      writable: true,
      value: doc,
    });
    try {
      expect(extractCurrentPage()).toEqual(testable);
    } finally {
      if (previousDocument) {
        Object.defineProperty(globalThis, "document", {
          configurable: true,
          writable: true,
          value: previousDocument,
        });
      } else {
        delete (globalThis as { document?: Document }).document;
      }
    }
  });

  it("drops a title-only Bilibili OG description but keeps real text that adds information", () => {
    const duplicate = makeDocument({
      title: "完美！三星 Fold 8 一小时使用感受！_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1xx411c7mD",
      root: el("div", [
        el("h1", [text("完美！三星 Fold 8 一小时使用感受！")]),
        el("meta", [], {
          property: "og:description",
          content: "完美！三星 Fold 8 一小时使用感受！, 视频播放量 100、弹幕量 2",
        }),
      ]),
    });
    const genuine = makeDocument({
      title: "完美！三星 Fold 8 一小时使用感受！_哔哩哔哩_bilibili",
      href: "https://www.bilibili.com/video/BV1xx411c7mD",
      root: el("div", [
        el("h1", [text("完美！三星 Fold 8 一小时使用感受！")]),
        el("meta", [], {
          property: "og:description",
          content: "完美！三星 Fold 8 一小时使用感受！补充了折叠屏比例和续航实测, 视频播放量 100",
        }),
      ]),
    });

    expect(extractBilibiliPage(duplicate).text).toBe("哔哩哔哩公开视频");
    expect(extractBilibiliPage(genuine).text).toContain("补充了折叠屏比例和续航实测");
  });

  it("captures a Xiaohongshu note's author, date and engage-bar counts, ignoring feed-card and per-comment likes", () => {
    // 实测结构：信息流卡片与每条评论用的都是同一套 `.like-wrapper .count`，
    // 笔记打开成弹层时它们还排在 `#noteContainer` 前面。笔记自己的数字只在
    // `#noteContainer .engage-bar` 里。
    const feedCard = el("div", [
      el("div", [el("span", [text("36000")], { class: "count" })], { class: "like-wrapper" }),
    ], { class: "note-item" });
    const noteContainer = el("div", [
      el("div", [text("笔记标题")], { id: "detail-title" }),
      el("div", [text("笔记正文内容")], { id: "detail-desc" }),
      el("div", [el("span", [text("测试作者")], { class: "username" })], { class: "author-wrapper" }),
      el("div", [el("span", [text("2024-05-20")], { class: "date" })], { class: "bottom-container" }),
      // 评论自带的点赞数，排在 engage-bar 之前。
      el("div", [
        el("div", [el("span", [text("42")], { class: "count" })], { class: "like-wrapper" }),
      ], { class: "comment-item" }),
      el("div", [
        el("div", [el("span", [text("9670")], { class: "count" })], { class: "like-wrapper" }),
        el("div", [el("span", [text("2709")], { class: "count" })], { class: "collect-wrapper" }),
        el("div", [el("span", [text("3102")], { class: "count" })], { class: "chat-wrapper" }),
      ], { class: "engage-bar" }),
    ], { id: "noteContainer" });
    const doc = makeDocument({
      title: "笔记标题 - 小红书",
      href: "https://www.xiaohongshu.com/explore/64703496000000001203e971",
      root: el("div", [feedCard, noteContainer]),
    });

    const result = extractXiaohongshuPage(doc);

    expect(result.title).toBe("笔记标题");
    expect(result.text).toContain('author: "测试作者"');
    expect(result.text).toContain('published: "2024-05-20"');
    expect(result.text).toContain('likes: "9670"');
    expect(result.text).toContain('collects: "2709"');
    expect(result.text).toContain('comments: "3102"');
    // 弹层背后的信息流卡片和评论的点赞数都不得冒充笔记的点赞数。
    expect(result.text).not.toContain('likes: "36000"');
    expect(result.text).not.toContain('likes: "42"');
    expect(result.text).toContain("笔记正文内容");
  });

  it("inlines a Xiaohongshu note's gallery in slide order, dropping swiper clones and non-note images", () => {
    const cdn = "https://sns-webpic-qc.xhscdn.com/202607251040";
    const slide = (src: string, index: string, extraClass = "") =>
      el("div", [el("img", [], { src })], {
        class: `swiper-slide${extraClass ? ` ${extraClass}` : ""}`,
        "data-swiper-slide-index": index,
      });
    const noteContainer = el("div", [
      el("div", [text("笔记标题")], { id: "detail-title" }),
      el("div", [text("笔记正文内容")], { id: "detail-desc" }),
      // 实测的 loop 版式：首尾各插一个克隆，第一个是最后一张图的克隆；真实的
      // 末张 slide 带 `swiper-slide-duplicate-prev`，子串匹配会把它误杀。
      el("div", [
        slide(`${cdn}/c/notes_pre_post/third!nd_dft_wlteh_webp_3`, "2", "swiper-slide-duplicate swiper-slide-prev"),
        slide(`${cdn}/a/notes_pre_post/first!nd_dft_wlteh_webp_3`, "0", "swiper-slide-active"),
        slide(`${cdn}/b/notes_pre_post/second!nd_dft_wlteh_webp_3`, "1"),
        slide(`${cdn}/c/notes_pre_post/third!nd_dft_wlteh_webp_3`, "2", "swiper-slide-duplicate-prev"),
        slide(`${cdn}/a/notes_pre_post/first!nd_dft_wlteh_webp_3`, "0", "swiper-slide-duplicate"),
      ], { class: "swiper note-slider" }),
      // 头像与评论配图同域，但既不在轮播里也不该出现在正文。
      el("img", [], { src: "https://sns-avatar-qc.xhscdn.com/avatar/abc?imageView2/2/w/120" }),
      el("div", [
        el("img", [], { src: `${cdn}/d/comment/pic!nc_n_webp_mw_1` }),
      ], { class: "comment-item" }),
    ], { id: "noteContainer" });
    const doc = makeDocument({
      title: "笔记标题 - 小红书",
      href: "https://www.xiaohongshu.com/explore/64703496000000001203e971",
      root: noteContainer,
    });

    const result = extractXiaohongshuPage(doc);

    expect(result.imageCount).toBe(3);
    const gallery = result.text.slice(result.text.indexOf("笔记正文内容"));
    expect(gallery.match(/!\[\]\(([^)]+)\)/gu)).toEqual([
      `![](${cdn}/a/notes_pre_post/first!nd_dft_wlteh_webp_3)`,
      `![](${cdn}/b/notes_pre_post/second!nd_dft_wlteh_webp_3)`,
      `![](${cdn}/c/notes_pre_post/third!nd_dft_wlteh_webp_3)`,
    ]);
    expect(result.text).not.toContain("sns-avatar-qc");
    expect(result.text).not.toContain("/comment/");
  });

  it("falls back to slide DOM order for a Xiaohongshu slider without swiper index attributes", () => {
    const cdn = "https://sns-webpic-qc.xhscdn.com/202607251040";
    const noteContainer = el("div", [
      el("div", [text("笔记标题")], { id: "detail-title" }),
      el("div", [text("笔记正文内容")], { id: "detail-desc" }),
      el("div", [
        el("div", [el("img", [], { src: `${cdn}/a/notes_pre_post/first` })], { class: "swiper-slide" }),
        el("div", [el("img", [], { src: `${cdn}/b/notes_pre_post/second` })], { class: "swiper-slide" }),
        el("div", [el("img", [], { src: `${cdn}/a/notes_pre_post/first` })], { class: "swiper-slide swiper-slide-duplicate" }),
      ], { class: "swiper note-slider" }),
    ], { id: "noteContainer" });
    const doc = makeDocument({
      title: "笔记标题 - 小红书",
      href: "https://www.xiaohongshu.com/explore/64703496000000001203e971",
      root: noteContainer,
    });

    const result = extractXiaohongshuPage(doc);

    expect(result.imageCount).toBe(2);
    expect(result.text.match(/!\[\]\(([^)]+)\)/gu)).toEqual([
      `![](${cdn}/a/notes_pre_post/first)`,
      `![](${cdn}/b/notes_pre_post/second)`,
    ]);
  });

  it("skips the Xiaohongshu gallery for a video note, whose slider only holds the cover", () => {
    const noteContainer = el("div", [
      el("div", [text("视频笔记")], { id: "detail-title" }),
      el("div", [text("视频笔记正文")], { id: "detail-desc" }),
      el("video", [], { src: "blob:https://www.xiaohongshu.com/abc" }),
      el("div", [
        el("div", [el("img", [], { src: "https://sns-webpic-qc.xhscdn.com/x/notes_pre_post/cover" })], { class: "swiper-slide" }),
      ], { class: "swiper note-slider" }),
    ], { id: "noteContainer" });
    const doc = makeDocument({
      title: "视频笔记 - 小红书",
      href: "https://www.xiaohongshu.com/explore/64703496000000001203e971",
      root: noteContainer,
    });

    const result = extractXiaohongshuPage(doc);

    expect(result.imageCount).toBeUndefined();
    expect(result.text).not.toContain("![](");
  });
});

describe("host-scoped content root", () => {
  // 头条的 `.article-content` 把标题行和「时间·来源」行包在正文容器里，而通用候选
  // 顺序又让它排在 `article` 前面。2026-07-26 真机实测两篇：1321→1278、205→165
  // 字符，差值正是那两行。这类"多抓了东西"不会报错也不会崩，只会让每篇头条的正文
  // 开头重复一遍标题，所以只能靠断言正文首段钉住。
  const toutiaoRoot = () =>
    el("div", [
      el("h1", [text("“义乌发展经验”，习近平这样总结")]),
      el("div", [text("2026-07-26 14:02·央视新闻")]),
      el("article", [
        el("p", [text("浙江义乌，一座生长在市场上的城市，连接中国制造的神经末梢，感知全球贸易的脉动。")]),
        el("p", [text("总书记十分关心义乌的发展，在浙江工作期间，多次到义乌调研。")]),
      ]),
    ], { class: "article-content" });

  it("prefers article over .article-content on toutiao so the title line stays out of the body", () => {
    const result = extractCurrentPage(
      makeDocument({
        title: "“义乌发展经验”，习近平这样总结 - 今日头条",
        href: "https://www.toutiao.com/article/7666713007799452212/",
        root: toutiaoRoot(),
      }),
    );
    expect(result.text).toContain("浙江义乌，一座生长在市场上的城市");
    expect(result.text).not.toContain("2026-07-26 14:02·央视新闻");
  });

  it("leaves .article-content alone on every other host", () => {
    // 收窄按站点生效，不动通用候选顺序——那个顺序同时服务所有没在真机验过的站点。
    const result = extractCurrentPage(
      makeDocument({
        title: "Some other site",
        href: "https://example.test/post",
        root: toutiaoRoot(),
      }),
    );
    expect(result.text).toContain("2026-07-26 14:02·央视新闻");
  });
});

describe("body block structure", () => {
  const bodyOf = (root: FakeNode, href = "https://blog.example.test/post"): string =>
    extractCurrentPage(makeDocument({ title: "结构测试", href, root })).text;


  it("serializes a table as a pipe table instead of collapsing the cells", () => {
    const root = el("article", [
      el("h1", [text("压测结果")]),
      el("p", [text("下面这张表是这篇文章最要紧的部分，必须保留列的归属。")]),
      el("table", [
        el("thead", [el("tr", [el("th", [text("方案")]), el("th", [text("P95 延迟")])])]),
        el("tbody", [
          el("tr", [el("td", [text("Qdrant")]), el("td", [text("12 ms")])]),
          el("tr", [el("td", [text("pgvector")]), el("td", [text("31 ms")])]),
        ]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("| 方案 | P95 延迟 |");
    expect(body).toContain("| --- | --- |");
    expect(body).toContain("| Qdrant | 12 ms |");
    expect(body).toContain("| pgvector | 31 ms |");
    // 塌成一行是这条修复之前的症状，不能再出现。
    expect(body).not.toContain("Qdrant12 ms");
  });

  it("keeps rows aligned when the table has no thead and cells are uneven", () => {
    const root = el("article", [
      el("h1", [text("无表头")]),
      el("table", [
        el("tr", [el("td", [text("键")]), el("td", [text("值")])]),
        el("tr", [el("td", [text("超时")])]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("| 键 | 值 |");
    // 缺格补空，而不是让这一行少一列——少列的表在阅读区会整张解析失败。
    // 空格数以出口归一化之后为准：`normalizeMarkdownWhitespace` 会把连续空格压成一个。
    expect(body).toContain("| 超时 | |");
  });

  it("carries column alignment into the separator row", () => {
    const root = el("article", [
      el("h1", [text("对齐")]),
      el("table", [
        el("tr", [
          el("th", [text("名称")]),
          el("th", [text("数量")], { align: "right" }),
          el("th", [text("状态")], { style: "text-align: center" }),
        ]),
        el("tr", [el("td", [text("甲")]), el("td", [text("12")]), el("td", [text("完成")])]),
      ]),
    ]);
    const body = bodyOf(root);
    // 数字列右对齐、状态列居中是作者排版时的决定，抹平会让长表格很难扫读。
    expect(body).toContain("| --- | ---: | :---: |");
  });

  it("leaves alignment unmarked when the page never declares it", () => {
    const root = el("article", [
      el("h1", [text("对齐")]),
      el("table", [
        el("tr", [el("th", [text("甲")]), el("th", [text("乙")])]),
        el("tr", [el("td", [text("1")]), el("td", [text("2")])]),
      ]),
    ]);
    // 读不到就不标——宁可不标，也不要标错一列。
    expect(bodyOf(root)).toContain("| --- | --- |");
  });

  it("escapes pipes inside cells so one cell cannot split into two columns", () => {
    const root = el("article", [
      el("h1", [text("转义")]),
      el("table", [
        el("tr", [el("td", [text("命令")]), el("td", [text("用途")])]),
        el("tr", [el("td", [text("ps | grep swift")]), el("td", [text("查进程")])]),
      ]),
    ]);
    expect(bodyOf(root)).toContain("| ps \\| grep swift | 查进程 |");
  });

  it("leaves layout tables alone", () => {
    // 单行或单列的表几乎都是布局表格（导航条、图文并排）。把它们渲染成表格
    // 比压平更糟，所以要退回普通内容路径。
    const singleRow = el("article", [
      el("h1", [text("布局")]),
      el("table", [el("tr", [el("td", [text("上一篇")]), el("td", [text("下一篇")])])]),
      el("p", [text("这段正文足够长，能保证抽取器不会因为内容太短而回退到别的根。")]),
    ]);
    expect(bodyOf(singleRow)).not.toContain("| --- |");

    const singleColumn = el("article", [
      el("h1", [text("单列")]),
      el("table", [
        el("tr", [el("td", [text("第一行")])]),
        el("tr", [el("td", [text("第二行")])]),
      ]),
      el("p", [text("这段正文足够长，能保证抽取器不会因为内容太短而回退到别的根。")]),
    ]);
    expect(bodyOf(singleColumn)).not.toContain("| --- |");
  });

  it("does not pull nested table rows into the outer table", () => {
    const inner = el("table", [
      el("tr", [el("td", [text("内层甲")]), el("td", [text("内层乙")])]),
      el("tr", [el("td", [text("内层丙")]), el("td", [text("内层丁")])]),
    ]);
    const root = el("article", [
      el("h1", [text("嵌套表格")]),
      el("table", [
        el("tr", [el("td", [text("外层甲")]), el("td", [text("外层乙")])]),
        el("tr", [el("td", [inner]), el("td", [text("外层丁")])]),
      ]),
    ]);
    const body = bodyOf(root);
    // GFM 表达不了嵌套表格，所以内层被压进外层单元格——这没问题。要紧的是它
    // **不能破坏外层结构**：内层的竖线必须全部转义，外层仍然是一张两列的表。
    // 用 querySelectorAll("tr") 收行则会把内层两行也算进外层，拼出一张四行的假表。
    const separators = body.split("\n").filter((line) => line.trim() === "| --- | --- |");
    expect(separators).toHaveLength(1);
    expect(body).toContain("| 外层甲 | 外层乙 |");
    expect(body).toContain("\\| 内层甲 \\| 内层乙 \\|");
  });

  it("numbers ordered list items and honours the start attribute", () => {
    const root = el("article", [
      el("h1", [text("复现步骤")]),
      el("ol", [
        el("li", [text("准备数据集")]),
        el("li", [text("启动三个实例")]),
        el("li", [text("跑 30 分钟预热")]),
      ]),
      el("ol", [el("li", [text("第四步继续")])], { start: "4" }),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("1. 准备数据集");
    expect(body).toContain("2. 启动三个实例");
    expect(body).toContain("3. 跑 30 分钟预热");
    expect(body).toContain("4. 第四步继续");
    expect(body).not.toContain("- 准备数据集");
  });

  it("keeps unordered lists on the dash marker", () => {
    const root = el("article", [
      el("h1", [text("要点")]),
      el("ul", [el("li", [text("第一点")]), el("li", [text("第二点")])]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("- 第一点");
    expect(body).toContain("- 第二点");
    expect(body).not.toContain("1. 第一点");
  });

  it("indents nested sub-items by two spaces per level", () => {
    // 缩进量是和阅读区的约定：`MarkdownPresentation.listDepth` 按两空格一层
    // 折算。改这里就得改那边，否则层级要么消失要么多出一级。
    const root = el("article", [
      el("h1", [text("嵌套")]),
      el("ol", [
        el("li", [
          text("准备数据集"),
          el("ul", [el("li", [text("来源用 MS MARCO 的子集")]), el("li", [text("归一化到单位长度")])]),
        ]),
        el("li", [text("启动三个实例")]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("1. 准备数据集");
    expect(body).toContain("  - 来源用 MS MARCO 的子集");
    expect(body).toContain("  - 归一化到单位长度");
    // 父项的编号不能被子项打断——这正是拆成两个块时会出的错。
    expect(body).toContain("2. 启动三个实例");
    expect(body).not.toContain("1. 准备数据集 - 来源用");
  });

  it("keeps leading indentation through whitespace normalization", () => {
    // 出口归一化原本把整行的连续空格压成一个，两格缩进会被压成一格，层级在
    // 阅读区就还原不出来。行首缩进有语义，只压行内的。
    const root = el("article", [
      el("h1", [text("三层")]),
      el("ul", [
        el("li", [
          text("顶层"),
          el("ul", [el("li", [text("第二层"), el("ul", [el("li", [text("第三层")])])])]),
        ]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("- 顶层");
    expect(body).toContain("  - 第二层");
    expect(body).toContain("    - 第三层");
  });

  it("keeps horizontal rules as section breaks", () => {
    const root = el("article", [
      el("h1", [text("分节")]),
      el("p", [text("上半段讲的是压测结果，下半段讲复现步骤，作者用一条横线分开。")]),
      el("hr"),
      el("p", [text("下半段从这里开始，两段之间原本有一条明确的分隔线。")]),
    ]);
    expect(bodyOf(root)).toContain("\n---\n");
  });

  it("keeps link targets and resolves relative hrefs", () => {
    const root = el("article", [
      el("h1", [text("外链")]),
      el("p", [
        text("完整配置见"),
        el("a", [text("仓库")], { href: "/example/bench" }),
        text("，另见"),
        el("a", [text("官网")], { href: "https://qdrant.tech" }),
        text("。"),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("[仓库](https://blog.example.test/example/bench)");
    expect(body).toContain("[官网](https://qdrant.tech/)");
  });

  it("does not wrap an image in link syntax", () => {
    // 真机在维基百科信息框上抓到的：`<a><img></a>` 原本被打碎成 `[!图像(src)](href)`
    // ——既不是图片也不是链接。图片语法自带方括号，而链接标签必须清方括号，
    // 两条规则撞在一起。保住图片，放弃这一个链接地址。
    const root = el("article", [
      el("h1", [text("图片链接")]),
      el("p", [text("这段正文足够长，能保证抽取器不会因为内容太短而回退到别的根。")]),
      el("a", [el("img", [], { src: "https://cdn.example.test/logo.png", alt: "标志" })], {
        href: "https://example.test/about",
      }),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("![标志](https://cdn.example.test/logo.png)");
    expect(body).not.toContain("[!标志(");
    expect(body).not.toContain("!标志(https");
  });

  it("keeps only the label for links that cannot be opened offline", () => {
    const root = el("article", [
      el("h1", [text("非 http 链接")]),
      el("p", [
        text("回到"),
        el("a", [text("顶部")], { href: "#top" }),
        text("，或者"),
        el("a", [text("写信")], { href: "mailto:alice@example.test" }),
        text("，也可以"),
        el("a", [text("展开")], { href: "javascript:void(0)" }),
        text("。"),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("回到顶部，或者写信，也可以展开。");
    expect(body).not.toContain("mailto:");
    expect(body).not.toContain("javascript:");
    expect(body).not.toContain("](#top)");
  });

  it("marks figure captions so they stop reading as body prose", () => {
    const root = el("article", [
      el("h1", [text("配图")]),
      el("figure", [
        el("img", [], { src: "https://cdn.example.test/bench.png", alt: "压测曲线" }),
        el("figcaption", [text("图 1：P95 延迟随并发变化")]),
      ]),
      el("p", [text("这段正文足够长，能保证抽取器不会因为内容太短而回退到别的根。")]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("![压测曲线](https://cdn.example.test/bench.png)");
    expect(body).toContain("*图 1：P95 延迟随并发变化*");
  });
});

describe("inline and block formats that change meaning when flattened", () => {
  const bodyOf = (root: FakeNode, href = "https://blog.example.test/post"): string =>
    extractCurrentPage(makeDocument({ title: "格式测试", href, root })).text;

  it("keeps strikethrough so struck-out text cannot read as advice", () => {
    const root = el("article", [
      el("h1", [text("做法")]),
      el("p", [text("推荐："), el("del", [text("已废弃的做法")]), text("、"), el("s", [text("旧写法")])]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("~~已废弃的做法~~");
    expect(body).toContain("~~旧写法~~");
  });

  it("keeps author highlights distinguishable from emphasis", () => {
    const root = el("article", [
      el("h1", [text("重点")]),
      el("p", [text("其中 "), el("mark", [text("这句最要紧")]), text(" 值得注意，"), el("strong", [text("这是强调")])]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("==这句最要紧==");
    // 高亮不能降级成加粗，否则和原文真正的强调混为一谈。
    expect(body).toContain("**这是强调**");
    expect(body).not.toContain("**这句最要紧**");
  });

  it("keeps adjacent strikethroughs from merging into one broken marker", () => {
    const root = el("article", [
      el("h1", [text("相邻")]),
      el("p", [el("del", [text("甲")]), el("del", [text("乙")])]),
    ]);
    const body = bodyOf(root);
    // `~~甲~~~~乙~~` 里四个连续波浪号会被解析成一个空标记，两个词都消失。
    expect(body).not.toContain("~~~~");
    expect(body).toContain("~~甲~~");
    expect(body).toContain("~~乙~~");
  });

  it("does not wrap a term that already contains asterisks", () => {
    const root = el("article", [
      el("h1", [text("术语")]),
      el("dl", [
        el("dt", [text("*星号*开头")]),
        el("dd", [text("解释一")]),
        el("dt", [text("普通术语")]),
        el("dd", [text("解释二")]),
      ]),
    ]);
    const body = bodyOf(root);
    // `***星号*开头**` 会被当成粗斜体，配对全乱。
    expect(body).not.toContain("***");
    expect(body).toContain("*星号*开头");
    // 不含星号的术语照常加粗。
    expect(body).toContain("**普通术语**");
  });

  it("keeps an overlong summary as prose instead of a heading", () => {
    const long = "这个 summary 特别长，长到不该当标题：它其实是一整段说明文字，抬成标题会破坏文档结构";
    const root = el("article", [
      el("h1", [text("折叠")]),
      el("details", [el("summary", [text(long)]), el("p", [text("折叠正文")])]),
    ]);
    const body = bodyOf(root);
    expect(body).not.toMatch(new RegExp("#+ " + long.slice(0, 10)));
    expect(body).toContain(long);
    expect(body).toContain("折叠正文");
  });

  it("still lifts a short summary into a heading", () => {
    const root = el("article", [
      el("h1", [text("折叠")]),
      el("details", [el("summary", [text("短标题")]), el("p", [text("正文")])]),
    ]);
    expect(bodyOf(root)).toMatch(/#+ 短标题/);
  });

  it("maps super and subscripts to unicode so formulas stay correct", () => {
    const root = el("article", [
      el("h1", [text("公式")]),
      el("p", [text("E=mc"), el("sup", [text("2")]), text("，10"), el("sup", [text("6")]), text("，H"), el("sub", [text("2")]), text("O")]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("E=mc\u00B2");
    expect(body).toContain("10\u2076");
    expect(body).toContain("H\u2082O");
  });

  it("keeps adjacent footnote superscripts apart", () => {
    const root = el("article", [
      el("h1", [text("脚注")]),
      el("p", [text("(LZW)."), el("sup", [text("43")]), el("sup", [text("44")]), text(" Further")]),
    ]);
    // 粘在一起的「⁴³⁴⁴」像一个数。
    expect(bodyOf(root)).toContain("(LZW).\u2074\u00B3\u2009\u2074\u2074 Further");
  });

  it("leaves a superscript alone when it cannot be fully mapped", () => {
    const root = el("article", [
      el("h1", [text("脚注")]),
      el("p", [text("见"), el("sup", [text("[1]")])]),
    ]);
    // 半转的结果比不转更难读，而且看不出哪部分原本是上标。
    expect(bodyOf(root)).toContain("[1]");
  });

  it("pairs definition terms with their descriptions", () => {
    const root = el("article", [
      el("h1", [text("术语")]),
      el("dl", [
        el("dt", [text("幂等")]),
        el("dd", [text("同一请求执行多次结果一致。")]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("**幂等**");
    expect(body).toContain("同一请求执行多次结果一致。");
    // 术语和解释不能黏在同一行
    expect(body).not.toContain("**幂等**同一请求");
  });

  it("lifts a details summary into a heading instead of loose prose", () => {
    const root = el("article", [
      el("h1", [text("说明")]),
      el("details", [
        el("summary", [text("点击展开：实现细节")]),
        el("p", [text("折叠区里的正文内容。")]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toMatch(/#+ 点击展开：实现细节/);
    expect(body).toContain("折叠区里的正文内容。");
  });

  it("keeps nested quotes on separate levels", () => {
    const root = el("article", [
      el("h1", [text("引用")]),
      el("blockquote", [
        el("p", [text("外层引用")]),
        el("blockquote", [el("p", [text("嵌套的内层引用")])]),
      ]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("> 外层引用");
    expect(body).toContain(">> 嵌套的内层引用");
    // 两层不能压成一行
    expect(body).not.toContain("> 外层引用 > 嵌套");
  });

  it("carries the code language through to the fence", () => {
    const root = el("article", [
      el("h1", [text("代码")]),
      el("pre", [el("code", [text("let x = 1")], { class: "language-swift" })]),
    ]);
    expect(bodyOf(root)).toContain("```swift");
  });

  it("does not invent a language when the class says nothing", () => {
    const root = el("article", [
      el("h1", [text("代码")]),
      el("pre", [el("code", [text("plain")], { class: "highlight" })]),
    ]);
    const body = bodyOf(root);
    expect(body).toContain("```\nplain");
  });
});

describe("footnote section", () => {
  const bodyOf = (root: FakeNode, href = "https://blog.example.test/post"): string =>
    extractCurrentPage(makeDocument({ title: "脚注", href, root })).text;

  it("drops the jump-back control that only makes sense on the live page", () => {
    const root = el("article", [
      el("h1", [text("正文")]),
      el("p", [text("一段带引用的话。")]),
      el("ol", [
        el("li", [
          el("span", [el("a", [text("\u2191")], { href: "#cite_ref-1" })], { class: "mw-cite-backlink" }),
          text("Kozlan, Melanie (2010). 文章标题."),
        ]),
      ]),
    ]);
    const body = bodyOf(root);
    // 离线阅读里这个箭头跳不回去，只会在每条注释前留一个孤零零的记号。
    expect(body).not.toContain("\u2191");
    expect(body).toContain("Kozlan, Melanie (2010). 文章标题.");
  });

  it("keeps arrows that are real content", () => {
    const root = el("article", [
      el("h1", [text("流程")]),
      el("p", [text("A \u2191 B \u2191 C 表示逐级上升。")]),
    ]);
    // 判据要求元素内容极短且带 backlink 语义，正文里的箭头不该被误伤。
    expect(bodyOf(root)).toContain("A \u2191 B \u2191 C");
  });
});

describe("capture completeness (2026-10-02 测试表)", () => {
  const paragraph = (value: string) => el("p", [text(value)]);
  const card = () => el("article", [el("h3", [text("推荐阅读的另一篇文章")]), paragraph("一句话简介。")]);

  it("skips a wall of recommendation cards and keeps the article written straight into <main>", () => {
    const body = Array.from({ length: 20 }, (_, index) => paragraph(`这是正文第 ${index + 1} 段，讲清楚这篇文章真正要说的事。`));
    const root = el("main", [el("h1", [text("正文标题")]), ...body, el("section", [card(), card(), card()])]);
    const page = extractCurrentPage(makeDocument({ title: "正文标题", href: "https://arena.example/blog/post", root }));
    expect(page.text).toContain("这是正文第 20 段");
    expect(page.characterCount).toBeGreaterThan(400);
  });

  it("emits only the video for a player shell, never its control labels", () => {
    const player = el("div", [
      el("video", [], { src: "https://video.example/a.mp4" }),
      el("xg-replay", [text("重播")]),
      el("div", [text("进入全屏")], { class: "xg-tips" }),
    ], { class: "tt-video-box xgplayer xgplayer-pc" });
    const root = el("article", [paragraph("视频新闻的导语，说明这段视频讲了什么内容。"), player]);
    const page = extractCurrentPage(makeDocument({ title: "视频新闻", href: "https://news.example/a/1", root }));
    expect(page.text).toContain("视频新闻的导语");
    expect(page.text).not.toContain("重播");
    expect(page.text).not.toContain("进入全屏");
  });

  it("keeps article images but drops avatars, icons and spacer pixels", () => {
    const root = el("article", [
      paragraph("正文第一段，下面是一张配图，用来说明结论。"),
      el("img", [], { class: "ss__user__avatar", src: "https://cdn.example/avatar/u1.png" }),
      el("img", [], { src: "https://cdn.example/trans_1x1.gif" }),
      el("img", [], { src: "https://cdn.example/a.png?imageMogr2/thumbnail/!72x72r" }),
      el("img", [], { src: "https://cdn.example/figure-1.png", alt: "示意图" }),
      paragraph("正文第二段，接着上面的图继续讲下去。"),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "配图文章", href: "https://blog.example/p/1", root }));
    expect(page.text).toContain("![示意图](https://cdn.example/figure-1.png)");
    expect(page.text).not.toContain("avatar/u1.png");
    expect(page.text).not.toContain("trans_1x1.gif");
    expect(page.text).not.toContain("72x72");
  });

  it("refuses Zhihu's verification redirect and Xiaohongshu's unavailable-note page", () => {
    const shell = el("main", [paragraph("请您登录后查看更多专业优质内容。"), paragraph("想来知乎工作？请发送邮件到 jobs@zhihu.com")]);
    const zhihu = extractCurrentPage(makeDocument({
      title: "知乎", href: "https://www.zhihu.com/account/unhuman?type=U4E3Z1&need_login=true", root: shell,
    }));
    expect(zhihu.captureIssue).toBe("CAPTURE_SECURITY_CHALLENGE");
    const nav = el("main", [el("ul", [el("li", [text("发现")]), el("li", [text("直播")]), el("li", [text("发布")])]), paragraph("沪ICP备13030189号 营业执照")]);
    const xhs = extractCurrentPage(makeDocument({
      title: "小红书", href: "https://www.xiaohongshu.com/404?source=/404/sec_x&error_code=300031", root: nav,
    }));
    expect(xhs.captureIssue).toBe("CAPTURE_PAGE_LOAD_FAILED");
  });
});

describe("empty markup leaves no stray markers (2026-10-02 公众号)", () => {
  it("drops empty headings and empty bold instead of leaving # and ****", () => {
    const root = el("article", [
      el("h1", [text("  ")]),
      el("p", [text("正文第一段，讲这篇文章要说的事情，足够长。")]),
      el("p", [el("strong", [text("")]), text("第二段。")]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "公众号文章", href: "https://blog.example/p/2", root }));
    expect(page.text).not.toMatch(/^#\s*$/mu);
    expect(page.text).not.toContain("****");
    expect(page.text).toContain("第二段。");
  });
});

describe("block and error pages are never saved as articles (2026-10-02 Medium)", () => {
  it("flags a Cloudflare block page whatever its title says", () => {
    const root = el("main", [
      el("h2", [text("Sorry, you have been blocked")]),
      el("p", [text("You are unable to access medium.com. This website is using a security service to protect itself from online attacks.")]),
      el("p", [text("Cloudflare Ray ID: a44107d90b534e41 • Performance & security by Cloudflare")]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "Attention Required! | Cloudflare", href: "https://medium.com/p/abc", root }));
    expect(page.captureIssue).toBe("CAPTURE_SECURITY_CHALLENGE");
  });

  it("flags Medium's own server error page", () => {
    const root = el("main", [
      el("p", [text("500")]),
      el("h2", [text("Apologies, but something went wrong on our end.")]),
      el("p", [text("Refresh the page, check Medium's site status, or find something interesting to read.")]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "Medium", href: "https://medium.com/codetodeploy/a-post-fba295ade37d", root }));
    expect(page.captureIssue).toBe("CAPTURE_PAGE_LOAD_FAILED");
  });
});

describe("login pages are not content (2026-10-02 知乎)", () => {
  it("flags a page that ended on /signin", () => {
    const root = el("main", [el("p", [text("其他方式登录。未注册手机验证后自动登录，注册即代表同意《知乎协议》《隐私保护指引》。")])]);
    const page = extractCurrentPage(makeDocument({ title: "知乎", href: "https://www.zhihu.com/signin?next=%2F", root }));
    expect(page.captureIssue).toBe("CAPTURE_LOGIN_WALL");
  });
});

describe("unfinished React streaming (2026-10-02 arena.ai in Safari WebKit)", () => {
  it("reads the article from the hidden streaming chunk when <main> is still empty", () => {
    const paragraphs = Array.from({ length: 30 }, (_, index) => el("p", [text(`流式渲染块里的正文第 ${index + 1} 段，内容足够长，用来说明这篇文章。`)]));
    const root = el("div", [
      el("main", [el("template", [], { id: "B:3" })]),
      el("section", [el("article", [el("h3", [text("推荐卡片一")]), el("p", [text("一句话简介。")])])]),
      el("div", paragraphs, { hidden: "", id: "S:3" }),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "文章", href: "https://arena.example/blog/post", root }));
    expect(page.text).toContain("流式渲染块里的正文第 30 段");
  });
});

describe("page translation detection (2026-10-02)", () => {
  it("recognizes X's own auto-translation label and explicit translator markers, never guesses from lang", async () => {
    const { detectPageTranslation } = await import("../src/content/extract");
    const xPost = el("article", [
      el("span", [text("翻译自 英语")]),
      el("span", [text("显示原文")]),
      el("p", [text("我们给Jev提供了2,029个真实的电话呼叫。")]),
    ]);
    expect(detectPageTranslation(makeDocument({ title: "X", href: "https://x.com/muratcan/status/2104959648482701686", root: xPost }))).toBe("X 自动翻译");
    // 原文就是中文的帖子：没有「翻译自」标记，不提醒。
    const chinesePost = el("article", [el("p", [text("感受一下Muse直出的视频！")])]);
    expect(detectPageTranslation(makeDocument({ title: "X", href: "https://x.com/leaf_sanren/status/2105645639703183753", root: chinesePost }))).toBeUndefined();
    const doc = (htmlClass: string) => ({
      documentElement: { getAttribute: (name: string) => (name === "class" ? htmlClass : null) },
      querySelector: () => null,
      location: { href: "https://example.com/post" },
    }) as unknown as Document;
    // 装了 Trancy 但页面没翻：不再按类名和语言去猜。
    expect(detectPageTranslation(doc("trancy-zh-CN"))).toBeUndefined();
    expect(detectPageTranslation(doc("translated-ltr"))).toBe("浏览器自带翻译");
  });
});

describe("Medium member-only preview (2026-10-02)", () => {
  it("marks a member-only story as visible-only instead of a full article", () => {
    const root = el("article", [
      el("p", [text("Member-only story")]),
      el("h1", [text("How To Run Claude Like a Tech Lead")]),
      el("p", [text("A month ago I wrote about treating Claude like a junior teammate instead of a search box.")]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "Medium", href: "https://medium.com/codetodeploy/a-post-fba295ade37d", root }));
    expect(page.completeness).toBe("visible_only");
  });
});

describe("inline emphasis edges (2026-10-02 arena.ai)", () => {
  it("keeps the space after bold text, separates touching emphasis runs and drops alt-less unloadable images", () => {
    const root = el("article", [
      el("p", [el("strong", [text("A simple harness can be competitive. ")]), text("Pi, a minimal harness, is competitive on cost.")]),
      el("p", [el("strong", [text("Models may perform better with other harnesses than their own.")]), el("em", [el("strong", [text("So your Claude models may not need Claude Code.")])])]),
      el("img", [], { src: "data:image/svg+xml;base64,AAA" }),
      el("p", [text("正文最后一段，用来凑够长度，确保这是一篇正常的文章内容。")]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "Arena", href: "https://arena.example/blog/post", root }));
    expect(page.text).toContain("**A simple harness can be competitive.** Pi,");
    expect(page.text).toContain("own.** ***So your Claude");
    expect(page.text).not.toContain("*****");
    expect(page.text).not.toMatch(/^图像$/mu);
  });
});

describe("images inside tables (2026-10-02 Wikipedia infobox)", () => {
  it("lifts cell images above the table so the table stays one block", () => {
    const row = (k: string, v: string) => el("tr", [el("th", [text(k)]), el("td", [text(v)])]);
    const root = el("article", [
      el("p", [text("GIF 是一种位图格式，这里是正文的第一段，足够长。")]),
      el("table", [el("tbody", [
        el("tr", [el("td", [el("img", [], { src: "https://upload.example/Rotating_earth.gif", alt: "地球" }), text("An animated GIF")], { colspan: "2" })]),
        row("Filename extension", ".gif"),
        row("Developed by", "CompuServe"),
      ])]),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "GIF", href: "https://en.wikipedia.org/wiki/GIF", root }));
    const imageAt = page.text.indexOf("![地球](https://upload.example/Rotating_earth.gif)");
    const tableAt = page.text.indexOf("| Filename extension | .gif |");
    expect(imageAt).toBeGreaterThan(-1);
    expect(tableAt).toBeGreaterThan(imageAt);
    const tableBlock = page.text.slice(page.text.indexOf("|", imageAt));
    expect(tableBlock.split("\n\n")[0]).not.toContain("![");
  });
});

describe("navigation images (2026-10-02 Paul Graham)", () => {
  it("drops image-map navigation and logos that link back to the home page", () => {
    const root = el("div", [
      el("img", [], { src: "https://s.example/aah/paulgraham/bel-7.gif", width: "69", height: "357", usemap: "#nav" }),
      el("a", [el("img", [], { src: "https://s.example/aah/paulgraham/bel-8.gif", width: "410", height: "45" })], { href: "index.html" }),
      el("p", [text("Essay body paragraph that is long enough to count as the article content of this page.")]),
      el("a", [el("img", [], { src: "https://cdn.example/figure-big.jpg", alt: "figure" })], { href: "figure-big.jpg" }),
    ]);
    const page = extractCurrentPage(makeDocument({ title: "How to Do Great Work", href: "https://paulgraham.com/greatwork.html", root }));
    expect(page.text).not.toContain("bel-7.gif");
    expect(page.text).not.toContain("bel-8.gif");
    expect(page.text).toContain("figure-big.jpg");
  });

  it("recognizes Substack's own translation badge", async () => {
    const { detectPageTranslation } = await import("../src/content/extract");
    const root = el("main", [el("div", [text("已翻译")]), el("p", [text("在我与科技公司CEO好友的小型群聊中，大家都在打赌。")])]);
    expect(detectPageTranslation(makeDocument({ title: "Substack", href: "https://substack.com/home/post/p-214463802", root }))).toBe("Substack 自动翻译");
  });
});

describe("Zhihu collapsed answers (2026-10-02)", () => {
  it("prefers the full answer in js-initialData over the collapsed preview, and marks only truncated answers", () => {
    const full = "第一段：知龄近8年，几乎每天都会刷知乎，应该算知乎的重度用户了吧。第二段：经理语重心长地对我们说，上班的时候也收敛一点。第三段：说完经理顿了顿。";
    const answerID = "1992353258262504861";
    const initialData = (truncated: boolean) => JSON.stringify({ initialState: { entities: { answers: { [answerID]: { content: `<p>${full}</p>`, contentNeedTruncated: truncated } } } } });
    const parsed = el("div", [el("p", [text(full)])]);
    vi.stubGlobal("DOMParser", class { parseFromString() { return { body: { firstElementChild: parsed } }; } });
    try {
      const page = (truncated: boolean) => extractCurrentPage(makeDocument({
        title: "如何正确使用知乎？",
        href: `https://www.zhihu.com/question/19550225/answer/${answerID}`,
        root: el("div", [
          el("script", [text(initialData(truncated))], { id: "js-initialData" }),
          el("div", [text("知龄近8年，几乎每天都会刷知乎，……")], { class: "RichText ztext" }),
          // 没登录时总有登录框，短回答也有：不能拿它判断截断。
          el("div", [text("登录")], { class: "signFlowModal" }),
        ]),
      }));
      const complete = page(false);
      expect(complete.text).toContain("第三段：说完经理顿了顿。");
      expect(complete.completeness).not.toBe("visible_only");
      expect(page(true).completeness).toBe("visible_only");
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe("Zhihu read-more (2026-10-02)", () => {
  const answerID = "1992353258262504861";
  const setup = (readMoreNeedsLogin: boolean) => {
    const body = el("div", [text("知龄近8年，几乎每天都会刷知乎……")], { class: "RichText ztext" });
    const button = el("button", [text("阅读全文")]);
    let clicks = 0;
    (button as unknown as { click: () => void }).click = () => {
      clicks += 1;
      const more = text("知龄近8年，几乎每天都会刷知乎。展开后的第二段、第三段，一直到回答结束。");
      body.childNodes = [more];
      body.textContent = more.textContent ?? "";
      focal.textContent = (body.textContent ?? "") + "阅读全文";
    };
    const focal = el("div", [body, button], { "data-zop": `{"itemId":"${answerID}"}` });
    const initialData = el("script", [text(JSON.stringify({ initialState: { entities: { answers: { [answerID]: { forceLoginWhenClickReadMore: readMoreNeedsLogin } } } } }))], { id: "js-initialData" });
    const documentLike = makeDocument({ title: "知乎", href: `https://www.zhihu.com/question/19550225/answer/${answerID}`, root: el("div", [initialData, focal]) });
    return { documentLike, clicks: () => clicks };
  };

  it("clicks read-more inside the focal answer and waits for the full text", async () => {
    const { expandZhihuAnswer } = await import("../src/content/extract");
    const { documentLike, clicks } = setup(false);
    await expandZhihuAnswer(documentLike, 500);
    expect(clicks()).toBe(1);
    expect(extractCurrentPage(documentLike).text).toContain("一直到回答结束");
  });

  it("does not click when Zhihu says read-more needs login", async () => {
    const { expandZhihuAnswer } = await import("../src/content/extract");
    const { documentLike, clicks } = setup(true);
    await expandZhihuAnswer(documentLike, 200);
    expect(clicks()).toBe(0);
  });
});

describe("back-navigation links are not body text (2026-10-03)", () => {
  it("drops a line that is only a 'Back to …' or 返回 link", async () => {
    const { stripBoilerplateLines } = await import("../src/content/extract");
    const result = stripBoilerplateLines("[Back to All Articles](https://arena.ai/blog)\n\n[返回首页](/)\n\n正文第一段，[返回](/x)这种在句中的链接要留着。");
    expect(result).not.toContain("Back to All Articles");
    expect(result).not.toContain("返回首页");
    expect(result).toContain("正文第一段，[返回](/x)这种在句中的链接要留着。");
  });
});

describe("inline spans are text, not comment sections (2026-10-02 知乎划线评论)", () => {
  it("keeps sentences wrapped in comment-highlight spans and still drops real comment blocks", () => {
    const sentence = (value: string) => el("span", [text(value)], { class: "RichText-SegmentComment comment-highlight" });
    const root = el("div", [
      el("p", [sentence("知龄近8年，几乎每天都会刷知乎，"), sentence("只是因为我手机上所有常用的APP里，用来上班摸鱼最不容易被发现的，就是知乎了……")]),
      el("p", [sentence("记得上一份工作的时候，有一次部门里开会，经理老哥语重心长的对我们说。")]),
      // 整块区域照删（测试用的假页面不认 `i` 标记的类名选择器，用 aside 代表整块杂项）。
      el("aside", [el("p", [text("这是一条评论区里的评论，不该进正文。")])], { class: "CommentListV2" }),
    ], { class: "RichText ztext" });
    const page = extractCurrentPage(makeDocument({ title: "知乎", href: "https://www.zhihu.com/question/19550225/answer/1992353258262504861", root }));
    expect(page.text).toContain("就是知乎了……");
    expect(page.text).toContain("经理老哥语重心长的对我们说。");
    expect(page.text).not.toContain("评论区里的评论");
    // 句子之间不补空格：span 是行内文字。
    expect(page.text).toContain("几乎每天都会刷知乎，只是因为我手机上");
  });

  it("joins a half-sentence span with the text around it", () => {
    const root = el("div", [
      el("div", [
        text("记"),
        el("span", [text("得上一份工作的时候，经理老哥说上班摸鱼被领导撞见总还是不好的")], { class: "comment-highlight" }),
        text("。"),
      ]),
      el("p", [text("这是正文后面的一段话，保证正文足够长。".repeat(6))]),
    ], { class: "RichText ztext" });
    const page = extractCurrentPage(makeDocument({ title: "知乎", href: "https://www.zhihu.com/question/1/answer/2", root }));
    expect(page.text).toContain("记得上一份工作的时候");
    expect(page.text).toContain("总还是不好的。");
  });
});
