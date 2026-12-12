import Foundation
import XCTest
@testable import LinkDigestAdapters
@testable import LinkDigestCore

final class CohereLocalVideoTranscriberTests: XCTestCase {
  private func withTempDir(_ body: (URL) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cohere-asr-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
  }

  private func plantCompleteModel(at modelsRoot: URL, engine: LocalTranscriptionEngine) throws {
    let manager = CohereLocalModelManager(modelsDirectory: modelsRoot)
    let repoDir = try XCTUnwrap(manager.repoDirectory(for: engine))
    let encWeights = repoDir.appendingPathComponent("cohere_encoder.mlmodelc/weights", isDirectory: true)
    let decWeights = repoDir.appendingPathComponent("cohere_decoder_cache_external_v3.mlmodelc/weights", isDirectory: true)
    try FileManager.default.createDirectory(at: encWeights, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: decWeights, withIntermediateDirectories: true)
    try Data(repeating: 0xAB, count: 1024).write(to: encWeights.appendingPathComponent("weight.bin"))
    try Data(repeating: 0xCD, count: 512).write(to: decWeights.appendingPathComponent("weight.bin"))
    try Data("{\"0\":\"<unk>\"}".utf8).write(to: repoDir.appendingPathComponent("vocab.json"))
  }

  func testEngineStoreDefaultsToAppleSpeechAndPersistsSelection() throws {
    let suite = "cohere-engine-store-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = LocalTranscriptionEngineStore(defaults: defaults)
    XCTAssertEqual(store.selectedEngine, .appleSpeech)

    store.selectedEngine = .cohereTranscribe2Nano
    XCTAssertEqual(LocalTranscriptionEngineStore(defaults: defaults).selectedEngine, .cohereTranscribe2Nano)

    store.selectedEngine = .cohereTranscribe2Full
    XCTAssertEqual(LocalTranscriptionEngineStore(defaults: defaults).selectedEngine, .cohereTranscribe2Full)
  }

  func testAudioChunkerKeepsShortAudioSingleAndCutsLongAudioAtQuietValleys() {
    let sr = 16_000
    let shortAudio = [Float](repeating: 0.2, count: 25 * sr)
    XCTAssertEqual(CohereAudioChunker.split(samples: shortAudio), [0..<(25 * sr)])

    // 50 秒音频：全程 0.5 音量，唯独 15.0–15.4 秒与 32.0–32.4 秒完全静音。
    var longAudio = [Float](repeating: 0.5, count: 50 * sr)
    for i in (15 * sr)..<(15 * sr + 6_400) { longAudio[i] = 0 }
    for i in (32 * sr)..<(32 * sr + 6_400) { longAudio[i] = 0 }

    let chunks = CohereAudioChunker.split(samples: longAudio)
    XCTAssertEqual(chunks.count, 3)
    XCTAssertEqual(chunks.first?.lowerBound, 0)
    XCTAssertEqual(chunks.last?.upperBound, longAudio.count)
    // 首切点应落在 15.0–15.4s 静音谷底内
    XCTAssertGreaterThanOrEqual(chunks[0].upperBound, 15 * sr)
    XCTAssertLessThanOrEqual(chunks[0].upperBound, 15 * sr + 6_400)
    // 无缝衔接、不重叠
    XCTAssertEqual(chunks[0].upperBound, chunks[1].lowerBound)
    XCTAssertEqual(chunks[1].upperBound, chunks[2].lowerBound)
    // 第二切点应落在 32.0–32.4s 静音谷底内
    XCTAssertGreaterThanOrEqual(chunks[1].upperBound, 32 * sr)
    XCTAssertLessThanOrEqual(chunks[1].upperBound, 32 * sr + 6_400)
  }

  func testModelManagerValidatesCompletenessRejectsPartialsAndDeletesCleanly() async throws {
    try await withTempDir { root in
      let manager = CohereLocalModelManager(modelsDirectory: root)
      XCTAssertFalse(manager.isInstalled(.cohereTranscribe2Nano))
      XCTAssertEqual(manager.installedDiskBytes(.cohereTranscribe2Nano), 0)

      try plantCompleteModel(at: root, engine: .cohereTranscribe2Nano)
      XCTAssertTrue(manager.isInstalled(.cohereTranscribe2Nano))
      XCTAssertGreaterThan(manager.installedDiskBytes(.cohereTranscribe2Nano), 1500)

      // 模拟下载中断留下的 .partial 文件 -> 必须判为未安装
      let repoDir = try XCTUnwrap(manager.repoDirectory(for: .cohereTranscribe2Nano))
      let partial = repoDir.appendingPathComponent("cohere_encoder.mlmodelc/weights/weight.bin.partial")
      try Data([1, 2, 3]).write(to: partial)
      XCTAssertFalse(manager.isInstalled(.cohereTranscribe2Nano))

      try FileManager.default.removeItem(at: partial)
      XCTAssertTrue(manager.isInstalled(.cohereTranscribe2Nano))

      manager.delete(.cohereTranscribe2Nano)
      XCTAssertFalse(manager.isInstalled(.cohereTranscribe2Nano))
      XCTAssertEqual(manager.installedDiskBytes(.cohereTranscribe2Nano), 0)

      // 验证 FluidAudio PR #1242/#1247 之后的新版 v3 encoder + v4 decoder 布局也能识别为已安装
      let v4EncWeights = repoDir.appendingPathComponent("cohere_encoder_v3.mlmodelc/weights", isDirectory: true)
      let v4DecWeights = repoDir.appendingPathComponent("cohere_decoder_cache_external_v4.mlmodelc/weights", isDirectory: true)
      try FileManager.default.createDirectory(at: v4EncWeights, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: v4DecWeights, withIntermediateDirectories: true)
      try Data(repeating: 0xAB, count: 1024).write(to: v4EncWeights.appendingPathComponent("weight.bin"))
      try Data(repeating: 0xCD, count: 512).write(to: v4DecWeights.appendingPathComponent("weight.bin"))
      try Data("{\"0\":\"<unk>\"}".utf8).write(to: repoDir.appendingPathComponent("vocab.json"))
      XCTAssertTrue(manager.isInstalled(.cohereTranscribe2Nano))
    }
  }

