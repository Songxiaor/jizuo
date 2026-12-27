/**
 * X (Twitter) single-tweet video stream reader for MAIN world injection.
 *
 * X renders `<video>` via MSE (`src="blob:..."`), so isolated-world DOM detection
 * only sees `blob_or_mse`. However, X's React web client already holds the tweet's
 * `video_info.variants` (`https://video.twimg.com/...mp4`) in memory — either in
 * the Redux store attached to `#react-root` or on the React Fiber tree of the
 * tweet `<article>` / `<video>`. Reading that already-hydrated data directly
 * upgrades the capture to `directFile` with zero network requests and zero cookies,
 * eliminating both the "只能在原网页看" flash and anonymous API rate-limit risk.
 */

export type XVideoStream = {
  url: string;
  backupURLs: string[];
  posterURL?: string;
  durationSeconds?: number;
};

/** Extract the numeric tweet id from an `x.com` / `twitter.com` status URL. */
export function xStatusTweetID(rawURL: string): string | undefined {
  try {
    const url = new URL(rawURL);
    if (url.protocol !== "https:") return undefined;
    const host = url.hostname.toLowerCase();
    const isXHost =
      host === "x.com" || host.endsWith(".x.com")
      || host === "twitter.com" || host.endsWith(".twitter.com");
    if (!isXHost) return undefined;
    const match = url.pathname.match(/\/status(?:es)?\/(\d{1,25})(?:\/|$)/u);
    return match ? match[1] : undefined;
  } catch {
    return undefined;
  }
}

export function xCanonicalStatusURL(rawURL: string): string {
  const id = xStatusTweetID(rawURL);
  if (!id) return rawURL;
  try {
    const url = new URL(rawURL);
    const match = url.pathname.match(/^\/([A-Za-z0-9_]{1,15})\/status(?:es)?\/(\d{1,25})(?:\/|$)/u);
    if (match && match[1] && match[1].toLowerCase() !== "i") {
      return `https://x.com/${match[1]}/status/${id}`;
    }
  } catch { /* fall back */ }
  return `https://x.com/i/status/${id}`;
}

/**
 * Self-contained MAIN-world reader for `browser.scripting.executeScript`.
 * Reads only already-hydrated in-page state bound to `tweetID` (exact tweet ID
 * or matching `<video poster>` media ID). Never makes network requests or reads
 * cookies.
 */
