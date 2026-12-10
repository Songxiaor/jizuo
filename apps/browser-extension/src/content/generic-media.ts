/**
 * 泛网页视频流与直播流嗅探（纯函数模块，单测和生产脚本共用同一份逻辑）。
 *
 * 只读取当前已打开页面在浏览器里实际加载过的公开资源记录（`performance.getEntriesByType('resource')`）
 * 以及 `<video>` / `<source>` 元素属性，不申请全站 `webRequest` 权限、不读 Cookie、不调私有接口。
 */
import type { DouyinLiveRoom, LiveContainer, LiveQualityKey, LiveVariant } from "./douyin-live";

export type GenericPageMediaSnapshot = {
  pageURL: string;
  title?: string | null;
  resourceURLs: readonly string[];
  videoSources?: readonly string[];
  hasVideoElement?: boolean;
  hasWebRTC?: boolean;
};

export type GenericUpgradedMedia = {
  kind: "directFile" | "hls";
  url: string;
  mimeType: string;
};

export type GenericPageMediaResult = {
  pageURL: string;
  title?: string;
  liveRoom: DouyinLiveRoom | null;
  upgradedMedia: GenericUpgradedMedia | null;
  hasWebRTC: boolean;
};

const DEDICATED_NON_GENERIC_HOSTS = [
  "douyin.com",
  "iesdouyin.com",
  "xiaohongshu.com",
  "youtube.com",
  "youtu.be",
  "bilibili.com",
  "x.com",
  "twitter.com",
  "mp.weixin.qq.com",
  "github.com",
] as const;

const QUALITY_SLOTS: readonly LiveQualityKey[] = ["origin", "hd", "sd", "ld"];

function hostMatches(host: string, domain: string): boolean {
  return host === domain || host.endsWith(`.${domain}`);
}

/**
 * 只有普通 HTTPS 网页走泛网页流探测；已有专用抓取/直播链路的平台保持原路径，
 * 避免在 B 站、YouTube、X、抖音/小红书普通页上误弹「网页视频流录制」卡片。
 */
export function isGenericMediaCapableURL(rawURL: string | undefined): boolean {
  if (!rawURL) return false;
  let parsed: URL;
  try {
    parsed = new URL(rawURL);
  } catch {
    return false;
  }
  if (parsed.protocol !== "https:") return false;
  const host = parsed.hostname.toLowerCase();
  if (!host) return false;
  return !DEDICATED_NON_GENERIC_HOSTS.some((domain) => hostMatches(host, domain));
}

/** 泛网页防盗链用的最小 Referer：只发 `https://<host>/`，不带路径、查询串、token 和片段。 */
export function genericOriginReferer(rawURL: string): string | undefined {
  try {
    const parsed = new URL(rawURL);
    if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return undefined;
    if (!parsed.hostname) return undefined;
    return `${parsed.origin}/`;
  } catch {
    return undefined;
  }
}

function fnv1aHex(input: string): string {
  let hash = 0x811c9dc5;
  for (let i = 0; i < input.length; i += 1) {
    hash ^= input.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  return (hash >>> 0).toString(16).padStart(8, "0");
}

/**
 * 为泛网页直播生成稳定的 `roomID`（符合 schema `^[A-Za-z0-9_-]{1,64}$`），
 * 用于去重（防止同一房间重复开录）与入库 canonical identity。
 * 兼容 SPA hash 路由（如 `#/packageA/pages/liveBroadcast/liveBroadcast?uuid=...`）。
 */
export function genericRoomID(pageURL: string): string {
  try {
    const parsed = new URL(pageURL);
    const hostSlug = parsed.hostname
      .toLowerCase()
      .replace(/^www\./u, "")
      .replace(/[^a-z0-9]+/gu, "-")
      .replace(/^-+|-+$/gu, "")
      .slice(0, 24) || "web";

    const stableKeys = ["uuid", "roomid", "room_id", "liveid", "live_id", "id", "courseid", "lessonid"];
    const keptParams: string[] = [];
    for (const [k, v] of parsed.searchParams.entries()) {
      if (stableKeys.includes(k.toLowerCase()) && v) {
        keptParams.push(`${k.toLowerCase()}=${v}`);
      }
    }
    let hashPath = "";
    if (parsed.hash.startsWith("#")) {
      const rawHash = parsed.hash.slice(1);
      const qIdx = rawHash.indexOf("?");
      hashPath = qIdx >= 0 ? rawHash.slice(0, qIdx) : rawHash;
      if (qIdx >= 0) {
        const hashParams = new URLSearchParams(rawHash.slice(qIdx + 1));
        for (const [k, v] of hashParams.entries()) {
          if (stableKeys.includes(k.toLowerCase()) && v) {
            keptParams.push(`h:${k.toLowerCase()}=${v}`);
          }
        }
      }
    }
    keptParams.sort();
    const fingerprint = `${parsed.hostname.toLowerCase()}${parsed.pathname}${hashPath}?${keptParams.join("&")}`;
    return `web-${hostSlug}-${fnv1aHex(fingerprint)}`.slice(0, 64);
  } catch {
    return `web-${fnv1aHex(pageURL)}`;
  }
}

type StreamKind = "hls" | "flv" | "directFile";

type ParsedStream = {
  kind: StreamKind;
  url: string;
  protocol: "https:" | "http:";
  fileName: string;
};

function classifyStreamURL(raw: string): ParsedStream | null {
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 8192) return null;
  if (trimmed.startsWith("blob:") || trimmed.startsWith("data:") || trimmed.startsWith("mediasource:")) {
    return null;
  }
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return null;
  if (parsed.username || parsed.password) return null;
  const path = parsed.pathname.toLowerCase();
  let kind: StreamKind | null = null;
  if (path.endsWith(".m3u8")) kind = "hls";
  else if (path.endsWith(".flv")) kind = "flv";
  else if (path.endsWith(".mp4") || path.endsWith(".mov") || path.endsWith(".m4v")) kind = "directFile";
  if (!kind) return null;
  const fileName = parsed.pathname.split("/").filter(Boolean).pop() ?? "";
  return {
    kind,
    url: parsed.toString(),
    protocol: parsed.protocol,
    fileName,
  };
}