  func testRouterFallsBackToAppleWhenModelMissingAndUsesCohereWhenInstalled() async throws {
    try await withTempDir { root in
      let suite = "cohere-router-\(UUID().uuidString)"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }

      let store = LocalTranscriptionEngineStore(defaults: defaults)
      let manager = CohereLocalModelManager(modelsDirectory: root)
      let cohere = CohereLocalVideoTranscriber(modelManager: manager)
      let appleStub = StubAppleTranscriber()
      let router = LocalVideoTranscriberRouter(apple: appleStub, cohere: cohere, engineStore: store)

      // 1. 默认走 Apple
      XCTAssertEqual(router.resolvedEngine(), .appleSpeech)
      let defaultState = await router.modelState(localeIdentifier: "zh-Hans-CN")
      XCTAssertEqual(defaultState, .requiresDownload)

      // 2. 选中 Nano 但磁盘还没下完 -> 安全回退 Apple
      store.selectedEngine = .cohereTranscribe2Nano
      XCTAssertEqual(router.resolvedEngine(), .appleSpeech)

      // 3. 落盘完整权重后 -> 自动切到 Cohere Nano 且跳过 Apple 语种探测
      try plantCompleteModel(at: root, engine: .cohereTranscribe2Nano)
      XCTAssertEqual(router.resolvedEngine(), .cohereTranscribe2Nano)
      let cohereState = await router.modelState(localeIdentifier: "zh-Hans-CN")
      XCTAssertEqual(cohereState, .ready)
      let detected = await router.detectLocale(
        fileURL: root.appendingPathComponent("a.m4a"),
        workspaceURL: root,
        preferred: "zh-Hans-CN",
        fallbacks: ["en-US"]
      )
      XCTAssertEqual(detected, "zh-Hans-CN")
    }
  }

  /// 真机端到端实测入口（默认跳过，设置 `LINKDIGEST_COHERE_SMOKE_AUDIO=/path/to/audio.m4a` 时运行）。
  func testRealAudioCohereNanoEndToEndSmoke() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let audioPath = env["LINKDIGEST_COHERE_SMOKE_AUDIO"], !audioPath.isEmpty else {
      throw XCTSkip("需要 LINKDIGEST_COHERE_SMOKE_AUDIO 环境变量以运行真机 CoreML 实测")
    }
    let modelsRoot = env["LINKDIGEST_COHERE_SMOKE_MODELS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
      ?? CohereLocalModelManager.defaultModelsDirectory()
    let manager = CohereLocalModelManager(modelsDirectory: modelsRoot)
    let transcriber = CohereLocalVideoTranscriber(modelManager: manager)
    if !manager.isInstalled(.cohereTranscribe2Nano) {
      try await transcriber.downloadModel(for: .cohereTranscribe2Nano)
    }
    XCTAssertTrue(manager.isInstalled(.cohereTranscribe2Nano))

    let workspace = FileManager.default.temporaryDirectory
      .appendingPathComponent("cohere-smoke-ws-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workspace) }

    var finalText = ""
    var paragraphCount = 0
    for try await event in transcriber.transcribe(
      engine: .cohereTranscribe2Nano,
      fileURL: URL(fileURLWithPath: audioPath),
      workspaceURL: workspace
    ) {
      switch event {
      case let .final(text): finalText = text
      case let .finalParagraphs(list): paragraphCount = list.count
      default: break
      }
    }
    print("COHERE_SMOKE_TRANSCRIPT:\n\(finalText)")
    XCTAssertFalse(finalText.isEmpty)
    XCTAssertGreaterThan(paragraphCount, 0)
  }
}

private struct StubAppleTranscriber: LocalVideoTranscribing {
  func modelState(localeIdentifier: String) async -> LocalSpeechModelState { .requiresDownload }
  func downloadModel(localeIdentifier: String) async throws {}
  func transcribe(fileURL: URL, workspaceURL: URL, localeIdentifier: String) -> AsyncThrowingStream<LocalVideoTranscriptionEvent, Error> {
    AsyncThrowingStream { $0.finish() }
  }
  func detectLocale(fileURL: URL, workspaceURL: URL, preferred: String, fallbacks: [String]) async -> String {
    "en-US"
  }
}
