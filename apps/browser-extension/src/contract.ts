import validateWireSchema, { type SchemaValidationError } from "./generated/capture-validator.mjs";
import validateLiveRecordingSchema from "./generated/live-recording-validator.mjs";
import type { LiveQualityKey, LiveVariant } from "./content/douyin-live";

export const MAX_CAPTURE_TEXT_SCALARS = 2_000_000;
/** Native Messaging 硬上限是 4 MiB；字数校验按 UTF-8 字节，不按 JS 字符串长度。 */
export const MAX_CAPTURE_PAYLOAD_BYTES = 4 * 1024 * 1024;

export function utf8ByteLength(text: string): number {
  return new TextEncoder().encode(text).length;
}

export function truncateToUtf8Bytes(text: string, maxBytes: number): string {
  const encoded = new TextEncoder().encode(text);
  if (encoded.length <= maxBytes) return text;
  const sliced = encoded.slice(0, Math.max(0, maxBytes));
  return new TextDecoder("utf-8", { fatal: false }).decode(sliced).replace(/\uFFFD$/u, "");
}
export type CaptureRequestedAction = "save" | "summarize" | "translate";
export type CapturePlatform = "generic" | "x" | "youtube" | "wechat" | "xiaohongshu" | "douyin" | "bilibili" | "github" | "zhihu" | "medium" | "substack" | "toutiao";
export type CaptureMedia = {
  platform: "douyin";
  videoURL: string;
  coverURL?: string | null;
  durationSeconds?: number | null;
  author?: string | null;
};

export type MediaKind = "directFile" | "hls" | "embed" | "browserSessionOnly" | "unsupported";
export type TranscriptionCapability = "supported" | "conditional" | "unavailable";
export type MediaFailureReason =
  | "blob_or_mse"
  | "multiple_candidates"
  | "video_not_loaded"
  | "no_transferable_source"
  | "drm_or_encrypted"
  | "browser_session_required"
  | "unsupported_media_type"
  | "unknown";
export type MediaDescriptor = {
  kind: MediaKind;
  pageURL: string;
  canonicalURL: string;
  platform: CapturePlatform;
  ephemeralPlaybackURL?: string;
  /**
   * 画面与声音分成两条流的来源（B 站 DASH）：`ephemeralPlaybackURL` 是画面，
   * 这里是配套音轨，由 App 下载后在本机合成一个带声音的文件。两条都是限时签名，
   * 与主地址同一有效期。
   */
  companionAudioURL?: string;
  mimeType?: string | null;
  posterURL?: string | null;
  durationSeconds?: number | null;
  author?: string | null;
  expiresAt?: string | null;
  transcriptionCapability: TranscriptionCapability;
  failureReason?: MediaFailureReason;
  candidateCount?: number;
  selectionReason?: "singleCandidate" | "playing" | "recentInteraction" | "largestVisibleArea" | "nearestViewportCenter" | "ambiguous";
  playbackState?: "playing" | "paused" | "ended" | "notLoaded" | "unknown";
};

export type CaptureEnvelopeV1 = {
  version: 1; requestId: string; createdAt: string; idempotencyKey?: string;
  requestedAction?: CaptureRequestedAction;
  /** 浏览器代抓任务编号：App 打开标签时登记，扩展把抓到的内容按它送回。 */
  captureJobID?: string;
  source: { kind: "browser_capture"; url: string; title: string | null; platform: CapturePlatform; faviconURL?: string };
  capture: { method: "rendered_dom" | "selection"; text: string; characterCount: number; completeness: "full_article" | "visible_only" | "selection_only" | "unknown"; capturedAt: string };
  evidence: { sourceLabel: string; usedCookie: false };
  /** Optional Loop V media block. Pure-text captures omit this field entirely. */
  media?: CaptureMedia;
};
export type CaptureEnvelopeV2 = {
  version: 2; requestId: string; createdAt: string; idempotencyKey?: string;
  requestedAction?: CaptureRequestedAction;
  captureJobID?: string;
  source: CaptureEnvelopeV1["source"];
  capture: CaptureEnvelopeV1["capture"];
  evidence: { sourceLabel: string; usedCookie: boolean };
  media: MediaDescriptor;
};
export type CaptureEnvelope = CaptureEnvelopeV1 | CaptureEnvelopeV2;
export type AppError = {
  version: 1;
  requestId: string;
  createdAt: string;
  category: "protocol" | "permission" | "network" | "extraction" | "storage" | "unknown";
  code: string;
  retryable: boolean;
  action: "retry" | "open_app" | "open_install_guide" | "open_in_browser" | "grant_permission" | "upgrade_app" | "none";
  safeDetail?: string;
};
export type NativeResponse =
  | { kind: "taskAccepted"; version: 1; requestId: string; characterCount: number }
  | { kind: "liveRecordingAccepted"; version: 1; requestId: string; recordingID: string }
  | { kind: "openAppAccepted"; version: 1; requestId: string; supportedVersions: number[] }
  | { kind: "error"; error: AppError };

