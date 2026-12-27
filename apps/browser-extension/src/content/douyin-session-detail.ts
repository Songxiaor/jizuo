export type DouyinSessionDiagnosticCode =
  | "invalid_context"
  | "id_before_after"
  | "main_fetch_timeout"
  | "main_fetch_network"
  | "main_injection_failed"
  | "http_403"
  | "http_429"
  | "http_other"
  | "body_too_large"
  | "body_unavailable"
  | "json_invalid"
  | "api_status"
  | "detail_missing"
  | "aweme_id_missing_or_nonstring"
  | "aweme_id_mismatch"
  | "video_missing"
  | "no_candidates"
  | "candidate_limit"
  | "no_allowed_host";

export type DouyinSessionDetailSuccess = {
  ok: true;
  playbackURL: string;
  candidateCount: number;
  durationSeconds?: number;
};

export type DouyinSessionDetailFailure = {
  ok: false;
  code: DouyinSessionDiagnosticCode;
  blockedHost?: string;
};

export type DouyinSessionDiagnostic = Omit<DouyinSessionDetailFailure, "ok">;

export type DouyinSessionDetailResult = DouyinSessionDetailSuccess | DouyinSessionDetailFailure;

/**
 * MAIN-world, single-request fallback for a user-triggered Douyin capture.
 * Keep this function completely self-contained: Chrome serializes only its
 * function body when `executeScript` crosses from the service worker.
 */
