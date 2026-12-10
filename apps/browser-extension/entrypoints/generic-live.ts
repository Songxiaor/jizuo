import { inspectGenericPageMedia } from "../src/content/generic-media";

/**
 * 注入普通网页主世界，探测页面已加载的公开媒体流（HLS/FLV/MP4）与 WebRTC 状态。
 * 复用 `performance.getEntriesByType("resource")` 与 DOM/ShadowDOM `<video>` 扫描，
 * 不发任何网络请求、不读 Cookie、不改写页面状态。
 */
export default defineUnlistedScript(() => {
  const resourceURLs: string[] = [];
  const videoSources: string[] = [];
  let hasVideoElement = false;
  let hasWebRTC = false;

  const collectFromDocument = (doc: Document): void => {
    const win = doc.defaultView;
    try {
      const entries = win?.performance?.getEntriesByType?.("resource") ?? [];
      for (const entry of entries) {
        const name = typeof entry?.name === "string" ? entry.name : "";
        if (/\.(?:m3u8|flv|mp4|mov|m4v)(?:[?#]|$)/iu.test(name)) {
          resourceURLs.push(name);
        }
      }
    } catch {
      // ignore cross-origin or restricted performance API
    }

    const visitRoot = (root: Document | ShadowRoot): void => {
      const videos = root.querySelectorAll("video");
      for (const node of videos) {
        const video = node as HTMLVideoElement;
        hasVideoElement = true;
        const src = video.currentSrc || video.src || video.getAttribute("src") || "";
        if (src) videoSources.push(src);
        for (const source of video.querySelectorAll("source")) {
          const s = source.getAttribute("src") || "";
          if (s) videoSources.push(s);
        }
        // WebRTC（如腾讯云 TCPlayer 快直播 / TRTC）把 MediaStream 挂在 srcObject 上，src 为空。
        try {
          if (video.srcObject != null) hasWebRTC = true;
        } catch {
          // ignore
        }
      }

      // 穿透 open shadowRoot（部分 uni-app / WebComponent 播放器会把 <video> 封装在 shadow DOM 里）。
      const all = root.querySelectorAll("*");
      for (const el of all) {
        if (el.shadowRoot) {
          visitRoot(el.shadowRoot);
        }
      }
    };

    visitRoot(doc);

    // 同源 iframe 兜底。
    for (const iframe of doc.querySelectorAll("iframe")) {
      try {
        const child = iframe.contentDocument;
        if (child && child !== doc) collectFromDocument(child);
      } catch {
        // 跨域 iframe 自动跳过
      }
    }
  };

  collectFromDocument(document);

  return inspectGenericPageMedia({
    pageURL: location.href,
    title: document.title,
    resourceURLs,
    videoSources,
    hasVideoElement,
    hasWebRTC,
  });
});