/**
 * 直播录制请求。`variants[].url` 是限时签名地址，只在本进程内存里交接，
 * 不落盘、不记日志、不进导出。
 */
export type LiveRecordingMessage = {
  kind: "liveRecording";
  version: 1;
  requestId: string;
  createdAt: string;
  platform: "douyin" | "xiaohongshu" | "generic";
  pageURL: string;
  roomID?: string;
  anchorName?: string | null;
  /** 平台的主播 id（抖音 sec_uid / 小红书 hostId），只用于在 App 里归到已有博主。 */
  anchorID?: string | null;
  anchorAvatarURL?: string | null;
  anchorProfileURL?: string | null;
  title?: string | null;
  quality: LiveQualityKey;
  variants: LiveVariant[];
  requestHeaders?: { referer?: string; userAgent?: string };
};

const categories = new Set<AppError["category"]>(["protocol", "permission", "network", "extraction", "storage", "unknown"]);
const actions = new Set<AppError["action"]>(["retry", "open_app", "open_install_guide", "open_in_browser", "grant_permission", "upgrade_app", "none"]);

export function makeAppError(
  requestId: string,
  category: AppError["category"],
  code: string,
  retryable: boolean,
  action: AppError["action"],
): AppError {
  return { version: 1, requestId, createdAt: new Date().toISOString(), category, code, retryable, action };
}

export function isWireNativeResponse(value: unknown): value is NativeResponse {
  if (!value || typeof value !== "object") return false;
  const candidate = value as Record<string, unknown>;
  if (candidate.kind === "taskAccepted") {
    return candidate.version === 1
      && typeof candidate.requestId === "string"
      && candidate.requestId.length > 0
      && typeof candidate.characterCount === "number"
      && Number.isInteger(candidate.characterCount);
  }
  if (candidate.kind === "openAppAccepted") {
    return candidate.version === 1
      && typeof candidate.requestId === "string"
      && candidate.requestId.length > 0
      && Array.isArray(candidate.supportedVersions)
      && candidate.supportedVersions.length > 0
      && candidate.supportedVersions.every((value) => Number.isInteger(value) && value >= 1);
  }
  if (candidate.kind === "liveRecordingAccepted") {
    return candidate.version === 1
      && typeof candidate.requestId === "string"
      && candidate.requestId.length > 0
      && typeof candidate.recordingID === "string"
      && /^[A-Za-z0-9-]{8,64}$/u.test(candidate.recordingID);
  }
  if (candidate.kind !== "error" || !candidate.error || typeof candidate.error !== "object") return false;
  const error = candidate.error as Record<string, unknown>;
  return error.version === 1
    && typeof error.requestId === "string" && error.requestId.length > 0
    && typeof error.createdAt === "string" && !Number.isNaN(Date.parse(error.createdAt))
    && typeof error.category === "string" && categories.has(error.category as AppError["category"])
    && typeof error.code === "string" && /^[A-Z][A-Z0-9_]{2,63}$/u.test(error.code)
    && typeof error.retryable === "boolean"
    && typeof error.action === "string" && actions.has(error.action as AppError["action"])
    && (error.safeDetail === undefined || typeof error.safeDetail === "string");
}

export function normalizeNativeResponse(value: unknown, expectedRequestId: string): NativeResponse {
  if (!isWireNativeResponse(value)) {
    return { kind: "error", error: makeAppError(expectedRequestId, "protocol", "NATIVE_RESPONSE_INVALID", false, "retry") };
  }
  if (value.kind === "taskAccepted" && value.requestId !== expectedRequestId) {
    return { kind: "error", error: makeAppError(expectedRequestId, "protocol", "NATIVE_RESPONSE_INVALID", false, "retry") };
  }
  if (value.kind === "openAppAccepted" && value.requestId !== expectedRequestId) {
    return { kind: "error", error: makeAppError(expectedRequestId, "protocol", "NATIVE_RESPONSE_INVALID", false, "retry") };
  }
  if (value.kind === "liveRecordingAccepted" && value.requestId !== expectedRequestId) {
    return { kind: "error", error: makeAppError(expectedRequestId, "protocol", "NATIVE_RESPONSE_INVALID", false, "retry") };
  }
  return value;
}