function streamLabel(container: LiveContainer, index: number, fileName: string): string {
  const prefix = container === "hls" ? "HLS" : "FLV";
  const cleanName = fileName.replace(/\.(?:m3u8|flv)$/iu, "").trim();
  const base = cleanName && cleanName.length <= 16
    ? `${prefix} · ${cleanName}`
    : `${prefix} 线路 ${index + 1}`;
  return base.slice(0, 32);
}

/**
 * 解析泛网页探测快照：
 * 1. 按时间倒序去重（后加载/刚切换的线路排在最前）；
 * 2. 生成给「后台直播/流录制」用的 `liveRoom`（支持 `.m3u8` 与 `.flv`，最多 4 个 HLS + 4 个 FLV）；
 * 3. 生成给「保存网页（点播/回放）」用的 `upgradedMedia`（仅 `https://` 的 `.mp4`/`.mov`/`.m4v` 或 `.m3u8`）。
 */
export function inspectGenericPageMedia(snapshot: GenericPageMediaSnapshot): GenericPageMediaResult {
  const rawList: string[] = [
    ...(snapshot.videoSources ?? []),
    ...snapshot.resourceURLs,
  ];

  // 从后往前去重：页面刚切换清晰度/兼容线路后，最新请求的流排在首位。
  const deduped: ParsedStream[] = [];
  const seen = new Set<string>();
  for (let i = rawList.length - 1; i >= 0; i -= 1) {
    const item = classifyStreamURL(rawList[i] ?? "");
    if (!item) continue;
    if (seen.has(item.url)) continue;
    seen.add(item.url);
    deduped.push(item);
  }

  const hlsStreams = deduped.filter((item) => item.kind === "hls");
  const flvStreams = deduped.filter((item) => item.kind === "flv");
  const directHTTPS = deduped.filter((item) => item.kind === "directFile" && item.protocol === "https:");
  const hlsHTTPS = hlsStreams.filter((item) => item.protocol === "https:");

  // 直播/流录制候选：HLS 与 FLV 各自最多取 4 条映射到 origin/hd/sd/ld，
  // 保证满足 live-recording-v1 schema 的 (quality, container) 唯一键与 maxItems=8 约束。
  const variants: LiveVariant[] = [];
  const primaryLiveStreams = [...hlsStreams.slice(0, 4), ...flvStreams.slice(0, 4)];
  let hlsIdx = 0;
  let flvIdx = 0;
  for (const stream of primaryLiveStreams) {
    const container: LiveContainer = stream.kind === "hls" ? "hls" : "flv";
    const slotIndex = container === "hls" ? hlsIdx++ : flvIdx++;
    const quality = QUALITY_SLOTS[slotIndex];
    if (!quality) continue;
    variants.push({
      quality,
      container,
      url: stream.url,
      label: streamLabel(container, slotIndex, stream.fileName),
    });
  }

  const title = snapshot.title?.trim() || undefined;
  const liveRoom: DouyinLiveRoom | null = variants.length > 0 && isGenericMediaCapableURL(snapshot.pageURL)
    ? {
        pageURL: snapshot.pageURL,
        roomID: genericRoomID(snapshot.pageURL),
        ...(title ? { title: title.slice(0, 200) } : {}),
        variants,
      }
    : null;

  // 点播升级：如果页面存在 `<video>` 且抓到 HTTPS 直链 MP4/MOV/M4V，优先直链；
  // 否则只要抓到 HTTPS `.m3u8` 播放列表就升级成 HLS（`.m3u8` 几乎不会是装饰动画）。
  let upgradedMedia: GenericUpgradedMedia | null = null;
  const hasVideo = Boolean(snapshot.hasVideoElement || (snapshot.videoSources?.length ?? 0) > 0);
  if (hasVideo && directHTTPS.length > 0) {
    const first = directHTTPS[0]!;
    const mimeType = first.fileName.toLowerCase().endsWith(".mov") ? "video/quicktime" : "video/mp4";
    upgradedMedia = { kind: "directFile", url: first.url, mimeType };
  } else if (hlsHTTPS.length > 0) {
    upgradedMedia = {
      kind: "hls",
      url: hlsHTTPS[0]!.url,
      mimeType: "application/vnd.apple.mpegurl",
    };
  }

  const hasWebRTC = Boolean(snapshot.hasWebRTC) && variants.length === 0 && upgradedMedia === null;

  return {
    pageURL: snapshot.pageURL,
    ...(title ? { title } : {}),
    liveRoom,
    upgradedMedia,
    hasWebRTC,
  };
}
