import { afterEach, describe, expect, it, vi } from "vitest";
import {
  extractStreamURLsFromObjects,
  genericOriginReferer,
  genericRoomID,
  inspectGenericPageMedia,
  isGenericMediaCapableURL,
} from "../src/content/generic-media";
import { validateLiveRecording } from "../src/contract";

afterEach(() => vi.unstubAllGlobals());

describe("generic-media pure helpers", () => {
  it("recognizes generic HTTPS pages while excluding dedicated platforms", () => {
    expect(
      isGenericMediaCapableURL(
        "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=f22f002409ac",
      ),
    ).toBe(true);
    expect(isGenericMediaCapableURL("http://qxd.qianyanwy.com.cn/live2/")).toBe(false);
    expect(isGenericMediaCapableURL("https://live.douyin.com/123456")).toBe(false);
    expect(isGenericMediaCapableURL("https://www.xiaohongshu.com/livestream/123456")).toBe(false);
    expect(isGenericMediaCapableURL("https://www.bilibili.com/video/BV1xx411c7mD")).toBe(false);
    expect(isGenericMediaCapableURL("https://www.youtube.com/watch?v=dQw4w9WgXcQ")).toBe(false);
    expect(isGenericMediaCapableURL("https://x.com/user/status/123")).toBe(false);
    expect(isGenericMediaCapableURL("https://mp.weixin.qq.com/s/abc")).toBe(false);
  });

  it("extracts origin-only Referer without leaking query tokens or hash", () => {
    expect(
      genericOriginReferer(
        "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc&token=secret",
      ),
    ).toBe("https://qxd.qianyanwy.com.cn/");
    expect(genericOriginReferer("javascript:alert(1)")).toBeUndefined();
  });

  it("derives deterministic schema-safe roomIDs that separate SPA hash rooms", () => {
    const a = genericRoomID("https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=aaa");
    const b = genericRoomID("https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=bbb");
    const a2 = genericRoomID("https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=aaa&Jump=0");
    expect(a).toMatch(/^[A-Za-z0-9_-]{1,64}$/u);
    expect(b).toMatch(/^[A-Za-z0-9_-]{1,64}$/u);
    expect(a).not.toBe(b);
    expect(a).toBe(a2);
  });

  it("upgrades MSE blob pages using performance resource HLS/MP4 entries in recency order", () => {
    const result = inspectGenericPageMedia({
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc",
      title: "星橙课程直播",
      videoSources: ["blob:https://qxd.qianyanwy.com.cn/111-222"],
      hasVideoElement: true,
      resourceURLs: [
        "https://cdn.example.test/live/old_sd.m3u8?sign=1",
        "https://cdn.example.test/live/switched_hd.m3u8?sign=2",
        "https://cdn.example.test/live/stream.flv?sign=3",
      ],
    });

    expect(result.upgradedMedia).toEqual({
      kind: "hls",
      url: "https://cdn.example.test/live/switched_hd.m3u8?sign=2",
      mimeType: "application/vnd.apple.mpegurl",
    });
    expect(result.liveRoom?.variants).toEqual([
      expect.objectContaining({
        quality: "origin",
        container: "hls",
        url: "https://cdn.example.test/live/switched_hd.m3u8?sign=2",
      }),
      expect.objectContaining({
        quality: "hd",
        container: "hls",
        url: "https://cdn.example.test/live/old_sd.m3u8?sign=1",
      }),
      expect.objectContaining({
        quality: "origin",
        container: "flv",
        url: "https://cdn.example.test/live/stream.flv?sign=3",
      }),
    ]);
    expect(result.hasWebRTC).toBe(false);
  });

  it("upgrades replay MP4 when <video> exists, and ignores decorative mp4 on video-less pages", () => {
    const replay = inspectGenericPageMedia({
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/playback/playback?uuid=abc",
      hasVideoElement: true,
      videoSources: ["https://vod.example.test/replay/lesson1.mp4?sign=xyz"],
      resourceURLs: [],
    });
    expect(replay.upgradedMedia).toEqual({
      kind: "directFile",
      url: "https://vod.example.test/replay/lesson1.mp4?sign=xyz",
      mimeType: "video/mp4",
    });
    expect(replay.liveRoom).toBeNull();

    const textBlog = inspectGenericPageMedia({
      pageURL: "https://blog.example.test/post/1",
      hasVideoElement: false,
      videoSources: [],
      resourceURLs: ["https://cdn.example.test/hero-bg.mp4"],
    });
    expect(textBlog.upgradedMedia).toBeNull();
  });

  it("reports WebRTC-only live streams when no HLS/FLV/MP4 resource exists", () => {
    const webrtc = inspectGenericPageMedia({
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc",
      hasVideoElement: true,
      hasWebRTC: true,
      videoSources: [],
      resourceURLs: [],
    });
    expect(webrtc.liveRoom).toBeNull();
    expect(webrtc.upgradedMedia).toBeNull();
    expect(webrtc.hasWebRTC).toBe(true);
  });

  it("extracts hidden HLS/FLV URLs from TCPlayer and Vue runtime state safely with circular refs", () => {
    const tcPlayer: Record<string, unknown> = {
      options_: {
        multiResolution: {
          sources: {
            webrtc: [{ src: "webrtc://live.example.test/app/stream" }],
            jianrong: [{ src: "https://hls.example.test/live/stream_backup.m3u8?txSecret=1" }],
          },
        },
      },
    };
    // 故意制造循环引用，验证有界遍历不死循环。
    tcPlayer.self = tcPlayer;

    const vueVM: Record<string, unknown> = {
      details: {
        webPullAddress: "webrtc://live.example.test/app/stream",
        hlsPullAddress: "https://hls.example.test/live/from_vue.m3u8?sign=2",
        transcodeTemplateList: [
          { tag: "hd", pullAddress: "https://flv.example.test/live/hd.flv?sign=3" },
        ],
      },
    };
    vueVM.$parent = vueVM;

    const urls = extractStreamURLsFromObjects([tcPlayer, vueVM]);
    expect(urls).toContain("https://hls.example.test/live/stream_backup.m3u8?txSecret=1");
    expect(urls).toContain("https://hls.example.test/live/from_vue.m3u8?sign=2");
    expect(urls).toContain("https://flv.example.test/live/hd.flv?sign=3");
    expect(urls.some((u) => u.startsWith("webrtc://"))).toBe(false);
  });

  it("validates generic liveRecording messages against the live-recording schema", () => {
    const valid = validateLiveRecording({
      kind: "liveRecording",
      version: 1,
      requestId: "req-generic-1",
      createdAt: "2026-12-10T15:00:00.000Z",
      platform: "generic",
      pageURL: "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc",
      roomID: "web-qxd-12345678",
      title: "私域直播",
      quality: "origin",
      variants: [
        { quality: "origin", container: "hls", url: "https://cdn.example.test/live/room.m3u8?sign=1", label: "HLS · room" },
      ],
      requestHeaders: {
        referer: "https://qxd.qianyanwy.com.cn/",
      },
    });
    expect(valid).toBeNull();

    const insecurePage = validateLiveRecording({
      kind: "liveRecording",
      version: 1,
      requestId: "req-generic-2",
      createdAt: "2026-12-10T15:00:00.000Z",
      platform: "generic",
      pageURL: "http://qxd.qianyanwy.com.cn/live2/",
      quality: "origin",
      variants: [{ quality: "origin", container: "hls", url: "https://cdn.example.test/live/room.m3u8" }],
    });
    expect(insecurePage).toBe("CAPTURE_SCHEMA_INVALID");
  });
});

