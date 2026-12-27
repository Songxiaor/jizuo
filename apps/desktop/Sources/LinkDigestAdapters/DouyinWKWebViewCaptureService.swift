import Foundation
import LinkDigestCore
import WebKit

/// 抖音渲染兜底的尝试策略。
///
/// 实测（同款 UA + 同一段提取脚本，匿名）：一条视频页要 12–15 秒才渲染出可保存的内容。
/// 原来的 20 秒窗口在白天刚够；凌晨自动化时段汲作在后台，App Nap 会把页面加载拖慢，
/// 差一点就永远失败。这里放宽到 35 秒，并且截止时还没有可保存页面就换一个新会话再试一次
/// ——后台被降速时，第二次多半落在新预算里。
public enum DouyinCaptureRetryPolicy {
  public static let maximumAttempts = 2
  public static let videoTimeout: Duration = .seconds(35)
  public static let noteTimeout: Duration = .seconds(35)

  public static func timeout(for url: URL) -> Duration {
    if DouyinURL.awemeID(from: url) != nil, !DouyinURL.isNotePath(url) { return videoTimeout }
    return noteTimeout
  }

  /// 只有「页面没在时限内加载出来」值得自动重试：跳到别的站、要验证、被取消，
  /// 再开一次会话结果一样，重试只会把失败时间拖长一倍。
  public static func shouldRetry(after error: ManualLinkError, attempt: Int) -> Bool {
    attempt < maximumAttempts && error == .timedOut
  }
}

/// Rendered fallback for a manually submitted Douyin URL.
///
/// 公开 HTML 先走适配器。图文桌面页往往只是空 SPA，这里用设置里同一份
/// 抖音登录分区去渲染当前作品，再只读这一条的标题、正文和正片图。
@MainActor
public final class DouyinWKWebViewCaptureService: DouyinWebCapturing {
  private let dataStore: WKWebsiteDataStore
  private let userAgent: String
  private let now: @Sendable () -> Date

  public init(
    dataStore: WKWebsiteDataStore,
    userAgent: String,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.dataStore = dataStore
    self.userAgent = userAgent
    self.now = now
  }

  public func capture(url: URL) async throws -> CapturedDocument {
    try DouyinWebCapturePolicy.validateNavigationURL(url)
    var attempt = 0
    while true {
      attempt += 1
      let session = DouyinWKWebViewCaptureSession(
        initialURL: url,
        dataStore: dataStore,
        userAgent: userAgent,
        now: now
      )
      do {
        return try await withTaskCancellationHandler {
          try await session.run()
        } onCancel: {
          Task { @MainActor in session.cancel() }
        }
      } catch let error as ManualLinkError {
        guard !Task.isCancelled,
              DouyinCaptureRetryPolicy.shouldRetry(after: error, attempt: attempt)
        else { throw error }
        AppLog.notice(.capture, "douyin_capture_retry", [
          "attempt": String(attempt),
          "code": "timedOut",
          "timeout_s": String(DouyinCaptureRetryPolicy.timeout(for: url).components.seconds),
        ])
      }
    }
  }
  /// 用锚定后的页面状态（`stateSnippet`）调和 DOM 抓取结果：
  /// 1. 未通过作品身份核验的 DOM `<video>` 地址与时长一律丢弃，绝不把占位/广告播放器当正片；
  /// 2. 锚定到当前 `awemeID` 的状态地址与时长优先覆盖 DOM 值，避免 2.6 秒占位时长压住正片时长。
  public static func reconcileRenderedMedia(
    page: DouyinRenderedPage,
    stateSnippet: String?,
    videoIdentityVerified: Bool
  ) -> DouyinRenderedPage {
    if page.imageURLs.isEmpty,
       let stateSnippet, !stateSnippet.isEmpty {
      let gallery = DouyinPageParser.parseGalleryImageURLs(
        stateSnippet,
        pageURL: page.canonicalURL
      )
      if !gallery.isEmpty {
        return DouyinRenderedPage(
          awemeID: page.awemeID,
          canonicalURL: page.canonicalURL,
          title: page.title,
          description: page.description,
          author: page.author,
          publishedAt: page.publishedAt,
          videoURL: nil,
          coverURL: page.coverURL,
          durationSeconds: nil,
          imageURLs: gallery,
          likes: page.likes,
          comments: page.comments,
          shares: page.shares,
          collects: page.collects
        )
      }
    }

    let verifiedDOMVideoURL = videoIdentityVerified ? page.videoURL : nil
    let verifiedDOMDuration = videoIdentityVerified ? page.durationSeconds : nil
    let parsed: DouyinParsedPage? = if let stateSnippet, !stateSnippet.isEmpty {
      DouyinPageParser.parseStateSnippet(stateSnippet, pageURL: page.canonicalURL)
    } else {
      nil
    }
    // DOM `<video src>` 可能是封面图、条目页或未绑定的占位播放器；
    // 即便已有 https 地址，仍以锚定后的 play_addr 与状态时长为准。
    let chosen = DouyinPlayableURL.select(
      primary: parsed?.videoURL,
      secondary: verifiedDOMVideoURL
    )
    let resolvedDuration = parsed?.durationSeconds ?? verifiedDOMDuration
    let resolvedCover = page.coverURL ?? parsed?.coverURL
    if chosen != page.videoURL
        || resolvedDuration != page.durationSeconds
        || resolvedCover != page.coverURL {
      return DouyinRenderedPage(
        awemeID: page.awemeID,
        canonicalURL: page.canonicalURL,
        title: page.title,
        description: page.description,
        author: page.author,
        publishedAt: page.publishedAt,
        videoURL: chosen,
        coverURL: resolvedCover,
        durationSeconds: resolvedDuration,
        imageURLs: page.imageURLs,
        likes: page.likes,
        comments: page.comments,
        shares: page.shares,
        collects: page.collects
      )
    }
    return page
  }
}

