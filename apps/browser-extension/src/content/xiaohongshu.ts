/**
 * Xiaohongshu (RED) note recognition. C-class login-wall SPA: the only robust,
 * policy-safe path is to read the note the user is already viewing in their own
 * logged-in session (DOM + og:meta) — never replay the signed `x-s`/`x-t` API.
 * v1 captures the note's public title / author / body as a text record.
 */

/** Host-level recognition, incl. `rednote.com` and the `xhslink.com` short-link domain. */
export function isXiaohongshuHost(rawURL: string): boolean {
  try {
    const host = new URL(rawURL).hostname.toLowerCase();
    return (
      host === "xiaohongshu.com" ||
      host.endsWith(".xiaohongshu.com") ||
      host === "rednote.com" ||
      host.endsWith(".rednote.com") ||
      host === "xhslink.com" ||
      host.endsWith(".xhslink.com") ||
      host === "xhslink.cn" ||
      host.endsWith(".xhslink.cn")
    );
  } catch {
    return false;
  }
}

/** Extract a note id from an explore/discovery/profile-modal URL, when present. */
export function xiaohongshuNoteID(rawURL: string): string | undefined {
  try {
    const url = new URL(rawURL);
    if (!isXiaohongshuHost(rawURL)) return undefined;
    // `/explore/{id}`, `/discovery/item/{id}`, or `/user/profile/{uid}/{id}` — a 16-32 hex ObjectId.
    const match = url.pathname.match(
      /\/(?:explore|discovery\/item|user\/profile\/[0-9a-fA-F]{16,32})\/([0-9a-fA-F]{16,32})(?:\/|$)/u,
    );
    return match ? match[1] : undefined;
  } catch {
    return undefined;
  }
}

/** True only for a concrete note surface (not the home feed or a user profile). */
export function isXiaohongshuNoteURL(rawURL: string): boolean {
  return xiaohongshuNoteID(rawURL) !== undefined;
}

/** Stable public note page for storage / History (falls back to the raw URL). */
export function xiaohongshuCanonicalURL(rawURL: string): string {
  const id = xiaohongshuNoteID(rawURL);
  return id ? `https://www.xiaohongshu.com/explore/${id}` : rawURL;
}

/**
 * 视频笔记的播放地址：页面上的 `<video>` 走 MSE，`src` 是 blob，扩展拿不到真实
 * 流。小红书把整段 mp4 的地址放在 MAIN world 的 `window.__INITIAL_STATE__` 里，
 * 那是页面自己已经水合好的公开数据——读它不需要 cookie、不调签名接口。
 */
export type XiaohongshuVideoStream = {
  url: string;
  /** 官方给的备份地址，主地址失败时按序回退。 */
  backupURLs: string[];
  durationSeconds?: number;
  sizeBytes?: number;
  expiresAt?: string;
};

/**
 * 自包含（供 `browser.scripting.executeScript` 注入 MAIN world）。编解码优先
 * h264：AVFoundation 对它最稳，h265/av1 在旧机型上可能解不出来。
 */