describe("background generic live & replay capture integration", () => {
  it("starts generic live recording with origin Referer and surfaces webrtc_only hint", async () => {
    let sent: Record<string, unknown> | undefined;
    const pageURL = "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/liveBroadcast/liveBroadcast?uuid=abc&token=secret";
    let probePayload: Record<string, unknown> = {
      pageURL,
      title: "星橙直播课",
      liveRoom: {
        pageURL,
        roomID: "web-qxd-12345678",
        title: "星橙直播课",
        variants: [
          { quality: "origin", container: "hls", url: "https://cdn.example.test/live/main.m3u8?sign=1", label: "HLS · main" },
        ],
      },
      upgradedMedia: {
        kind: "hls",
        url: "https://cdn.example.test/live/main.m3u8?sign=1",
        mimeType: "application/vnd.apple.mpegurl",
      },
      hasWebRTC: false,
    };

    vi.stubGlobal("browser", {
      tabs: { get: vi.fn().mockResolvedValue({ id: 9, url: pageURL, title: "星橙直播课" }) },
      scripting: {
        executeScript: vi.fn(async () => [{ result: probePayload }]),
      },
      runtime: {
        sendNativeMessage: vi.fn(async (_host: string, message: Record<string, unknown>) => {
          sent = message;
          return {
            kind: "liveRecordingAccepted",
            version: 1,
            requestId: message.requestId,
            recordingID: "rec-generic-01",
          };
        }),
      },
    });
    vi.stubGlobal("defineBackground", (factory: unknown) => factory);
    vi.stubGlobal("crypto", { randomUUID: () => "req-gen-1" });
    vi.resetModules();

    const { liveRoomInfo, startLiveRecording } = await import("../src/entrypoints/background");
    const info = await liveRoomInfo(9);
    expect(info).toMatchObject({ ok: true, platform: "generic", roomID: "web-qxd-12345678" });

    const started = await startLiveRecording(9, "origin");
    expect(started).toMatchObject({ ok: true, recordingID: "rec-generic-01" });
    expect(sent).toMatchObject({
      platform: "generic",
      requestHeaders: { referer: "https://qxd.qianyanwy.com.cn/" },
    });

    probePayload = {
      pageURL,
      title: "星橙直播课",
      liveRoom: null,
      upgradedMedia: null,
      hasWebRTC: true,
    };
    const webrtcInfo = await liveRoomInfo(9);
    expect(webrtcInfo).toEqual({ ok: false, code: "webrtc_only" });
  });

  it("upgrades short SPA replay pages with blob video to HLS instead of blocking as app shell", async () => {
    const pageURL = "https://qxd.qianyanwy.com.cn/live2/#/packageA/pages/playback/playback?uuid=abc";
    vi.stubGlobal("browser", {
      tabs: { get: vi.fn().mockResolvedValue({ id: 12, url: pageURL, title: "课程回放" }) },
      scripting: {
        executeScript: vi.fn(async (options: { files?: string[]; func?: unknown }) => {
          if (options.files?.includes("/extract-page.js")) {
            return [{
              result: {
                title: "课程回放",
                url: pageURL,
                text: "课程回放",
                characterCount: 4,
                method: "rendered_dom",
                captureIssue: "CAPTURE_APP_SHELL",
              },
            }];
          }
          if (options.files?.includes("/generic-live.js")) {
            return [{
              result: {
                pageURL,
                title: "课程回放",
                liveRoom: null,
                upgradedMedia: {
                  kind: "hls",
                  url: "https://vod.example.test/replay/course.m3u8?sign=1",
                  mimeType: "application/vnd.apple.mpegurl",
                },
                hasWebRTC: false,
              },
            }];
          }
          return [{
            result: {
              kind: "browserSessionOnly",
              pageURL,
              canonicalURL: pageURL,
              platform: "generic",
              transcriptionCapability: "unavailable",
              failureReason: "blob_or_mse",
              candidateCount: 1,
              selectionReason: "singleCandidate",
              playbackState: "playing",
            },
          }];
        }),
      },
    });
    vi.stubGlobal("defineBackground", (factory: unknown) => factory);
    vi.stubGlobal("crypto", { randomUUID: () => "req-spa-1" });
    vi.resetModules();

    const { captureFromTab } = await import("../src/entrypoints/background");
    const envelope = await captureFromTab(12);
    expect(envelope.version).toBe(2);
    if (envelope.version === 2) {
      expect(envelope.media.kind).toBe("hls");
      expect(envelope.media.ephemeralPlaybackURL).toBe("https://vod.example.test/replay/course.m3u8?sign=1");
    }
  });
});