export async function fetchDouyinSessionDetailInMainWorld(
  lockedAwemeId: string,
): Promise<DouyinSessionDetailResult> {
  const maximumBodyBytes = 2 * 1024 * 1024;
  const maximumCandidates = 256;
  const failure = (
    code: DouyinSessionDiagnosticCode,
    blockedHost?: string,
  ): DouyinSessionDetailFailure => ({ ok: false, code, ...(blockedHost ? { blockedHost } : {}) });
  const validID = (value: unknown): value is string =>
    typeof value === "string" && /^\d{8,25}$/u.test(value);
  const currentURLState = (): "ok" | "invalid_context" | "id_before_after" => {
    try {
      const current = new URL(location.href);
      if (current.protocol !== "https:") return "invalid_context";
      const host = current.hostname.toLowerCase();
      if (host !== "www.douyin.com" && host !== "douyin.com") return "invalid_context";
      const ids: string[] = [];
      for (const key of ["modal_id", "aweme_id", "item_id", "video_id", "group_id"]) {
        const value = current.searchParams.get(key);
        if (value !== null) {
          if (!validID(value)) return "invalid_context";
          ids.push(value);
        }
      }
      const path = current.pathname.match(/^\/(?:video|note)\/(\d{8,25})(?:\/|$)/u)?.[1];
      if (path) ids.push(path);
      if (ids.length === 0) return "invalid_context";
      return ids.every((value) => value === lockedAwemeId) ? "ok" : "id_before_after";
    } catch {
      return "invalid_context";
    }
  };
  const allowedPlaybackURL = (rawURL: string): boolean => {
    if (rawURL.length === 0 || rawURL.length > 8192) return false;
    try {
      const url = new URL(rawURL);
      if (url.protocol !== "https:" || url.username || url.password || url.hash) return false;
      if (url.port && url.port !== "443") return false;
      const host = url.hostname.toLowerCase();
      if (
        host === "douyinvod.com" || host.endsWith(".douyinvod.com")
        || host === "douyincdn.com" || host.endsWith(".douyincdn.com")
        || host === "bytevod.com" || host.endsWith(".bytevod.com")
        || host === "bytecdn.cn" || host.endsWith(".bytecdn.cn")
        || host === "snssdk.com" || host.endsWith(".snssdk.com")
        || host === "amemv.com" || host.endsWith(".amemv.com")
        || host === "ixigua.com" || host.endsWith(".ixigua.com")
      ) return true;
      return (host === "douyin.com" || host === "www.douyin.com")
        && /^\/aweme\/v1\/(?:web\/)?play\/$/u.test(url.pathname);
    } catch {
      return false;
    }
  };
  const normalizeCandidateURL = (rawURL: string): string => {
    const trimmed = rawURL.trim();
    if (trimmed.startsWith("//")) return `https:${trimmed}`;
    if (trimmed.startsWith("http://")) return `https://${trimmed.slice(7)}`;
    return trimmed;
  };
  const safeBlockedHost = (rawURL: string): string | undefined => {
    try {
      const url = new URL(rawURL);
      if (url.username || url.password) return undefined;
      const host = url.hostname.toLowerCase();
      return host.length > 0
        && host.length <= 253
        && /^[a-z0-9.-]+$/u.test(host)
        ? host
        : undefined;
    } catch {
      return undefined;
    }
  };

  if (!validID(lockedAwemeId)) return failure("invalid_context");
  const beforeState = currentURLState();
  if (beforeState !== "ok") return failure(beforeState);
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 5_000);
  let helperFrame: HTMLIFrameElement | undefined;
  try {
    const endpoint = new URL("/aweme/v1/web/aweme/detail/", location.origin);
    endpoint.searchParams.set("aweme_id", lockedAwemeId);
    endpoint.searchParams.set("aid", "6383");
    endpoint.searchParams.set("device_platform", "webapp");
    endpoint.searchParams.set("version_name", "23.5.0");
    endpoint.searchParams.set("os_name", "mac");
    // 三条路，按顺序试：
    // 1. 页面自己的 fetch（同源签名，redirect 设为 error）。
    // 2. 页面自己的同源 XMLHttpRequest（2026-12-16 实测：抖音改版后 fetch 偶发返回
    //    200 HTML 壳，但页面 SDK 仍会给同源 XHR 补签名并返回完整 aweme_detail JSON）。
    // 3. 同源 about:blank iframe 里没被改写的 fetch，签名要求放松时仍可用。
    let pageFetch: typeof fetch | undefined;
    try {
      pageFetch = typeof globalThis.fetch === "function" ? globalThis.fetch.bind(globalThis) : undefined;
    } catch {
      pageFetch = undefined;
    }
    let pristineFetch: typeof fetch | undefined;
    try {
      helperFrame = document.createElement("iframe");
      helperFrame.style.display = "none";
      helperFrame.setAttribute("aria-hidden", "true");
      (document.body ?? document.documentElement).appendChild(helperFrame);
      const frameFetch = helperFrame.contentWindow?.fetch;
      if (typeof frameFetch === "function" && frameFetch.toString().includes("[native code]")) {
        pristineFetch = frameFetch.bind(helperFrame.contentWindow);
      }
    } catch {
      // Keep only the page fetch when the helper iframe cannot be created.
    }
    type FetchAttempt =
      | { kind: "fetch"; run: typeof fetch; init: RequestInit }
      | { kind: "xhr" };
    const attempts: FetchAttempt[] = [];
    const baseInit: RequestInit = {
      method: "GET",
      headers: { Accept: "application/json, text/plain, */*" },
      redirect: "error",
      cache: "no-store",
      signal: controller.signal,
    };
    if (pageFetch) attempts.push({ kind: "fetch", run: pageFetch, init: { ...baseInit, credentials: "include" } });
    if (typeof XMLHttpRequest === "function") attempts.push({ kind: "xhr" });
    if (pristineFetch) {
      attempts.push({ kind: "fetch", run: pristineFetch, init: { ...baseInit, credentials: "same-origin", mode: "same-origin" } });
    }

    const readViaXHR = (): Promise<
      { ok: true; bytes: Uint8Array } | { ok: false; failure: DouyinSessionDetailFailure; fatal?: boolean }
    > =>
      new Promise((resolve) => {
        if (controller.signal.aborted) {
          resolve({ ok: false, failure: failure("main_fetch_timeout") });
          return;
        }
        let settled = false;
        const finish = (
          outcome: { ok: true; bytes: Uint8Array } | { ok: false; failure: DouyinSessionDetailFailure; fatal?: boolean },
        ) => {
          if (settled) return;
          settled = true;
          controller.signal.removeEventListener("abort", onAbort);
          resolve(outcome);
        };
        let xhr: XMLHttpRequest;
        try {
          xhr = new XMLHttpRequest();
        } catch {
          finish({ ok: false, failure: failure("main_fetch_network") });
          return;
        }
        const onAbort = () => {
          try { xhr.abort(); } catch { /* ignore */ }
          finish({ ok: false, failure: failure("main_fetch_timeout") });
        };
        controller.signal.addEventListener("abort", onAbort, { once: true });
        xhr.onload = () => {
          if (currentURLState() !== "ok") {
            finish({ ok: false, failure: failure("id_before_after"), fatal: true });
            return;
          }
          if (xhr.responseURL) {
            try {
              if (new URL(xhr.responseURL).origin !== location.origin) {
                finish({ ok: false, failure: failure("main_fetch_network") });
                return;
              }
            } catch {
              finish({ ok: false, failure: failure("main_fetch_network") });
              return;
            }
          }
          if (xhr.status !== 200) {
            finish({ ok: false, failure: failure(xhr.status === 403 ? "http_403" : xhr.status === 429 ? "http_429" : "http_other") });
            return;
          }
          const declaredLength = xhr.getResponseHeader("content-length");
          if (declaredLength !== null) {
            if (!/^\d+$/u.test(declaredLength)) {
              finish({ ok: false, failure: failure("body_unavailable"), fatal: true });
              return;
            }
            if (Number(declaredLength) > maximumBodyBytes) {
              finish({ ok: false, failure: failure("body_too_large"), fatal: true });
              return;
            }
          }
          const rawText = typeof xhr.responseText === "string" ? xhr.responseText : "";
          if (rawText.length === 0) {
            finish({ ok: false, failure: failure("body_unavailable") });
            return;
          }
          const encoded = new TextEncoder().encode(rawText);
          if (encoded.byteLength > maximumBodyBytes) {
            finish({ ok: false, failure: failure("body_too_large"), fatal: true });
            return;
          }
          finish({ ok: true, bytes: encoded });
        };
        xhr.onerror = () => finish({ ok: false, failure: failure(controller.signal.aborted ? "main_fetch_timeout" : "main_fetch_network") });
        xhr.onabort = () => finish({ ok: false, failure: failure(controller.signal.aborted ? "main_fetch_timeout" : "main_fetch_network") });
        try {
          xhr.open("GET", `${endpoint.pathname}${endpoint.search}`, true);
          xhr.withCredentials = true;
          xhr.setRequestHeader("Accept", "application/json, text/plain, */*");
          xhr.send();
        } catch {
          finish({ ok: false, failure: failure(controller.signal.aborted ? "main_fetch_timeout" : "main_fetch_network") });
        }
      });

    let lastFailure: DouyinSessionDetailFailure = failure("main_fetch_network");
    let payload: Record<string, unknown> | undefined;
    for (const attempt of attempts) {
      if (controller.signal.aborted) break;
      let bytes: Uint8Array;
      if (attempt.kind === "xhr") {
        const xhrResult = await readViaXHR();
        if (!xhrResult.ok) {
          if (xhrResult.fatal) return xhrResult.failure;
          lastFailure = xhrResult.failure;
          continue;
        }
        bytes = xhrResult.bytes;
      } else {
        let response: Response;
        try {
          response = await attempt.run(endpoint.href, attempt.init);
        } catch {
          lastFailure = failure(controller.signal.aborted ? "main_fetch_timeout" : "main_fetch_network");
          continue;
        }
        if (currentURLState() !== "ok") return failure("id_before_after");
        if (response.status !== 200) {
          lastFailure = failure(response.status === 403 ? "http_403" : response.status === 429 ? "http_429" : "http_other");
          continue;
        }
        const declaredLength = response.headers.get("content-length");
        if (declaredLength !== null) {
          if (!/^\d+$/u.test(declaredLength)) return failure("body_unavailable");
          if (Number(declaredLength) > maximumBodyBytes) return failure("body_too_large");
        }
        const reader = response.body?.getReader();
        if (!reader) {
          lastFailure = failure("body_unavailable");
          continue;
        }
        const chunks: Uint8Array[] = [];
        let count = 0;
        try {
          while (true) {
            const next = await reader.read();
            if (next.done) break;
            count += next.value.byteLength;
            if (count > maximumBodyBytes) {
              await reader.cancel();
              return failure("body_too_large");
            }
            chunks.push(next.value);
          }
        } catch {
          lastFailure = failure(controller.signal.aborted ? "main_fetch_timeout" : "body_unavailable");
          continue;
        }
        // 200 空响应就是没签上名，换下一条路。
        if (count === 0) {
          lastFailure = failure("body_unavailable");
          continue;
        }
        bytes = new Uint8Array(count);
        let offset = 0;
        for (const chunk of chunks) {
          bytes.set(chunk, offset);
          offset += chunk.byteLength;
        }
      }
      if (currentURLState() !== "ok") return failure("id_before_after");
      let parsed: unknown;
      try {
        parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
      } catch {
        // 200 返回 HTML 壳或非 JSON（如未签名的页面壳），换下一条路重试。
        lastFailure = failure("json_invalid");
        continue;
      }
      if (!parsed || typeof parsed !== "object") {
        lastFailure = failure("json_invalid");
        continue;
      }
      payload = parsed as Record<string, unknown>;
      break;
    }
    if (!payload) return lastFailure;
    const root = payload;
    if (root.status_code !== undefined && root.status_code !== 0) return failure("api_status");
    const data = root.data && typeof root.data === "object"
      ? root.data as Record<string, unknown>
      : undefined;
    if (data?.status_code !== undefined && data.status_code !== 0) return failure("api_status");
    const detailCandidates = [root.aweme_detail, root.aweme, data?.aweme_detail, data];
    const detailObjects = detailCandidates.filter(
      (value): value is Record<string, unknown> => Boolean(value) && typeof value === "object",
    );
    const detail = detailObjects.find((value) => "aweme_id" in value || "video" in value)
      ?? detailObjects[0];
    if (!detail) return failure("detail_missing");
    if (typeof detail.aweme_id !== "string") return failure("aweme_id_missing_or_nonstring");
    if (detail.aweme_id !== lockedAwemeId) return failure("aweme_id_mismatch");
    if (!detail.video || typeof detail.video !== "object") return failure("video_missing");
    const video = detail.video as Record<string, unknown>;
    const ranked: Array<{ bitrate: number; order: number; urls: string[] }> = [];
    let order = 0;
    if (Array.isArray(video.bit_rate)) {
      for (const entry of video.bit_rate) {
        if (!entry || typeof entry !== "object") continue;
        const item = entry as Record<string, unknown>;
        const address = item.play_addr;
        const urls = address && typeof address === "object"
          ? (address as Record<string, unknown>).url_list
          : undefined;
        if (!Array.isArray(urls)) continue;
        ranked.push({
          bitrate: typeof item.bit_rate === "number" && Number.isFinite(item.bit_rate) ? item.bit_rate : 0,
          order: order++,
          urls: urls.filter((value): value is string => typeof value === "string"),
        });
      }
    }
    const fallbackAddress = video.play_addr;
    const fallbackURLs = fallbackAddress && typeof fallbackAddress === "object"
      ? (fallbackAddress as Record<string, unknown>).url_list
      : undefined;
    if (Array.isArray(fallbackURLs)) {
      ranked.push({
        bitrate: -1,
        order: order++,
        urls: fallbackURLs.filter((value): value is string => typeof value === "string"),
      });
    }
    ranked.sort((left, right) => right.bitrate - left.bitrate || left.order - right.order);
    const rawURLs = ranked.flatMap((entry) => entry.urls);
    if (rawURLs.length === 0) return failure("no_candidates");
    if (rawURLs.length > maximumCandidates) return failure("candidate_limit");
    const uniqueAllowed = [...new Set(rawURLs.map(normalizeCandidateURL))].filter(allowedPlaybackURL);
    if (uniqueAllowed.length === 0) {
      const blockedHost = rawURLs.map(safeBlockedHost).find((value) => value !== undefined);
      return failure("no_allowed_host", blockedHost);
    }
    const parseDurationSeconds = (raw: unknown): number | undefined => {
      const value = typeof raw === "number"
        ? raw
        : typeof raw === "string" && /^\d+(?:\.\d+)?$/u.test(raw.trim())
          ? Number(raw.trim())
          : NaN;
      if (!Number.isFinite(value) || value <= 0) return undefined;
      const seconds = value > 1000 ? value / 1000 : value;
      return seconds > 0 && seconds <= 86_400 ? seconds : undefined;
    };
    const durationSeconds = parseDurationSeconds(video.duration) ?? parseDurationSeconds(detail.duration);
    return {
      ok: true,
      playbackURL: uniqueAllowed[0]!,
      candidateCount: uniqueAllowed.length,
      ...(durationSeconds !== undefined ? { durationSeconds } : {}),
    };
  } catch {
    return failure("body_unavailable");
  } finally {
    clearTimeout(timeout);
    helperFrame?.remove();
  }
}

/** Independent second gate in the extension service worker. */
export function isAllowedDouyinPlaybackURL(rawURL: string): boolean {
  if (rawURL.length === 0 || rawURL.length > 8192) return false;
  try {
    const url = new URL(rawURL);
    if (url.protocol !== "https:" || url.username || url.password || url.hash) return false;
    if (url.port && url.port !== "443") return false;
    const host = url.hostname.toLowerCase();
    if (
      host === "douyinvod.com" || host.endsWith(".douyinvod.com")
      || host === "douyincdn.com" || host.endsWith(".douyincdn.com")
      || host === "bytevod.com" || host.endsWith(".bytevod.com")
      || host === "bytecdn.cn" || host.endsWith(".bytecdn.cn")
      || host === "snssdk.com" || host.endsWith(".snssdk.com")
      || host === "amemv.com" || host.endsWith(".amemv.com")
      || host === "ixigua.com" || host.endsWith(".ixigua.com")
    ) return true;
    return (host === "douyin.com" || host === "www.douyin.com")
      && /^\/aweme\/v1\/(?:web\/)?play\/$/u.test(url.pathname);
  } catch {
    return false;
  }
}