export function readXVideoStreamInMainWorld(tweetID: string): XVideoStream | null {
  try {
    if (typeof tweetID !== "string" || !/^\d{1,25}$/u.test(tweetID)) return null;

    const allowedVideoURL = (raw: unknown): string => {
      if (typeof raw !== "string") return "";
      const trimmed = raw.trim();
      if (!trimmed || trimmed.length > 4096) return "";
      try {
        const url = new URL(trimmed);
        if (url.protocol !== "https:") return "";
        if (url.username || url.password) return "";
        if (url.port && url.port !== "443") return "";
        const host = url.hostname.toLowerCase();
        if (host !== "video.twimg.com" && !host.endsWith(".video.twimg.com")) return "";
        return url.href;
      } catch {
        return "";
      }
    };

    const allowedPosterURL = (raw: unknown): string | undefined => {
      if (typeof raw !== "string") return undefined;
      const trimmed = raw.trim();
      if (!trimmed || trimmed.length > 4096) return undefined;
      try {
        const url = new URL(trimmed);
        if (url.protocol !== "https:") return undefined;
        if (url.username || url.password) return undefined;
        if (url.port && url.port !== "443") return undefined;
        const host = url.hostname.toLowerCase();
        if (host !== "pbs.twimg.com" && !host.endsWith(".pbs.twimg.com")) return undefined;
        return url.href;
      } catch {
        return undefined;
      }
    };

    const extractMediaIDFromPoster = (raw: unknown): string | undefined => {
      if (typeof raw !== "string") return undefined;
      const match = raw.match(/\/(?:amplify_video_thumb|ext_tw_video_thumb|tweet_video_thumb)\/(\d{6,25})\//u);
      return match ? match[1] : undefined;
    };

    const urlMatchesMediaID = (rawURL: string, mediaID: string): boolean =>
      rawURL.includes(`/${mediaID}/`);

    const parseDurationSeconds = (rawMillis: unknown): number | undefined => {
      const value = typeof rawMillis === "number"
        ? rawMillis
        : typeof rawMillis === "string" && /^\d+(?:\.\d+)?$/u.test(rawMillis.trim())
          ? Number(rawMillis.trim())
          : NaN;
      if (!Number.isFinite(value) || value <= 0) return undefined;
      const seconds = value / 1_000;
      return seconds > 0 && seconds <= 86_400 ? seconds : undefined;
    };

    const buildFromVariants = (
      variants: unknown,
      posterRaw: unknown,
      durationMillis: unknown,
      requiredMediaIDs?: Set<string>,
    ): XVideoStream | null => {
      if (!Array.isArray(variants) || variants.length === 0) return null;
      const candidates: Array<{ bitrate: number; order: number; url: string }> = [];
      let order = 0;
      for (const item of variants.slice(0, 32)) {
        if (!item || typeof item !== "object") continue;
        const variant = item as Record<string, unknown>;
        const contentType = typeof variant.content_type === "string"
          ? variant.content_type.toLowerCase()
          : typeof variant.contentType === "string"
            ? variant.contentType.toLowerCase()
            : "";
        const url = allowedVideoURL(variant.url ?? variant.src);
        if (!url) continue;
        const isMP4 = contentType === "video/mp4"
          || (!contentType && /\.mp4(?:[?#]|$)/iu.test(url));
        if (!isMP4) continue;
        if (requiredMediaIDs && requiredMediaIDs.size > 0) {
          let matched = false;
          for (const id of requiredMediaIDs) {
            if (urlMatchesMediaID(url, id)) { matched = true; break; }
          }
          if (!matched) continue;
        }
        const rawBitrate = variant.bitrate;
        const bitrate = typeof rawBitrate === "number" && Number.isFinite(rawBitrate) ? rawBitrate : 0;
        candidates.push({ bitrate, order: order++, url });
      }
      if (candidates.length === 0) return null;
      candidates.sort((left, right) => right.bitrate - left.bitrate || left.order - right.order);
      const urls: string[] = [];
      for (const candidate of candidates) {
        if (!urls.includes(candidate.url)) urls.push(candidate.url);
      }
      if (urls.length === 0) return null;
      const posterURL = allowedPosterURL(posterRaw);
      const durationSeconds = parseDurationSeconds(durationMillis);
      return {
        url: urls[0]!,
        backupURLs: urls.slice(1),
        ...(posterURL ? { posterURL } : {}),
        ...(durationSeconds !== undefined ? { durationSeconds } : {}),
      };
    };

    const extractFromMediaList = (items: unknown): XVideoStream | null => {
      if (!Array.isArray(items)) return null;
      for (const raw of items.slice(0, 16)) {
        if (!raw || typeof raw !== "object") continue;
        const item = raw as Record<string, unknown>;
        const videoInfo = (item.video_info ?? item.videoInfo) as Record<string, unknown> | undefined;
        if (!videoInfo || typeof videoInfo !== "object") continue;
        const hit = buildFromVariants(
          videoInfo.variants,
          item.media_url_https ?? item.mediaUrlHttps,
          videoInfo.duration_millis ?? videoInfo.durationMillis,
        );
        if (hit) return hit;
      }
      return null;
    };

    const extractFromTweetObject = (candidate: unknown): XVideoStream | null => {
      if (!candidate || typeof candidate !== "object") return null;
      const record = candidate as Record<string, unknown>;
      const ownID = record.id_str ?? record.rest_id ?? record.id;
      const legacy = record.legacy && typeof record.legacy === "object"
        ? record.legacy as Record<string, unknown>
        : undefined;
      const legacyID = legacy?.id_str;
      const matchesID =
        (typeof ownID === "string" && ownID === tweetID)
        || (typeof legacyID === "string" && legacyID === tweetID);
      if (!matchesID) return null;

      const mediaSources: unknown[] = [
        (record.extended_entities as Record<string, unknown> | undefined)?.media,
        (record.entities as Record<string, unknown> | undefined)?.media,
        (legacy?.extended_entities as Record<string, unknown> | undefined)?.media,
        (legacy?.entities as Record<string, unknown> | undefined)?.media,
        record.mediaDetails,
      ];
      for (const source of mediaSources) {
        const hit = extractFromMediaList(source);
        if (hit) return hit;
      }
      return null;
    };

    const isDOMOrWindow = (value: unknown): boolean => {
      if (typeof Node !== "undefined" && value instanceof Node) return true;
      if (typeof Window !== "undefined" && value instanceof Window) return true;
      return false;
    };

    // 1. Primary: X's Redux store attached to `#react-root` holds every hydrated
    //    tweet by exact id at `state.entities.tweets.entities[tweetID]`.
    if (typeof document !== "undefined" && typeof document.querySelector === "function") {
      const rootEl = document.querySelector("#react-root");
      const rootCandidates: Element[] = [];
      if (rootEl) {
        rootCandidates.push(rootEl);
        if (rootEl.firstElementChild) rootCandidates.push(rootEl.firstElementChild);
      }
      const storeSeeds: object[] = [];
      const seenStoreSeeds = new WeakSet<object>();
      const pushStoreSeed = (value: unknown) => {
        if (!value || typeof value !== "object" || isDOMOrWindow(value)) return;
        if (seenStoreSeeds.has(value)) return;
        seenStoreSeeds.add(value);
        storeSeeds.push(value);
      };
      for (const el of rootCandidates) {
        let keys: string[];
        try { keys = Object.keys(el); } catch { keys = []; }
        for (const key of keys) {
          if (
            !key.startsWith("__reactFiber$")
            && !key.startsWith("__reactContainer$")
            && !key.startsWith("__reactProps$")
            && !key.startsWith("__reactInternalInstance$")
          ) continue;
          try { pushStoreSeed((el as unknown as Record<string, unknown>)[key]); } catch { /* ignore */ }
        }
      }
      const seenNodes = new WeakSet<object>();
      const storeQueue: Array<{ value: object; depth: number }> = storeSeeds.map((value) => ({ value, depth: 0 }));
      let qHead = 0;
      let qVisited = 0;
      while (qHead < storeQueue.length && qVisited < 600) {
        const entry = storeQueue[qHead++]!;
        const node = entry.value as Record<string, unknown>;
        if (seenNodes.has(node) || isDOMOrWindow(node)) continue;
        seenNodes.add(node);
        qVisited += 1;

        const maybeStore = node.store as Record<string, unknown> | undefined;
        const storeObj = typeof node.getState === "function"
          ? node
          : maybeStore && typeof maybeStore.getState === "function"
            ? maybeStore
            : undefined;
        if (storeObj && typeof storeObj.getState === "function") {
          try {
            const state = (storeObj.getState as () => unknown)() as Record<string, unknown> | undefined;
            const entities = state?.entities as Record<string, unknown> | undefined;
            const tweets = entities?.tweets as Record<string, unknown> | undefined;
            const tweetMap = tweets?.entities as Record<string, unknown> | undefined;
            if (tweetMap && typeof tweetMap === "object") {
              const hit = extractFromTweetObject(tweetMap[tweetID]);
              if (hit) return hit;
            }
          } catch { /* ignore store read error */ }
        }
        if (entry.depth >= 12) continue;
        for (const nextKey of ["memoizedProps", "pendingProps", "memoizedState", "child", "sibling", "value", "store"]) {
          try {
            const next = node[nextKey];
            if (next && typeof next === "object" && !seenNodes.has(next) && !isDOMOrWindow(next)) {
              storeQueue.push({ value: next, depth: entry.depth + 1 });
            }
          } catch { /* ignore */ }
        }
      }
    }

    // 2. Fallback: walk the React Fiber / Props tree starting from the primary
    //    tweet `<article>` (matching `/status/{tweetID}`) and its `<video>` nodes.
    if (typeof document !== "undefined" && typeof document.querySelectorAll === "function") {
      const startElements: Element[] = [];
      const posterMediaIDs = new Set<string>();
      const fallbackPosters: string[] = [];

      const articles = Array.from(document.querySelectorAll("article[data-testid='tweet'], article")).slice(0, 20);
      let matchedArticle: Element | undefined;
      for (const article of articles) {
        const links = Array.from(article.querySelectorAll("a[href]"));
        const hasStatusLink = links.some((a) => {
          const href = a.getAttribute("href") ?? "";
          return href.includes(`/status/${tweetID}`) || href.includes(`/statuses/${tweetID}`);
        });
        if (hasStatusLink) {
          matchedArticle = article;
          break;
        }
      }

      const videos = matchedArticle
        ? Array.from(matchedArticle.querySelectorAll("video")).slice(0, 8)
        : Array.from(document.querySelectorAll("video")).slice(0, 8);
      for (const video of videos) {
        startElements.push(video);
        const poster = (video as HTMLVideoElement).poster || video.getAttribute("poster") || "";
        const mediaID = extractMediaIDFromPoster(poster);
        if (mediaID) posterMediaIDs.add(mediaID);
        const safePoster = allowedPosterURL(poster);
        if (safePoster) fallbackPosters.push(safePoster);
      }
      if (matchedArticle) startElements.push(matchedArticle);

      const skipKeys = new Set([
        "return", "child", "sibling", "alternate", "stateNode", "_owner", "_store",
        "_source", "_debugOwner", "ownerDocument", "parentNode", "parentElement",
        "view", "window", "document", "style", "classList",
      ]);
      const seeds: object[] = [];
      const seenSeeds = new WeakSet<object>();
      const addSeed = (value: unknown) => {
        if (!value || typeof value !== "object" || isDOMOrWindow(value)) return;
        if (seenSeeds.has(value)) return;
        seenSeeds.add(value);
        seeds.push(value);
      };

      for (const startEl of startElements) {
        let current: Element | null = startEl;
        for (let hops = 0; current && hops < 14; hops += 1) {
          let keys: string[];
          try { keys = Object.keys(current); } catch { keys = []; }
          for (const key of keys) {
            if (
              !key.startsWith("__reactFiber$")
              && !key.startsWith("__reactProps$")
              && !key.startsWith("__reactInternalInstance$")
            ) continue;
            let attached: unknown;
            try { attached = (current as unknown as Record<string, unknown>)[key]; } catch { continue; }
            if (!attached || typeof attached !== "object") continue;
            if (key.startsWith("__reactProps$")) {
              addSeed(attached);
            } else {
              let fiber: Record<string, unknown> | null = attached as Record<string, unknown>;
              for (let up = 0; fiber && up < 35; up += 1) {
                addSeed(fiber.memoizedProps);
                addSeed(fiber.memoizedState);
                const parent: unknown = fiber.return;
                fiber = parent && typeof parent === "object" ? parent as Record<string, unknown> : null;
              }
            }
          }
          current = current.parentElement;
        }
      }

      const seen = new WeakSet<object>();
      const queue: Array<{ value: object; depth: number }> = seeds.map((value) => ({ value, depth: 0 }));
      let head = 0;
      let visited = 0;
      let posterMatchedFallback: XVideoStream | null = null;
      const maxDepth = 8;
      const maxNodes = 6_000;
      while (head < queue.length && visited < maxNodes) {
        const entry = queue[head++]!;
        const value = entry.value;
        if (seen.has(value) || isDOMOrWindow(value)) continue;
        seen.add(value);
        visited += 1;

        const exactTweetHit = extractFromTweetObject(value);
        if (exactTweetHit) return exactTweetHit;

        // Secondary proof: variants whose video.twimg.com URL contains the exact
        // media ID seen on the matched `<video poster=".../{mediaID}/...">`.
        if (!posterMatchedFallback && posterMediaIDs.size > 0 && !Array.isArray(value)) {
          const record = value as Record<string, unknown>;
          const videoInfo = (record.video_info ?? record.videoInfo) as Record<string, unknown> | undefined;
          const variants = (videoInfo && typeof videoInfo === "object" ? videoInfo.variants : undefined)
            ?? record.variants;
          if (Array.isArray(variants)) {
            const posterCandidate = record.media_url_https ?? record.mediaUrlHttps ?? record.poster ?? fallbackPosters[0];
            const durationCandidate = (videoInfo && typeof videoInfo === "object"
              ? videoInfo.duration_millis ?? videoInfo.durationMillis
              : undefined) ?? record.duration_millis ?? record.durationMillis;
            const hit = buildFromVariants(variants, posterCandidate, durationCandidate, posterMediaIDs);
            if (hit) posterMatchedFallback = hit;
          }
        }

        if (entry.depth >= maxDepth) continue;
        if (Array.isArray(value)) {
          const len = Math.min(value.length, 64);
          for (let i = 0; i < len; i += 1) {
            try {
              const child = value[i];
              if (child && typeof child === "object" && !seen.has(child)) {
                queue.push({ value: child, depth: entry.depth + 1 });
              }
            } catch { /* ignore getter */ }
          }
          continue;
        }
        let keys: string[];
        try { keys = Object.keys(value); } catch { continue; }
        const len = Math.min(keys.length, 80);
        for (let i = 0; i < len; i += 1) {
          const key = keys[i]!;
          if (skipKeys.has(key)) continue;
          try {
            const child = (value as Record<string, unknown>)[key];
            if (child && typeof child === "object" && !seen.has(child)) {
              queue.push({ value: child, depth: entry.depth + 1 });
            }
          } catch { /* ignore getter */ }
        }
      }
      if (posterMatchedFallback) return posterMatchedFallback;
    }

    return null;
  } catch {
    return null;
  }
}