@MainActor
private final class DouyinWKWebViewCaptureSession: NSObject, WKNavigationDelegate, WKUIDelegate {
  private static let pollInterval: Duration = .milliseconds(250)

  /// Installed before page scripts. It observes only responses already loaded
  /// by the dedicated Douyin page and retains one bounded in-memory window
  /// around that page's exact aweme id. Nothing is logged or persisted.
  private static let currentAwemeResponseJavaScript = #"""
  (() => {
    if (window.__linkdigestResponseObserverInstalled) return;
    window.__linkdigestResponseObserverInstalled = true;
    window.__linkdigestCapturedAwemeState = '';

    const currentID = () => {
      try {
        const url = new URL(document.location.href);
        for (const key of ['modal_id', 'aweme_id', 'item_id', 'video_id', 'group_id']) {
          const value = url.searchParams.get(key);
          if (/^\d{8,25}$/.test(value || '')) return value;
        }
        const match = url.pathname.match(/\/(?:video|note|share\/video|share\/note)\/(\d{8,25})(?:\/|$)/);
        return match && match[1] ? match[1] : '';
      } catch (_) { return ''; }
    };
    const retainCurrent = (raw) => {
      try {
        const value = String(raw || '');
        const id = currentID();
        if (!id || value.length > 8000000) return;
        const hit = value.indexOf(id);
        if (hit < 0) return;
        // 长视频的详情响应里清晰度档位多，常有十几万字；原来只截 id 前后各 11.9 万字，
        // 会把 JSON 尾巴截掉、解析失败，退回播放器里下不了的临时地址。整段放得下就整段留。
        const whole = value.length <= 900000;
        const lower = whole ? 0 : Math.max(0, hit - 450000);
        const upper = whole ? value.length : Math.min(value.length, hit + id.length + 450000);
        const snippet = value.slice(lower, upper);
        if (/play_addr|playAddr|playApi|url_list|urlList|aweme_images|image_post|tplv-dy-aweme-images/.test(snippet)) {
          window.__linkdigestCapturedAwemeState = snippet;
        }
      } catch (_) {}
    };

    const originalFetch = window.fetch;
    if (typeof originalFetch === 'function') {
      window.fetch = async function(...args) {
        const response = await originalFetch.apply(this, args);
        try {
          const type = String(response.headers.get('content-type') || '').toLowerCase();
          const length = Number(response.headers.get('content-length') || 0);
          if ((type.includes('json') || type.includes('text')) && (!length || length <= 8000000)) {
            response.clone().text().then(retainCurrent).catch(() => {});
          }
        } catch (_) {}
        return response;
      };
    }

    const originalOpen = XMLHttpRequest.prototype.open;
    const originalSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function(...args) {
      this.__linkdigestObservedRequest = true;
      return originalOpen.apply(this, args);
    };
    XMLHttpRequest.prototype.send = function(...args) {
      if (this.__linkdigestObservedRequest) {
        this.addEventListener('load', function() {
          try {
            if (!this.responseType || this.responseType === 'text') {
              retainCurrent(this.responseText);
            }
          } catch (_) {}
        }, { once: true });
      }
      return originalSend.apply(this, args);
    };
  })();
  """#

  /// This intentionally does not walk `document.body` for capture text.
  /// Body text is consulted only for a bounded verification marker and the
  /// dedicated page's `发布时间` label.
  private static let extractionJavaScript = #"""
  (() => {
    const normalize = (value) => String(value || '')
      .replace(/\u00a0/g, ' ')
      .replace(/[ \t\r\n]+/g, ' ')
      .trim();
    const href = String(document.location.href || '');
    // 诊断用：截止时要知道页面停在哪一步。只取 host 与路径形状（长数字换成 {id}），
    // 标题只回答「空不空」，正文一个字都不带出页面。
    const probe = () => {
      let host = '';
      let path = '';
      try {
        const current = new URL(href);
        host = current.hostname.toLowerCase();
        path = current.pathname;
      } catch (_) {}
      return {
        pageHost: host,
        pagePathShape: path.replace(/[0-9]{4,}/g, '{id}'),
        titleEmpty: !normalize(document.title)
      };
    };
    let awemeID = '';
    try {
      const url = new URL(href);
      for (const key of ['modal_id', 'aweme_id', 'item_id', 'video_id', 'group_id']) {
        const value = url.searchParams.get(key);
        if (/^\d{8,25}$/.test(value || '')) { awemeID = value; break; }
      }
      if (!awemeID) {
        const match = url.pathname.match(/\/(?:video|note|share\/video|share\/note)\/(\d{8,25})(?:\/|$)/);
        awemeID = match && match[1] ? match[1] : '';
      }
    } catch (_) {}
    if (!awemeID) return { status: 'loading', ...probe() };
    let pathLooksLikeNote = false;
    try { pathLooksLikeNote = /\/(?:share\/)?note\//.test(new URL(href).pathname); } catch (_) {}

    // Canonical note pages moved their caption out of the legacy video-desc
    // nodes. The classes are hashed, but the exact /note/{id} route plus the
    // caption row immediately before “发布时间” gives us an identity-locked
    // structure. Keep the scan bounded because this panel also owns a related
    // feed below the current item.
    let dedicatedNoteMetadata = null;
    try {
      const url = new URL(href);
      const host = url.hostname.toLowerCase();
      const itemValues = ['modal_id', 'aweme_id', 'item_id', 'video_id', 'group_id']
        .flatMap((key) => url.searchParams.getAll(key));
      const exactRoute = (host === 'douyin.com' || host.endsWith('.douyin.com'))
        && url.pathname === `/note/${awemeID}`
        && itemValues.every((value) => value === awemeID);
      const detail = exactRoute && document.querySelector("[data-e2e='note-detail']");
      const timeCandidates = detail && detail.querySelectorAll('span,time');
      if (timeCandidates && timeCandidates.length <= 1000) {
        for (const node of timeCandidates) {
          const publishedText = normalize(node.textContent);
          if (!/^发布时间[:：]\s*\d/u.test(publishedText)) continue;
          const captionNode = node.parentElement && node.parentElement.previousElementSibling;
          const caption = normalize(captionNode && captionNode.textContent)
            .replace(/(?:…|\.{3})?\s*展开\s*$/u, '')
            .trim();
          if (caption.length < 2 || caption.length > 5000 || /发布时间[:：]/u.test(caption)) continue;
          const authorBlock = node.parentElement
            && node.parentElement.parentElement
            && node.parentElement.parentElement.parentElement
            && node.parentElement.parentElement.parentElement.previousElementSibling;
          const authorLinks = authorBlock ? authorBlock.querySelectorAll("a[href*='/user/']") : [];
          let noteAuthor = '';
          if (authorLinks.length <= 20) {
            for (const link of authorLinks) {
              const candidate = normalize(link.textContent);
              if (candidate) { noteAuthor = candidate; break; }
            }
          }
          dedicatedNoteMetadata = {
            caption,
            author: noteAuthor,
            publishedAt: publishedText.replace(/^发布时间[:：]\s*/u, '').trim()
          };
          break;
        }
      }
    } catch (_) {}

    const bodyText = normalize(document.body && document.body.innerText).slice(0, 20000);
    const titleNode = document.querySelector('h1');
    const ogTitle = document.querySelector("meta[property='og:title']");
    const cleanTitle = (value) => normalize(value)
      .replace(/\s*[-_|｜]\s*抖音\s*$/u, '')
      .replace(/\s+-\s+抖音.*$/u, '')
      .trim();
    const stripTrailingHashtags = (value) => {
      const stripped = normalize(value)
        .replace(/\s+#\s*$/u, '')
        .replace(/(?<![0-9A-Za-z])(?:\s*#[^\s#]+)+\s*$/u, '')
        .trim();
      return stripped || normalize(value);
    };
    const title = stripTrailingHashtags(cleanTitle(
      (dedicatedNoteMetadata && dedicatedNoteMetadata.caption)
      || (titleNode && titleNode.textContent)
      || (ogTitle && ogTitle.getAttribute('content'))
      || document.title
    ));

    // 风控拦截页正文常常是空的，只有 <title> 写着「验证码中间页」；只查正文会把这个
    // 标题当作品标题存进历史。标题命中即判定为验证页，不再往下解析。
    const verificationTitle = /^验证码中间页$|请完成安全验证/u.test(normalize(document.title));
    const verification = verificationTitle
      || /请完成安全验证|滑动验证|异常访问|验证码|登录后继续/.test(bodyText);
    if (verificationTitle) {
      return { status: 'verification', ...probe() };
    }
    const placeholderTitle = !title || title === '抖音';
    if (placeholderTitle && !pathLooksLikeNote) {
      return { status: verification ? 'verification' : 'loading', ...probe() };
    }

    const descriptionNode = document.querySelector(
      "[data-e2e='video-desc'],[data-e2e='browse-video-desc'],[data-e2e='video-desc-content'],[class*='video-info-detail']"
    );
    const ogDescription = document.querySelector("meta[property='og:description']");
    const description = normalize(
      (dedicatedNoteMetadata && dedicatedNoteMetadata.caption)
      || (descriptionNode && descriptionNode.textContent)
      || (ogDescription && ogDescription.getAttribute('content'))
      || ''
    ).replace(/(?:…|\.{3})?\s*展开$/u, '').trim();

    const cleanAuthor = (raw) => {
      let value = normalize(raw)
        .replace(/(?:官方|企业|个人|机构)?认证(?:徽章|信息|标识)?/gu, '')
        .replace(/已认证/gu, '')
        .trim();
      const carriesProfileCounters = /(?:粉丝|获赞)\s*[\d.,]+\s*[万千亿]?/u.test(value);
      if (carriesProfileCounters) {
        value = value.replace(/(?:已(?:关注)?|关注)\s*$/u, '').trim();
      }
      let previous = '';
      while (value && value !== previous) {
        previous = value;
        value = value
          .replace(/(?:粉丝|获赞|关注|作品|喜欢|朋友)\s*[\d.,]*\s*[万千亿]?\s*$/u, '')
          .trim();
      }
      return value;
    };
    let author = cleanAuthor(dedicatedNoteMetadata && dedicatedNoteMetadata.author);
    for (const selector of [
      "[data-e2e='feed-video-nickname']",
      "[data-e2e='video-author-info-nickname']",
      "[data-e2e='user-info']"
    ]) {
      const node = document.querySelector(selector);
      author = cleanAuthor(node && node.textContent);
      if (author) break;
    }
    if (!author) {
      const userLinks = Array.from(document.querySelectorAll("a[href*='/user/']"));
      const link = userLinks.find((candidate) => {
        const raw = String(candidate.getAttribute('href') || '');
        const text = cleanAuthor(candidate.textContent);
        return text && !/\/user\/self(?:[/?#]|$)/.test(raw);
      });
      author = cleanAuthor(link && link.textContent);
    }

    let publishedAt = normalize(dedicatedNoteMetadata && dedicatedNoteMetadata.publishedAt);
    const publishedNode = document.querySelector(
      "[data-e2e*='publish'],[data-e2e*='create-time'],[class*='publish-time'],[class*='create-time'],time[datetime]"
    );
    if (publishedNode) {
      publishedAt = normalize(
        publishedNode.getAttribute('datetime') || publishedNode.textContent
      );
    }
    if (!publishedAt) {
      const match = bodyText.match(/发布时间[:：]\s*([0-9]{4}[-/.年][^\s]{1,20}(?:\s+[0-9]{1,2}:[0-9]{2})?)/u);
      publishedAt = normalize(match && match[1]);
    }

    const viewWidth = window.innerWidth || 0;
    const viewHeight = window.innerHeight || 0;
    const videos = Array.from(document.querySelectorAll('video')).slice(0, 100);
    const identityAttributeNames = [
      'data-aweme-id', 'data-aweme_id', 'data-item-id', 'data-item_id',
      'data-video-id', 'data-video_id', 'data-modal-id', 'data-group-id'
    ];
    const addAwemeIDs = (raw, ids) => {
      if (!raw) return;
      const trimmed = String(raw).trim();
      if (/^\d{8,25}$/.test(trimmed)) ids.add(trimmed);
      for (const pattern of [
        /\/(?:video|note|share\/video|share\/note)\/(\d{8,25})(?:\/|$|[?#])/g,
        /[?&#](?:modal_id|aweme_id|item_id|video_id|group_id)=(\d{8,25})(?:[&#]|$)/g
      ]) {
        let match;
        while ((match = pattern.exec(trimmed)) !== null) {
          if (match[1]) ids.add(match[1]);
        }
      }
    };
    const boundedAwemeIDsForVideo = (video) => {
      let current = video;
      for (let depth = 0; current && depth < 12; depth += 1) {
        if (current === document.body || current === document.documentElement) break;
        const ids = new Set();
        for (const attr of identityAttributeNames) addAwemeIDs(current.getAttribute(attr), ids);
        addAwemeIDs(current.getAttribute('href'), ids);
        const matchingLink = current.querySelector(
          `a[href*='/video/${awemeID}'],a[href*='modal_id=${awemeID}'],a[href*='aweme_id=${awemeID}']`
        );
        addAwemeIDs(matchingLink && matchingLink.getAttribute('href'), ids);
        const identityLink = current.querySelector(
          "a[href*='/video/'],a[href*='modal_id='],a[href*='aweme_id=']"
        );
        addAwemeIDs(identityLink && identityLink.getAttribute('href'), ids);
        if (ids.size > 0) return Array.from(ids);
        current = current.parentElement;
      }
      return [];
    };
    const videoEntries = videos.map((video) => {
      const rect = video.getBoundingClientRect();
      const width = Math.max(0, Math.min(rect.right, viewWidth) - Math.max(rect.left, 0));
      const height = Math.max(0, Math.min(rect.bottom, viewHeight) - Math.max(rect.top, 0));
      return { video, area: width * height, boundIDs: boundedAwemeIDsForVideo(video) };
    });
    const identityMatches = videoEntries.filter(
      (entry) => entry.boundIDs.length > 0 && entry.boundIDs.every((id) => id === awemeID)
    );
    let detailContainerMatches = [];
    if (identityMatches.length === 0) {
      try {
        const parsedURL = new URL(href);
        const host = parsedURL.hostname.toLowerCase();
        const itemValues = ['modal_id', 'aweme_id', 'item_id', 'video_id', 'group_id']
          .flatMap((key) => parsedURL.searchParams.getAll(key));
        const canonicalDetailRoute = (host === 'douyin.com' || host.endsWith('.douyin.com'))
          && (parsedURL.pathname === `/video/${awemeID}` || parsedURL.pathname === `/video/${awemeID}/`)
          && itemValues.every((value) => value === awemeID);
        if (canonicalDetailRoute) {
          const detailNodes = Array.from(document.querySelectorAll("[data-e2e='video-detail']"));
          const detailContainer = detailNodes.length === 1 ? detailNodes[0] : null;
          if (detailContainer) {
            const containerIDs = new Set();
            for (const attr of identityAttributeNames) addAwemeIDs(detailContainer.getAttribute(attr), containerIDs);
            addAwemeIDs(detailContainer.getAttribute('href'), containerIDs);
            const containerConflict = Array.from(containerIDs).some((id) => id !== awemeID);
            if (!containerConflict) {
              const inDetail = videoEntries.filter((entry) => detailContainer.contains(entry.video));
              const detailConflict = inDetail.some((entry) => entry.boundIDs.some((id) => id !== awemeID));
              if (inDetail.length === 1 && !detailConflict) {
                detailContainerMatches = inDetail;
              }
            }
          }
        }
      } catch (_) {}
    }
    const verifiedPool = identityMatches.length > 0
      ? identityMatches
      : detailContainerMatches.length === 1
        ? detailContainerMatches
        : [];
    let selectedVideo = null;
    let videoIdentityVerified = false;
    if (verifiedPool.length > 0) {
      let bestArea = -1;
      for (const entry of verifiedPool) {
        if (entry.area > bestArea) { bestArea = entry.area; selectedVideo = entry.video; }
      }
      videoIdentityVerified = selectedVideo !== null;
    }
    let videoURL = '';
    let coverURL = '';
    let durationSeconds = null;
    if (selectedVideo) {
      // Initializing the dedicated player muted lets WebKit request its source
      // without ever producing hidden audio.
      try {
        selectedVideo.muted = true;
        selectedVideo.defaultMuted = true;
        selectedVideo.volume = 0;
        selectedVideo.setAttribute('muted', '');
        const playback = selectedVideo.play();
        if (playback && typeof playback.catch === 'function') playback.catch(() => {});
      } catch (_) {}
      const sourceNode = selectedVideo.querySelector('source');
      const source = normalize(
        selectedVideo.currentSrc
        || selectedVideo.src
        || selectedVideo.getAttribute('src')
        || (sourceNode && sourceNode.getAttribute('src'))
      );
      try {
        const parsed = new URL(source, href);
        const host = parsed.hostname.toLowerCase();
        const path = parsed.pathname.toLowerCase();
        const hrefLower = parsed.href.toLowerCase();
        const isImage = host === 'douyinpic.com' || host.endsWith('.douyinpic.com')
          || /\.(?:jpg|jpeg|png|webp|gif|bmp|heic)(?:$|[?&#])/i.test(parsed.href);
        const isItemPage = /\/(?:video|note)\/\d{8,25}(?:\/|$)/.test(path);
        const isHLS = hrefLower.includes('.m3u8');
        if (parsed.protocol === 'https:' && !isImage && !isItemPage && !isHLS) {
          videoURL = parsed.href;
        }
      } catch (_) {}
      const poster = normalize(selectedVideo.poster);
      // Empty poster must not be resolved against `href`: `new URL('', href)` is
      // the current /video/{id} page, which then looks like a real cover.
      if (poster) {
        try {
          const parsedCover = new URL(poster, href);
          const page = new URL(href);
          const looksLikeItemPage = /\/(?:video|note)\/\d{8,25}(?:\/|$)/.test(parsedCover.pathname);
          if (parsedCover.protocol === 'https:'
              && parsedCover.href !== page.href
              && !looksLikeItemPage) {
            coverURL = parsedCover.href;
          }
        } catch (_) {}
      }
      const duration = Number(selectedVideo.duration);
      if (Number.isFinite(duration) && duration > 0) durationSeconds = duration;
    }

    // The visible player sometimes switches to blob/MSE. The current aweme's
    // rendered state still contains its signed HTTPS source, so return only a
    // bounded window around this exact id for Swift-side validation.
    let stateSnippet = '';
    const boundedSnippet = (raw) => {
      const value = String(raw || '');
      const hit = value.indexOf(awemeID);
      if (hit < 0) return '';
      const whole = value.length <= 900000;
      const lower = whole ? 0 : Math.max(0, hit - 450000);
      const upper = whole ? value.length : Math.min(value.length, hit + awemeID.length + 450000);
      const snippet = value.slice(lower, upper);
      return /play_addr|playAddr|playApi|url_list|urlList|aweme_images|image_post|tplv-dy-aweme-images/.test(snippet) ? snippet : '';
    };
    for (const candidate of [
      window.__linkdigestCapturedAwemeState,
      window._ROUTER_DATA,
      window._SSR_HYDRATED_DATA,
      window.__INITIAL_STATE__,
      window.__NEXT_DATA__,
      window.__SSR_DATA__
    ]) {
      if (!candidate || stateSnippet) continue;
      try { stateSnippet = boundedSnippet(typeof candidate === 'string' ? candidate : JSON.stringify(candidate)); } catch (_) {}
    }
    if (!stateSnippet) {
      for (const script of Array.from(document.scripts).slice(0, 200)) {
        stateSnippet = boundedSnippet(script.textContent);
        if (stateSnippet) break;
      }
    }

    const imageURLs = [];
    const galleryURL = (raw) => {
      const trimmed = String(raw || '').trim();
      if (!trimmed || trimmed.length > 2048) return '';
      try {
        const parsed = new URL(trimmed, href);
        if (parsed.protocol !== 'https:') return '';
        const host = parsed.hostname.toLowerCase();
        if (host !== 'douyinpic.com' && !host.endsWith('.douyinpic.com')) return '';
        const isGalleryImage = parsed.searchParams.get('biz_tag') === 'aweme_images'
          || /tplv-dy-aweme-images/.test(parsed.pathname);
        return isGalleryImage ? parsed.href : '';
      } catch (_) {
        return '';
      }
    };
    const maximumGallery = 35;
    const add = (raw) => {
      if (imageURLs.length >= maximumGallery) return;
      const url = galleryURL(raw);
      if (url && !imageURLs.includes(url)) imageURLs.push(url);
    };
    const nodes = document.querySelectorAll('img');
    if (nodes.length <= 1000) {
      for (const node of nodes) {
        if (imageURLs.length >= maximumGallery) break;
        add(node.getAttribute('src'));
        add(node.getAttribute('data-src'));
        add(node.getAttribute('data-original'));
        add(node.currentSrc);
        const srcset = node.getAttribute('srcset') || node.getAttribute('data-srcset');
        if (srcset) add(srcset.split(',')[0] && srcset.split(',')[0].trim().split(/\s+/)[0]);
      }
    }
    const styled = document.querySelectorAll('[style*="douyinpic.com"]');
    if (styled.length <= 200) {
      for (const node of styled) {
        if (imageURLs.length >= maximumGallery) break;
        const background = String(node.getAttribute('style') || '');
        const match = background.match(/url\((['"]?)(https:[^'")]+)\1\)/);
        if (match) add(match[2]);
      }
    }
    if (placeholderTitle && imageURLs.length === 0) {
      return { status: verification ? 'verification' : 'loading', ...probe() };
    }
    const resolvedTitle = placeholderTitle ? (imageURLs.length > 0 ? '抖音图文' : title) : title;
    const isImagePost = imageURLs.length > 0;
    const canonicalKind = (pathLooksLikeNote || isImagePost) ? 'note' : 'video';

    const stats = {};
    const statText = (raw) => {
      const match = String(raw || '').trim().match(/\d+(?:\.\d+)?\s*[万亿wWkK]?/);
      if (!match) return '';
      const candidate = match[0];
      if (!/^\d+(?:\.\d+)?\s*[万亿wWkK]?$/.test(candidate)) return '';
      return candidate.replace(/\s+/g, '');
    };
    const readStat = (selectors, ariaKeyword) => {
      for (const selector of selectors) {
        const node = document.querySelector(selector);
        const value = statText(node && node.textContent);
        if (value) return value;
      }
      const labeled = document.querySelectorAll('[aria-label]');
      if (labeled.length > 200) return '';
      for (const node of labeled) {
        const label = String(node.getAttribute('aria-label') || '');
        if (!ariaKeyword.test(label)) continue;
        const value = statText(label);
        if (value) return value;
      }
      return '';
    };
    const likes = readStat(
      ["[data-e2e='video-player-digg']", "[data-e2e='like-count']", "[data-e2e='digg-count']", "[data-e2e='video-like-count']", "[data-e2e='feed-video-like-count']", "[data-e2e='feed-video-digg-count']", "[data-e2e='browse-video-like-count']"],
      /点赞/
    );
    const comments = readStat(
      ["[data-e2e='video-player-comment']", "[data-e2e='feed-comment-icon']", "[data-e2e='comment-count']", "[data-e2e='video-comment-count']", "[data-e2e='feed-video-comment-count']", "[data-e2e='browse-video-comment-count']"],
      /评论/
    );
    const shares = readStat(
      ["[data-e2e='video-player-share']", "[data-e2e='share-count']", "[data-e2e='video-share-count']", "[data-e2e='feed-video-share-count']", "[data-e2e='browse-video-share-count']"],
      /分享/
    );
    const collects = readStat(
      ["[data-e2e='video-player-collect']", "[data-e2e='collect-count']", "[data-e2e='favorite-count']", "[data-e2e='video-collect-count']", "[data-e2e='video-favorite-count']", "[data-e2e='feed-video-collect-count']", "[data-e2e='feed-video-favorite-count']", "[data-e2e='browse-video-collect-count']", "[data-e2e='browse-video-favorite-count']"],
      /收藏/
    );
    if (likes) stats.likes = likes;
    if (comments) stats.comments = comments;
    if (shares) stats.shares = shares;
    if (collects) stats.collects = collects;

    return {
      status: 'ready',
      awemeID,
      canonicalURL: `https://www.douyin.com/${canonicalKind}/${awemeID}`,
      title: resolvedTitle,
      description,
      author,
      publishedAt,
      videoURL: isImagePost ? '' : videoURL,
      videoIdentityVerified: isImagePost ? false : videoIdentityVerified,
      coverURL,
      imageURLs,
      stateSnippet: isImagePost ? '' : stateSnippet,
      ...(Object.keys(stats).length ? { stats } : {}),
      ...(durationSeconds && !isImagePost ? { durationSeconds } : {}),
      videoElementCount: videos.length
    };
  })()
  """#

  private let initialURL: URL
  private let now: @Sendable () -> Date
  private var webView: WKWebView?
  private var continuation: CheckedContinuation<CapturedDocument, Error>?
  private var timeoutTask: Task<Void, Never>?
  private var pollingTask: Task<Void, Never>?
  private var generation: UInt64 = 0
  private var latestReadyPage: DouyinRenderedPage?
  private var isFinished = false
  private var startedAt: Date?
  private var navigationCount = 0
  private var pollCount = 0
  private var verificationSeen = false
  private var lastProbe: PageProbe?
  /// 主框被跳到别的站点时记下它，诊断里才有「跳到哪」而不是只有「失败」。
  private var blockedHost: String?

  /// 截止时用得上的最后状态。只放「卡在哪」的事实：host、路径形状、标题是否为空。
  private struct PageProbe {
    let host: String
    let pathShape: String
    let titleEmpty: Bool?
    let status: String
  }

  init(
    initialURL: URL,
    dataStore: WKWebsiteDataStore,
    userAgent: String,
    now: @escaping @Sendable () -> Date
  ) {
    self.initialURL = initialURL
    self.now = now
    let configuration = WKWebViewConfiguration()
    // 图文和视频共用设置里的抖音登录分区。隔离成 nonPersistent 等于把已登录
    // 会话丢掉，桌面 `/note/` 只会剩下空 SPA，最后被误报成「请用扩展」。
    configuration.websiteDataStore = dataStore
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.mediaTypesRequiringUserActionForPlayback = []
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: Self.currentAwemeResponseJavaScript,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
      )
    )
    let view = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
      configuration: configuration
    )
    view.customUserAgent = userAgent
    webView = view
    super.init()
    view.navigationDelegate = self
    view.uiDelegate = self
  }

  func run() async throws -> CapturedDocument {
    try await withCheckedThrowingContinuation { continuation in
      guard !Task.isCancelled, let webView else {
        continuation.resume(throwing: ManualLinkError.cancelled)
        return
      }
      self.continuation = continuation
      startedAt = now()
      timeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: self?.captureTimeout ?? DouyinCaptureRetryPolicy.noteTimeout)
        guard let self, !Task.isCancelled else { return }
        self.finishAtDeadline()
      }
      var request = URLRequest(
        url: DouyinURL.renderedCaptureURL(from: initialURL),
        cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: 30
      )
      request.httpShouldHandleCookies = true
      webView.load(request)
    }
  }

  private var captureTimeout: Duration {
    DouyinCaptureRetryPolicy.timeout(for: initialURL)
  }

  func cancel() {
    finish(.failure(ManualLinkError.cancelled))
  }

  private func beginPolling(generation token: UInt64) {
    guard pollingTask == nil, !isFinished else { return }
    pollingTask = Task { @MainActor [weak self] in
      await self?.poll(generation: token)
    }
  }

  private func poll(generation token: UInt64) async {
    do {
      let captured = try await DouyinCaptureWait.waitForPlayableMedia(
        pollInterval: Self.pollInterval,
        isCancelled: { [weak self] in
          guard let self else { return true }
          return Task.isCancelled || self.isFinished || token != self.generation
        },
        sleep: { try await Task.sleep(for: $0) },
        poll: { [weak self] in
          guard let self else { return .notReady }
          return try await self.pollOnce()
        }
      )
      guard let captured, token == generation, !isFinished else { return }
      finish(.success(try makeDocument(from: captured)))
    } catch let error as ManualLinkError {
      guard token == generation, !isFinished else { return }
      finish(.failure(error))
    } catch is CancellationError {
      return
    } catch {
      guard token == generation, !isFinished else { return }
      finish(.failure(ManualLinkError.invalidPageResult))
    }
  }

  /// 单次读取渲染页。返回 `.ready` 时同步记下 `latestReadyPage`，
  /// 供截止时间到达后保留标题与作者。
  private func pollOnce() async throws -> DouyinCaptureWait.PollOutcome {
    guard let webView, let currentURL = webView.url else {
      throw ManualLinkError.invalidPageResult
    }
    if DouyinWebCapturePolicy.isSessionNavigationURL(currentURL) {
      return .notReady
    }
    try DouyinWebCapturePolicy.validateNavigationURL(currentURL)
    guard let raw = try await webView.evaluateJavaScript(Self.extractionJavaScript),
          let dictionary = raw as? [String: Any],
          let status = dictionary["status"] as? String
    else { throw ManualLinkError.invalidPageResult }

    pollCount += 1
    lastProbe = PageProbe(
      host: dictionary["pageHost"] as? String ?? AppLog.host(currentURL),
      pathShape: dictionary["pagePathShape"] as? String ?? Self.pathShape(currentURL),
      titleEmpty: dictionary["titleEmpty"] as? Bool,
      status: status
    )
    if status == "verification" {
      verificationSeen = true
      throw ManualLinkError.verificationRequired
    }
    guard status == "ready" else { return .notReady }

    var page = try DouyinWebCapturePolicy.validateJavaScriptResult(dictionary)
    let stateSnippet = dictionary["stateSnippet"] as? String
    let videoIdentityVerified = dictionary["videoIdentityVerified"] as? Bool ?? false
    if let stateSnippet, !stateSnippet.isEmpty,
       let parsed = DouyinPageParser.parseStatistics(stateSnippet, awemeID: page.awemeID) {
      page = DouyinRenderedPage(
        awemeID: page.awemeID,
        canonicalURL: page.canonicalURL,
        title: page.title,
        description: page.description,
        author: page.author,
        publishedAt: page.publishedAt,
        videoURL: page.videoURL,
        coverURL: page.coverURL,
        durationSeconds: page.durationSeconds,
        imageURLs: page.imageURLs,
        likes: parsed.likes ?? page.likes,
        comments: parsed.comments ?? page.comments,
        shares: parsed.shares ?? page.shares,
        collects: parsed.collects ?? page.collects
      )
    }
    page = DouyinWKWebViewCaptureService.reconcileRenderedMedia(
      page: page,
      stateSnippet: stateSnippet,
      videoIdentityVerified: videoIdentityVerified
    )
    if DouyinWebCapturePolicy.renderedCoverURL(page.coverURL, canonicalURL: page.canonicalURL) == nil,
       let stateSnippet, !stateSnippet.isEmpty,
       let cover = DouyinPageParser.parseAnchoredCoverURL(stateSnippet, pageURL: page.canonicalURL) {
      page = DouyinRenderedPage(
        awemeID: page.awemeID,
        canonicalURL: page.canonicalURL,
        title: page.title,
        description: page.description,
        author: page.author,
        publishedAt: page.publishedAt,
        videoURL: page.videoURL,
        coverURL: cover,
        durationSeconds: page.durationSeconds,
        imageURLs: page.imageURLs,
        likes: page.likes,
        comments: page.comments,
        shares: page.shares,
        collects: page.collects
      )
    }
    latestReadyPage = page
    // `/note/` 在首轮渲染时可能先挂一个用于轮播控制的 video 元素，正片图稍后才
    // 进入 DOM。不能因为这个占位播放器已有 URL 就提前把图文当视频保存，否则
    // 移动端分享短链会只留下配文、丢掉全部图片。继续轮询到图集出现；截止时仍无图
    // 则沿用下面的明确降级，不写入半成品。
    if DouyinURL.isNotePath(page.canonicalURL), page.imageURLs.isEmpty {
      return .notReady
    }
    return .ready(page)
  }

  private func finishAtDeadline() {
    guard !isFinished else { return }
    recordDeadlineDiagnostic()
    guard let page = latestReadyPage else {
      // 整段时限里都没渲染出可保存内容：这是「页面没加载出来」，不是「要开扩展」。
      // 报成 extensionCaptureRequired 既误导用户，也让自动化停在这里不再重试。
      finish(.failure(ManualLinkError.timedOut))
      return
    }
    do {
      // 图文帖如果截止时还没有正片图，不要把「只有标题」的壳存进去。
      // 视频帖仍保留标题作者，播放刷新会说明没有可播源。
      if DouyinURL.isNotePath(page.canonicalURL), page.imageURLs.isEmpty {
        finish(.failure(ManualLinkError.extensionCaptureRequired))
        return
      }
      finish(.success(try makeDocument(from: page)))
    } catch let error as ManualLinkError {
      finish(.failure(error))
    } catch {
      finish(.failure(ManualLinkError.invalidPageResult))
    }
  }

  /// 截止时的一条本地诊断（只进 os_log / 诊断导出）：
  /// 页面停在哪、标题是不是空的、有没有出现验证页、花了多久。
  /// 不写正文、查询串、cookie；路径里的长数字换成 `{id}`。
  private func recordDeadlineDiagnostic() {
    let elapsed = startedAt.map { now().timeIntervalSince($0) } ?? 0
    let titleEmpty: String
    switch lastProbe?.titleEmpty {
    case .some(true): titleEmpty = "yes"
    case .some(false): titleEmpty = "no"
    case .none: titleEmpty = "unknown"
    }
    var fields = [
      "kind": DouyinURL.isNotePath(initialURL) ? "note" : "video",
      "elapsed_s": String(format: "%.1f", elapsed),
      "timeout_s": String(DouyinCaptureRetryPolicy.timeout(for: initialURL).components.seconds),
      "polls": String(pollCount),
      "navigations": String(navigationCount),
      "verification": verificationSeen ? "yes" : "no",
      "ready_page": latestReadyPage == nil ? "no" : "yes",
      "last_status": lastProbe?.status ?? "none",
      "last_host": AppLog.host(lastProbe?.host ?? webView?.url?.host),
      "last_path": lastProbe?.pathShape ?? webView.map { Self.pathShape($0.url) } ?? "none",
      "title_empty": titleEmpty,
    ]
    if let blockedHost { fields["blocked_host"] = AppLog.host(blockedHost) }
    AppLog.notice(.capture, "douyin_capture_deadline", fields)
  }

  /// 路径形状：保留路由，长数字换成 `{id}`，作品编号不进日志。
  private static func pathShape(_ url: URL?) -> String {
    guard let url, !url.path.isEmpty else { return "none" }
    return url.path.replacingOccurrences(
      of: #"[0-9]{4,}"#,
      with: "{id}",
      options: .regularExpression
    )
  }

  private func makeDocument(from page: DouyinRenderedPage) throws -> CapturedDocument {
    let isImagePost = !page.imageURLs.isEmpty
    let text = DouyinWebCapturePolicy.renderedDocumentMarkdown(from: page)
    let timestamp = ISO8601DateFormatter().string(from: now())
    let media = (!isImagePost ? page.videoURL : nil).map {
      CaptureMedia(
        platform: "douyin",
        videoURL: $0.absoluteString,
        coverURL: page.coverURL?.absoluteString,
        durationSeconds: page.durationSeconds,
        author: page.author
      )
    }
    let document = CapturedDocument(
      createdAt: timestamp,
      idempotencyKey: "manual-douyin-rendered:\(UUID().uuidString.lowercased())",
      origin: .manualLink,
      url: page.canonicalURL.absoluteString,
      title: page.title,
      platform: "douyin",
      method: "douyin_rendered_webkit",
      text: text,
      completeness: "best_effort",
      capturedAt: timestamp,
      sourceLabel: isImagePost ? "手动链接（抖音图文）" : "手动链接（抖音渲染页面）",
      media: media
    )
    do {
      try CapturedDocumentValidator.validate(document)
    } catch let error as CapturedDocumentValidationError {
      switch error {
      case .emptyContent: throw ManualLinkError.emptyContent
      case .contentTooLarge: throw ManualLinkError.responseTooLarge
      case .invalidURL, .countMismatch, .invalidTimestamp:
        throw ManualLinkError.invalidPageResult
      }
    }
    return document
  }

  private func finish(_ result: Result<CapturedDocument, Error>) {
    guard !isFinished else { return }
    isFinished = true
    timeoutTask?.cancel()
    timeoutTask = nil
    pollingTask?.cancel()
    pollingTask = nil
    if let webView {
      webView.stopLoading()
      webView.navigationDelegate = nil
      webView.uiDelegate = nil
    }
    webView = nil
    let continuation = continuation
    self.continuation = nil
    continuation?.resume(with: result)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    guard !isFinished else { return }
    navigationCount += 1
    generation &+= 1
    latestReadyPage = nil
    pollingTask?.cancel()
    pollingTask = nil
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !isFinished else { return }
    beginPolling(generation: generation)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    finish(.failure(ManualLinkError.network))
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    finish(.failure(ManualLinkError.network))
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
  ) {
    let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
    switch DouyinWebCapturePolicy.navigationDecision(
      url: navigationAction.request.url,
      isMainFrame: isMainFrame
    ) {
    case .allow where navigationAction.targetFrame != nil:
      decisionHandler(.allow)
    case .allow, .blockSilently:
      decisionHandler(.cancel)
    case .failCapture:
      decisionHandler(.cancel)
      finishAtBlockedNavigation(navigationAction.request.url)
    }
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
  ) {
    switch DouyinWebCapturePolicy.navigationDecision(
      url: navigationResponse.response.url,
      isMainFrame: navigationResponse.isForMainFrame
    ) {
    case .allow:
      decisionHandler(.allow)
    case .blockSilently:
      decisionHandler(.cancel)
    case .failCapture:
      decisionHandler(.cancel)
      finishAtBlockedNavigation(navigationResponse.response.url)
    }
  }

  /// 主框被拦下时收尾：记下跳去的网站，并按「跳到别的站」还是「页面没认出来」给准确错误。
  private func finishAtBlockedNavigation(_ url: URL?) {
    guard !isFinished else { return }
    blockedHost = url?.host
    AppLog.notice(.capture, "douyin_capture_blocked", [
      "host": AppLog.host(url?.host),
      "path": Self.pathShape(url),
    ])
    finish(.failure(DouyinWebCapturePolicy.navigationFailure(url: url)))
  }

  func webView(
    _ webView: WKWebView,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @MainActor @Sendable (
      URLSession.AuthChallengeDisposition,
      URLCredential?
    ) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
      completionHandler(.performDefaultHandling, nil)
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
    }
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    nil
  }
}
