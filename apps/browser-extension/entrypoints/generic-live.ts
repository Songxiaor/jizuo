import { extractStreamURLsFromObjects, inspectGenericPageMedia } from "../src/content/generic-media";

/**
 * 注入普通网页主世界，探测页面已加载的公开媒体流（HLS/FLV/MP4）与 WebRTC 状态。
 *
 * 三层只读探测（不发任何网络请求、不读 Cookie、不改写页面状态）：
 * 1. `performance.getEntriesByType("resource")` 已拉取过的流资源；
 * 2. DOM / Shadow DOM / 同源 iframe 内的 `<video>` 与 `<source>` 属性及 `srcObject`；
 * 3. 当前页面已初始化的播放器实例（Video.js / TCPlayer 等）与组件状态里已下发的备用 HLS/FLV 线路
 *    （用于当前播放 WebRTC 且页面未露出「线路切换」按钮时的自动取流）。
 */
export default defineUnlistedScript(() => {
  const resourceURLs: string[] = [];
  const videoSources: string[] = [];
  const runtimeRoots: unknown[] = [];
  let hasVideoElement = false;
  let hasWebRTC = false;

  const pushVueChain = (el: Element): void => {
    const anyEl = el as unknown as Record<string, unknown>;
    if (anyEl.player && typeof anyEl.player === "object") {
      runtimeRoots.push(anyEl.player);
    }
    // Vue 2（常见于 uni-app H5）：沿 $parent 向上收 6 层组件实例（含 $data / details / player）。
    let vm = anyEl.__vue__ as Record<string, unknown> | undefined;
    for (let hop = 0; vm && typeof vm === "object" && hop < 6; hop += 1) {
      runtimeRoots.push(vm);
      try {
        if (vm.$data && typeof vm.$data === "object") runtimeRoots.push(vm.$data);
        if (vm.details && typeof vm.details === "object") runtimeRoots.push(vm.details);
        if (vm.player && typeof vm.player === "object") runtimeRoots.push(vm.player);
        vm = vm.$parent as Record<string, unknown> | undefined;
      } catch {
        break;
      }
    }
    // Vue 3：沿 __vueParentComponent 向上收 6 层。
    let comp = anyEl.__vueParentComponent as Record<string, unknown> | undefined;
    for (let hop = 0; comp && typeof comp === "object" && hop < 6; hop += 1) {
      try {
        if (comp.setupState && typeof comp.setupState === "object") runtimeRoots.push(comp.setupState);
        if (comp.data && typeof comp.data === "object") runtimeRoots.push(comp.data);
        if (comp.props && typeof comp.props === "object") runtimeRoots.push(comp.props);
        if (comp.proxy && typeof comp.proxy === "object") runtimeRoots.push(comp.proxy);
        comp = comp.parent as Record<string, unknown> | undefined;
      } catch {
        break;
      }
    }
  };

  const collectFromDocument = (doc: Document): void => {
    const win = doc.defaultView as (Window & Record<string, unknown>) | null;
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

    // Video.js / 腾讯云 TCPlayer 全局播放器注册表。
    try {
      const vjs = win?.videojs as
        | { getAllPlayers?: () => unknown[]; players?: Record<string, unknown> }
        | undefined;
      if (typeof vjs?.getAllPlayers === "function") {
        for (const p of vjs.getAllPlayers() ?? []) runtimeRoots.push(p);
      }
      if (vjs?.players && typeof vjs.players === "object") {
        for (const p of Object.values(vjs.players)) runtimeRoots.push(p);
      }
    } catch {
      // ignore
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
        try {
          if (video.srcObject != null) hasWebRTC = true;
        } catch {
          // ignore
        }
        // 从 <video> 向上爬祖先容器，采集挂在容器上的 player / Vue 组件实例。
        let cursor: Element | null = video;
        for (let depth = 0; cursor && depth < 12; depth += 1) {
          pushVueChain(cursor);
          cursor = cursor.parentElement;
        }
      }

      // 常见播放器容器和 uni-app 根页面容器兜底。
      for (const selector of ["#player-container-id", "[id*='player']", "uni-page", "#app"]) {
        try {
          for (const el of root.querySelectorAll(selector)) {
            pushVueChain(el);
          }
        } catch {
          // ignore
        }
      }

      const all = root.querySelectorAll("*");
      for (const el of all) {
        if (el.shadowRoot) {
          visitRoot(el.shadowRoot);
        }
      }
    };

    visitRoot(doc);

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

  // 把从播放器配置 / Vue 状态里读到的备用流并入候选列表（放前面，若用户实际切过线路，
  // performance resource 里的最新请求仍会在倒序去重时优先排在最前）。
  const runtimeURLs = extractStreamURLsFromObjects(runtimeRoots);
  const combinedResources = [...runtimeURLs, ...resourceURLs];

  return inspectGenericPageMedia({
    pageURL: location.href,
    title: document.title,
    resourceURLs: combinedResources,
    videoSources,
    hasVideoElement,
    hasWebRTC,
  });
});