export function readXiaohongshuVideoStreamInMainWorld(noteID: string): XiaohongshuVideoStream | null {
  try {
    const unwrap = (value: unknown): unknown => {
      let current = value;
      for (let i = 0; i < 4; i += 1) {
        if (!current || typeof current !== "object") break;
        const record = current as Record<string, unknown>;
        if ("_rawValue" in record && record._rawValue !== undefined) {
          current = record._rawValue;
          continue;
        }
        if ("_value" in record && record._value !== undefined) {
          current = record._value;
          continue;
        }
        break;
      }
      return current;
    };

    const noteFromState = (root: unknown): Record<string, unknown> | undefined => {
      const stateObj = unwrap(root) as Record<string, unknown> | undefined;
      const noteSlice = unwrap(stateObj?.note) as Record<string, unknown> | undefined;
      const noteMap = unwrap(noteSlice?.noteDetailMap) as Record<string, unknown> | undefined;
      if (!noteMap || typeof noteMap !== "object") return undefined;
      const detail = unwrap(noteMap[noteID]) as Record<string, unknown> | undefined;
      const note = unwrap(detail?.note) as Record<string, unknown> | undefined;
      return note && typeof note === "object" ? note : undefined;
    };

    let note = noteFromState((window as unknown as { __INITIAL_STATE__?: unknown }).__INITIAL_STATE__);
    if (!note && typeof document !== "undefined" && typeof document.querySelector === "function") {
      const appEl = document.querySelector("#app") as unknown as {
        __vue_app__?: { config?: { globalProperties?: { $pinia?: { state?: { value?: unknown } } } } };
      } | null;
      note = noteFromState(appEl?.__vue_app__?.config?.globalProperties?.$pinia?.state?.value);
    }
    const noteKind = note?.type ?? note?.noteType;
    if (!note || noteKind !== "video") return null;
    const video = unwrap(note.video) as Record<string, unknown> | undefined;
    if (!video || typeof video !== "object") return null;

    // SSR / Pinia 给的是 http，同一资源换 https 可取（实测 206，无需 cookie）。
    const mediaURL = (raw: unknown): string => {
      if (typeof raw !== "string") return "";
      const trimmed = raw.trim();
      if (!trimmed || trimmed.length > 4096) return "";
      try {
        const url = new URL(trimmed.startsWith("//") ? `https:${trimmed}` : trimmed);
        if (url.protocol === "http:") url.protocol = "https:";
        if (url.protocol !== "https:") return "";
        if (url.port !== "") return "";
        if (url.username || url.password) return "";
        const host = url.hostname.toLowerCase();
        if (
          host !== "xhscdn.com" && !host.endsWith(".xhscdn.com")
          && host !== "rednotecdn.com" && !host.endsWith(".rednotecdn.com")
        ) return "";
        return url.href;
      } catch {
        return "";
      }
    };
    // 地址带限时签名，`t` 是十六进制的秒级 Unix 时间戳，过期后取不到。
    const expiryOf = (url: string): string | undefined => {
      try {
        const raw = new URL(url).searchParams.get("t");
        if (!raw || !/^[0-9a-f]{6,12}$/iu.test(raw)) return undefined;
        const seconds = Number.parseInt(raw, 16);
        if (!Number.isSafeInteger(seconds) || seconds < 1_600_000_000 || seconds > 4_102_444_800) return undefined;
        return new Date(seconds * 1_000).toISOString();
      } catch {
        return undefined;
      }
    };

    const capaDuration = Number(((unwrap(video.capa) as Record<string, unknown> | undefined)?.duration) ?? NaN);
    const buildResult = (entry: Record<string, unknown>, urls: string[]): XiaohongshuVideoStream => {
      const entryDuration = Number(entry.duration);
      const durationSeconds = Number.isFinite(capaDuration) && capaDuration > 0
        ? capaDuration
        : Number.isFinite(entryDuration) && entryDuration > 0 ? entryDuration / 1_000 : undefined;
      const size = Number(entry.size);
      const expiresAt = expiryOf(urls[0]!);
      return {
        url: urls[0]!,
        backupURLs: urls.slice(1),
        ...(durationSeconds ? { durationSeconds } : {}),
        ...(Number.isSafeInteger(size) && size > 0 ? { sizeBytes: size } : {}),
        ...(expiresAt ? { expiresAt } : {}),
      };
    };
    const collectURLs = (entry: Record<string, unknown>): string[] => {
      const urls: string[] = [];
      const push = (value: unknown) => {
        const url = mediaURL(value);
        if (url && !urls.includes(url)) urls.push(url);
      };
      push(entry.masterUrl ?? entry.master_url);
      const backups = entry.backupUrls ?? entry.backup_urls;
      if (Array.isArray(backups)) for (const backup of backups.slice(0, 8)) push(backup);
      return urls;
    };

    // 1. 旧结构：`video.media.stream.{h264,h265,av1}`
    const legacyStream = unwrap((unwrap(video.media) as Record<string, unknown> | undefined)?.stream) as
      Record<string, unknown> | undefined;
    if (legacyStream && typeof legacyStream === "object") {
      for (const codec of ["h264", "h265", "av1"]) {
        const entries = legacyStream[codec];
        if (!Array.isArray(entries)) continue;
        for (const raw of entries.slice(0, 4)) {
          const entry = unwrap(raw) as Record<string, unknown> | undefined;
          if (!entry || typeof entry !== "object") continue;
          const urls = collectURLs(entry);
          if (urls.length > 0) return buildResult(entry, urls);
        }
      }
    }

    // 2. 新结构（2026-12 实测）：`video.mediaV2` 是 JSON 字符串或对象，
    //    `stream` 下按 `EF4`/`EF5`/`EF6`/`EF7` 分组并使用 `master_url`/`backup_urls`。
    //    其中 `EF4` 是完整音画 `mp4`，`EF5` 多为纯画面 `fmp4`（`.m4s`、无 `audio_codec`），
    //    必须优先完整 MP4 且跳过无音轨的 fmp4 分段。
    const rawMediaV2 = unwrap(video.mediaV2);
    let mediaV2Obj: Record<string, unknown> | undefined;
    if (typeof rawMediaV2 === "string" && rawMediaV2.trim().startsWith("{") && rawMediaV2.length <= 2 * 1024 * 1024) {
      try {
        const parsed = JSON.parse(rawMediaV2);
        if (parsed && typeof parsed === "object") mediaV2Obj = parsed as Record<string, unknown>;
      } catch { /* ignore malformed mediaV2 */ }
    } else if (rawMediaV2 && typeof rawMediaV2 === "object") {
      mediaV2Obj = rawMediaV2 as Record<string, unknown>;
    }
    const v2Stream = unwrap(mediaV2Obj?.stream) as Record<string, unknown> | undefined;
    const candidateMaps: Array<Record<string, unknown>> = [];
    if (v2Stream && typeof v2Stream === "object") candidateMaps.push(v2Stream);
    if (legacyStream && typeof legacyStream === "object") candidateMaps.push(legacyStream);

    type RankedCandidate = {
      formatScore: number;
      codecScore: number;
      resolutionScore: number;
      bitrateScore: number;
      order: number;
      entry: Record<string, unknown>;
      urls: string[];
    };
    const ranked: RankedCandidate[] = [];
    let order = 0;
    for (const streamMap of candidateMaps) {
      const preferredKeys = ["EF4", "h264", "h265", "av1", "EF6", "EF7", "EF5"];
      const allKeys = [...preferredKeys, ...Object.keys(streamMap).filter((key) => !preferredKeys.includes(key))];
      for (const key of allKeys) {
        const entries = streamMap[key];
        if (!Array.isArray(entries)) continue;
        for (const raw of entries.slice(0, 8)) {
          const entry = unwrap(raw) as Record<string, unknown> | undefined;
          if (!entry || typeof entry !== "object") continue;
          const urls = collectURLs(entry);
          if (urls.length === 0) continue;
          const format = typeof entry.format === "string" ? entry.format.toLowerCase() : "";
          const audioCodec = typeof (entry.audio_codec ?? entry.audioCodec) === "string"
            ? String(entry.audio_codec ?? entry.audioCodec).trim()
            : "";
          const videoCodec = typeof (entry.video_codec ?? entry.videoCodec) === "string"
            ? String(entry.video_codec ?? entry.videoCodec).toLowerCase()
            : key.toLowerCase();
          const pathname = (() => {
            try { return new URL(urls[0]!).pathname.toLowerCase(); } catch { return ""; }
          })();
          const isFmp4 = format === "fmp4" || pathname.endsWith(".m4s");
          // 跳过无音轨的纯画面 fmp4 分段，避免下出无声且无法转写的文件。
          if (isFmp4 && !audioCodec) continue;
          const formatScore = format === "mp4" && audioCodec
            ? 3
            : format === "mp4" || pathname.endsWith(".mp4")
              ? 2
              : isFmp4
                ? 0
                : 1;
          const codecScore = videoCodec.includes("264") || videoCodec.includes("avc") || key === "EF4"
            ? 2
            : videoCodec.includes("265") || videoCodec.includes("hevc") || videoCodec.includes("hvc")
              ? 1
              : 0;
          const width = Number(entry.width) || 0;
          const height = Number(entry.height) || 0;
          const resolutionScore = Math.max(width, height);
          const bitrateScore = Number(entry.video_bitrate ?? entry.videoBitrate ?? entry.avg_bitrate ?? entry.avgBitrate ?? entry.size) || 0;
          ranked.push({ formatScore, codecScore, resolutionScore, bitrateScore, order: order++, entry, urls });
        }
      }
    }
    ranked.sort((left, right) =>
      right.formatScore - left.formatScore
      || right.codecScore - left.codecScore
      || right.resolutionScore - left.resolutionScore
      || right.bitrateScore - left.bitrateScore
      || left.order - right.order,
    );
    if (ranked.length > 0) {
      return buildResult(ranked[0]!.entry, ranked[0]!.urls);
    }
    return null;
  } catch {
    return null;
  }
}