const LIVE_HOSTS: Record<LiveRecordingMessage["platform"], (url: URL) => boolean> = {
  douyin: (url) => url.hostname.toLowerCase() === "live.douyin.com",
  xiaohongshu: (url) => /(^|\.)(?:xiaohongshu|rednote)\.com$/u.test(url.hostname.toLowerCase()),
  generic: (url) => url.protocol === "https:" && url.hostname.trim().length > 0,
};

/**
 * 返回 null 表示可以发。错误码沿用合同里的那几个，扩展只按码给一句话。
 * 原画必须带 HLS：原画 FLV 是抖音私有 H.265 封装，ffmpeg 只能读出音频。
 */
export function validateLiveRecording(value: unknown): string | null {
  if (!validateLiveRecordingSchema(value)) return "CAPTURE_SCHEMA_INVALID";
  const message = value as LiveRecordingMessage;
  let page: URL;
  try {
    page = new URL(message.pageURL);
  } catch {
    return "CAPTURE_URL_UNSUPPORTED";
  }
  if (!LIVE_HOSTS[message.platform](page) || page.protocol !== "https:") return "CAPTURE_URL_UNSUPPORTED";
  if (message.variants.length === 0) return "CAPTURE_CONTENT_EMPTY";
  for (const variant of message.variants) {
    let url: URL;
    try {
      url = new URL(variant.url);
    } catch {
      return "CAPTURE_SCHEMA_INVALID";
    }
    if (url.protocol !== "http:" && url.protocol !== "https:") return "CAPTURE_SCHEMA_INVALID";
    const expected = variant.container === "hls" ? ".m3u8" : ".flv";
    if (!url.pathname.toLowerCase().endsWith(expected)) return "CAPTURE_SCHEMA_INVALID";
  }
  // 抖音原画 FLV 是私有 H.265 封装，只能走 HLS；小红书原画是 H.264 FLV，可直接录。
  if (message.platform === "douyin"
      && message.quality === "origin"
      && !message.variants.some((variant) => variant.quality === "origin" && variant.container === "hls")) {
    return "LIVE_ORIGIN_UNPLAYABLE";
  }
  return null;
}

export function validateCapture(value: unknown, declaredSchema?: string): string | null {
  if (!value || typeof value !== "object") return "CAPTURE_SCHEMA_INVALID";
  const candidate = value as Partial<CaptureEnvelope>;
  if (candidate.version !== 1 && candidate.version !== 2) return "PROTOCOL_VERSION_UNSUPPORTED";
  // Preserve the frozen pre-V2 fixture/error behavior: the historical
  // `version: 2` probe had no media discriminator and remains unsupported.
  if (candidate.version === 2 && !("media" in candidate)) return "PROTOCOL_VERSION_UNSUPPORTED";
  if (declaredSchema) {
    const declaredVersion = declaredSchema.endsWith("capture-envelope-v1.schema.json")
      ? 1
      : declaredSchema.endsWith("capture-envelope-v2.schema.json")
        ? 2
        : undefined;
    if (declaredVersion === undefined || candidate.version !== declaredVersion) return "CAPTURE_SCHEMA_INVALID";
  }
  if (!candidate.source || typeof candidate.source.url !== "string" || !/^https?:\/\//.test(candidate.source.url)) return "CAPTURE_URL_UNSUPPORTED";
  if (!candidate.capture || typeof candidate.capture.text !== "string") return "CAPTURE_SCHEMA_INVALID";
  if ([...candidate.capture.text].length === 0) return "CAPTURE_CONTENT_EMPTY";
  if (utf8ByteLength(candidate.capture.text) > MAX_CAPTURE_PAYLOAD_BYTES) return "CAPTURE_PAYLOAD_TOO_LARGE";
  if ([...candidate.capture.text].length > MAX_CAPTURE_TEXT_SCALARS) return "CAPTURE_PAYLOAD_TOO_LARGE";
  if ([...candidate.capture.text].length !== candidate.capture.characterCount) return "CAPTURE_COUNT_MISMATCH";
  // Forward-compatible wire validation accepts unknown optional fields. Strict
  // persisted invariants belong to migration/Repository checks, not this API.
  if (!validateWireSchema(value)) return mapSchemaError(validateWireSchema.errors);
  return null;
}

function mapSchemaError(errors: SchemaValidationError[] | null | undefined): string {
  const pattern = errors?.find((error) => error.instancePath === "/source/url" && error.keyword === "pattern");
  return pattern ? "CAPTURE_URL_UNSUPPORTED" : "CAPTURE_SCHEMA_INVALID";
}
