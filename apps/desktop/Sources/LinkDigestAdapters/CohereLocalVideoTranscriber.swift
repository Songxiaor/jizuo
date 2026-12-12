import Accelerate
import CoreMedia
import FluidAudio
import Foundation
import LinkDigestCore

/// 纯函数长音频停顿切分器：按能量最低的 100ms 停顿谷底切成 10–20 秒非重叠片段，
/// 既避免中文在 35s 滑动窗口丢句，又能给阅读页和说话人分离产出逐段实时进度与时间码。
public enum CohereAudioChunker {
  public static let sampleRate: Int = CohereAsrConfig.sampleRate
  public static let singleWindowMaxSamples: Int = CohereAsrConfig.maxSamples

  public static func split(
    samples: [Float],
    sampleRate: Int = CohereAsrConfig.sampleRate,
    maxChunkSeconds: Float = CohereAsrConfig.pauseChunkSeconds,
    searchSeconds: Float = CohereAsrConfig.pauseSearchSeconds,
    energyWindowSamples: Int = CohereAsrConfig.pauseEnergyWindowSamples
  ) -> [Range<Int>] {
    guard !samples.isEmpty else { return [] }
    let singleLimit = Int(CohereAsrConfig.maxAudioSeconds * Float(sampleRate))
    if samples.count <= singleLimit {
      return [0..<samples.count]
    }

    let maxChunk = max(sampleRate * 5, min(singleLimit, Int(maxChunkSeconds * Float(sampleRate))))
    let searchLen = max(sampleRate, min(maxChunk / 2, Int(searchSeconds * Float(sampleRate))))
    let winLen = max(160, min(energyWindowSamples, searchLen))

    var ranges: [Range<Int>] = []
    var start = 0
    while start < samples.count {
      let remaining = samples.count - start
      if remaining <= maxChunk {
        ranges.append(start..<samples.count)
        break
      }
      let hardEnd = start + maxChunk
      let searchStart = max(start + sampleRate * 2, hardEnd - searchLen)
      let cut = quietestBoundary(
        in: samples,
        searchStart: searchStart,
        searchEnd: hardEnd,
        windowSamples: winLen
      )
      let safeCut = max(start + sampleRate, min(cut, hardEnd))
      ranges.append(start..<safeCut)
      start = safeCut
    }
    return ranges
  }

  private static func quietestBoundary(
    in samples: [Float],
    searchStart: Int,
    searchEnd: Int,
    windowSamples: Int
  ) -> Int {
    guard searchEnd - searchStart > windowSamples else { return searchEnd }
    let step = max(160, windowSamples / 2)
    var bestEnergy = Float.greatestFiniteMagnitude
    var bestCenter = searchEnd
    var pos = searchStart
    while pos + windowSamples <= searchEnd {
      var meanSquare: Float = 0
      samples.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        vDSP_measqv(base.advanced(by: pos), 1, &meanSquare, vDSP_Length(windowSamples))
      }
      if meanSquare < bestEnergy {
        bestEnergy = meanSquare
        bestCenter = pos + windowSamples / 2
      }
      pos += step
    }
    return bestCenter
  }
}

/// 管理 Cohere Transcribe 2 CoreML 模型的按需下载、本地就绪检查与磁盘清理。
public final class CohereLocalModelManager: @unchecked Sendable {
  public let modelsDirectory: URL

  public init(modelsDirectory: URL) {
    self.modelsDirectory = modelsDirectory
  }

  public static func defaultModelsDirectory(applicationSupportRoot: URL? = nil) -> URL {
    let base = applicationSupportRoot
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("LinkDigest/Models/CohereASR", isDirectory: true)
  }

  static func descriptor(for engine: LocalTranscriptionEngine) -> (repo: Repo, model: CohereAsrConfig.Model)? {
    switch engine {
    case .appleSpeech:
      return nil
    case .cohereTranscribe2Nano:
      return (.cohereTranscribe2NanoCoreml, .transcribe2Nano)
    case .cohereTranscribe2Full:
      return (.cohereTranscribe2Coreml, .transcribe2)
    }
  }

  public func repoDirectory(for engine: LocalTranscriptionEngine) -> URL? {
    guard let relative = engine.modelFolderRelativePath else { return nil }
    return modelsDirectory.appendingPathComponent(relative, isDirectory: true)
  }

  /// 纯本机磁盘检查（绝不触发网络）：核对编码器、解码器、词表均完整且无未完成 `.partial` 文件。
  public func isInstalled(_ engine: LocalTranscriptionEngine) -> Bool {
    guard let dir = repoDirectory(for: engine) else { return false }
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return false }

    let encoderCandidates = [
      ModelNames.CohereTranscribe.encoderV3CompiledFile,
      ModelNames.CohereTranscribe.encoderV2CompiledFile,
      ModelNames.CohereTranscribe.encoderCompiledFile,
    ]
    let decoderCandidates = [
      ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile,
      ModelNames.CohereTranscribe.decoderCacheExternalV3CompiledFile,
    ]
    let vocabFile = dir.appendingPathComponent(ModelNames.CohereTranscribe.vocab, isDirectory: false)

    let hasEncoder = encoderCandidates.contains {
      hasNonEmptyBundle(dir.appendingPathComponent($0, isDirectory: true))
    }
    let hasDecoder = decoderCandidates.contains {
      hasNonEmptyBundle(dir.appendingPathComponent($0, isDirectory: true))
    }
    guard hasEncoder,
          hasDecoder,
          hasNonEmptyFile(vocabFile)
    else { return false }

    // 有残留 .partial 说明上次下载被中断，不视为就绪。
    if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
      for case let item as URL in enumerator {
        if item.lastPathComponent.hasSuffix(".partial") {
          return false
        }
      }
    }
    return true
  }

  public func installedDiskBytes(_ engine: LocalTranscriptionEngine) -> Int64 {
    guard let dir = repoDirectory(for: engine) else { return 0 }
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: dir,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: [.skipsHiddenFiles]
    ) else { return 0 }
    var total: Int64 = 0
    for case let item as URL in enumerator {
      guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
            values.isRegularFile == true,
            let size = values.fileSize
      else { continue }
      total += Int64(size)
    }
    return total
  }

  public func download(
    _ engine: LocalTranscriptionEngine,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws {
    guard let spec = Self.descriptor(for: engine) else { return }
    try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    try await ModelHub.download(
      spec.repo,
      to: modelsDirectory,
      progressHandler: { update in
        progress?(min(1.0, max(0.0, update.fractionCompleted)))
      }
    )
    guard isInstalled(engine) else {
      throw LocalVideoTranscriptionError.modelDownloadFailed
    }
  }

  public func delete(_ engine: LocalTranscriptionEngine) {
    guard let spec = Self.descriptor(for: engine) else { return }
    ModelHub.clearCache(for: spec.repo, directory: modelsDirectory)
    // 顺手清掉空的父目录（如 cohere-transcribe-2.0-nano/）。
    if let dir = repoDirectory(for: engine) {
      let parent = dir.deletingLastPathComponent()
      if let children = try? FileManager.default.contentsOfDirectory(atPath: parent.path), children.isEmpty {
        try? FileManager.default.removeItem(at: parent)
      }
    }
  }

  private func hasNonEmptyBundle(_ bundleURL: URL) -> Bool {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir),
          isDir.boolValue
    else { return false }
    let weightFile = bundleURL.appendingPathComponent("weights/weight.bin", isDirectory: false)
    let coremlData = bundleURL.appendingPathComponent("coremldata.bin", isDirectory: false)
    return hasNonEmptyFile(weightFile) || hasNonEmptyFile(coremlData)
  }

  private func hasNonEmptyFile(_ url: URL) -> Bool {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attrs[.size] as? NSNumber
    else { return false }
    return size.int64Value > 0
  }
}

/// 缓存已加载到 ANE/CoreML 的 Cohere 权重，避免批量转写时每条视频重复编译加载。
private actor CohereLoadedModelCache {
  private var cached: (engine: LocalTranscriptionEngine, models: CoherePipeline.LoadedModels)?
  private let pipeline = CoherePipeline()

  func load(
    engine: LocalTranscriptionEngine,
    directory: URL,
    model: CohereAsrConfig.Model
  ) async throws -> (pipeline: CoherePipeline, models: CoherePipeline.LoadedModels) {
    if let cached, cached.engine == engine {
      return (pipeline, cached.models)
    }
    // 切模型前先释放旧权重，避免 Nano 与 Full 同时驻留内存。
    cached = nil
    let loaded = try await CoherePipeline.loadModels(
      encoderDir: directory,
      decoderDir: directory,
      vocabDir: directory,
      model: model,
      decoderVariant: nil,
      wordTimestamps: false
    )
    cached = (engine, loaded)
    return (pipeline, loaded)
  }

  func unload(engine: LocalTranscriptionEngine? = nil) {
    if let engine {
      if cached?.engine == engine { cached = nil }
    } else {
      cached = nil
    }
  }
}

/// Cohere Transcribe 2 CoreML 本机离线语音转写器（通过 FluidAudio 在 Apple 神经网络引擎上运行）。
public final class CohereLocalVideoTranscriber: @unchecked Sendable {
  public let modelManager: CohereLocalModelManager
  private let cache = CohereLoadedModelCache()

  public init(modelManager: CohereLocalModelManager) {
    self.modelManager = modelManager
  }

  public func unloadCachedModels(for engine: LocalTranscriptionEngine? = nil) async {
    await cache.unload(engine: engine)
  }

  public func modelState(for engine: LocalTranscriptionEngine) -> LocalSpeechModelState {
    modelManager.isInstalled(engine) ? .ready : .requiresDownload
  }

  public func downloadModel(
    for engine: LocalTranscriptionEngine,
    progress: (@Sendable (Double) -> Void)? = nil
  ) async throws {
    try await modelManager.download(engine, progress: progress)
  }

  public func deleteModel(for engine: LocalTranscriptionEngine) async {
    await cache.unload(engine: engine)
    modelManager.delete(engine)
  }

  public func transcribe(
    engine: LocalTranscriptionEngine,
    fileURL: URL,
    workspaceURL: URL,
    transcriptMode: CohereAsrConfig.TranscriptMode = .clean
  ) -> AsyncThrowingStream<LocalVideoTranscriptionEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          guard let spec = CohereLocalModelManager.descriptor(for: engine),
                let repoDir = modelManager.repoDirectory(for: engine),
                modelManager.isInstalled(engine)
          else {
            throw LocalVideoTranscriptionError.modelDownloadFailed
          }
          try AppleSpeechVideoTranscriber.validateLocalMedia(fileURL)
          try Task.checkCancellation()

          let audioURL: URL
          if ["m4a", "wav", "mp3", "aac", "flac"].contains(fileURL.pathExtension.lowercased()) {
            audioURL = fileURL
          } else {
            continuation.yield(.extractingAudio)
            audioURL = try await AppleSpeechVideoTranscriber.recognitionInputURL(
              from: fileURL,
              workspaceURL: workspaceURL,
              extractAudio: { sourceURL, destinationURL in
                try await AppleSpeechVideoTranscriber.extractAudio(from: sourceURL, workspaceURL: destinationURL)
              }
            )
          }
          try Task.checkCancellation()

          continuation.yield(.transcribing)
          let samples: [Float]
          do {
            samples = try AudioConverter().resampleAudioFile(audioURL)
          } catch {
            // 某些非标容器直读失败时先抽成标准 m4a 再重采样一次。
            if audioURL == fileURL {
              let extracted = try await AppleSpeechVideoTranscriber.extractAudio(from: fileURL, workspaceURL: workspaceURL)
              samples = try AudioConverter().resampleAudioFile(extracted)
            } else {
              throw LocalVideoTranscriptionError.audioExtractionFailed
            }
          }
          guard !samples.isEmpty else {
            throw LocalVideoTranscriptionError.emptyTranscript
          }
          try Task.checkCancellation()

          let (pipeline, loaded) = try await cache.load(
            engine: engine,
            directory: repoDir,
            model: spec.model
          )
          let ranges = CohereAudioChunker.split(samples: samples)
          let sr = Double(CohereAsrConfig.sampleRate)
          var accumulator = TimedTranscriptionAccumulator()
          var phrases: [SpeakerSegment] = []

          for range in ranges {
            try Task.checkCancellation()
            let slice = samples[range]
            if CoherePipeline.isEffectivelySilent(slice) { continue }
            let result = try await pipeline.transcribe(
              audio: Array(slice),
              models: loaded,
              language: nil,
              transcriptMode: transcriptMode
            )
            let cleaned = ChinesePunctuationSpacing.removingSpacesBeforePunctuation(
              result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard !cleaned.isEmpty else { continue }
            let startSec = Double(range.lowerBound) / sr
            let endSec = Double(range.upperBound) / sr
            let cmRange = CMTimeRange(
              start: CMTime(seconds: startSec, preferredTimescale: 1_000),
              end: CMTime(seconds: endSec, preferredTimescale: 1_000)
            )
            accumulator.merge(range: cmRange, text: cleaned, isFinal: true)
            phrases.append(SpeakerSegment(startSeconds: startSec, endSeconds: endSec, speaker: "", text: cleaned))
            let partial = accumulator.displayText
            if !partial.isEmpty {
              continuation.yield(.partial(partial))
            }
          }

          try Task.checkCancellation()
          let finalText = accumulator.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !finalText.isEmpty, !LocalTranscriptQuality.isNoSpeechArtifact(finalText) else {
            throw LocalVideoTranscriptionError.emptyTranscript
          }
          continuation.yield(.final(finalText))
          let paragraphs = accumulator.finalParagraphs
          if !paragraphs.isEmpty {
            continuation.yield(.finalParagraphs(paragraphs))
          }
          if !phrases.isEmpty {
            continuation.yield(.finalPhrases(phrases))
          }
          continuation.finish()
        } catch is CancellationError {
          continuation.finish(throwing: CancellationError())
        } catch let error as LocalVideoTranscriptionError {
          continuation.finish(throwing: error)
        } catch {
          AppLog.error(
            .media,
            "cohere_transcribe_failed",
            code: "COHERE_TRANSCRIBE_FAILED",
            ["engine": engine.rawValue, "error": String(describing: error)]
          )
          continuation.finish(throwing: LocalVideoTranscriptionError.recognitionFailed)
        }
      }
      continuation.onTermination = { @Sendable _ in task.cancel() }
    }
  }
}

/// 统一本机转写路由器：按用户设置分流至 Mac 自带语音识别或已下载的 Cohere Transcribe 2；
/// 若所选 Cohere 模型在磁盘上缺失，自动回退到 Mac 自带语音识别，不阻断手动/自动/MCP 转写队列。
public final class LocalVideoTranscriberRouter: LocalVideoTranscribing, @unchecked Sendable {
  public let apple: any LocalVideoTranscribing
  public let cohere: CohereLocalVideoTranscriber
  public let engineStore: LocalTranscriptionEngineStore

  public init(
    apple: any LocalVideoTranscribing = AppleSpeechVideoTranscriber(),
    cohere: CohereLocalVideoTranscriber,
    engineStore: LocalTranscriptionEngineStore = LocalTranscriptionEngineStore()
  ) {
    self.apple = apple
    self.cohere = cohere
    self.engineStore = engineStore
  }

  /// 当前真正会生效的引擎（选中的 Cohere 模型若被手动删掉，自动回退 Apple 听写）。
  public func resolvedEngine() -> LocalTranscriptionEngine {
    let preferred = engineStore.selectedEngine
    guard preferred.requiresDownload else { return .appleSpeech }
    if cohere.modelManager.isInstalled(preferred) {
      return preferred
    }
    AppLog.notice(
      .media,
      "local_asr_fallback_apple",
      ["preferred": preferred.rawValue]
    )
    return .appleSpeech
  }

  public func modelState(localeIdentifier: String) async -> LocalSpeechModelState {
    let active = resolvedEngine()
    if active == .appleSpeech {
      return await apple.modelState(localeIdentifier: localeIdentifier)
    }
    return cohere.modelState(for: active)
  }

  public func downloadModel(localeIdentifier: String) async throws {
    let active = resolvedEngine()
    if active == .appleSpeech {
      try await apple.downloadModel(localeIdentifier: localeIdentifier)
    } else {
      try await cohere.downloadModel(for: active)
    }
  }

  public func detectLocale(
    fileURL: URL,
    workspaceURL: URL,
    preferred: String,
    fallbacks: [String]
  ) async -> String {
    let active = resolvedEngine()
    if active == .appleSpeech {
      return await apple.detectLocale(
        fileURL: fileURL,
        workspaceURL: workspaceURL,
        preferred: preferred,
        fallbacks: fallbacks
      )
    }
    // Cohere Transcribe 2 原生自动识别 14 种语言与中英混读，无需额外探测语种。
    return preferred
  }

  public func transcribe(
    fileURL: URL,
    workspaceURL: URL,
    localeIdentifier: String
  ) -> AsyncThrowingStream<LocalVideoTranscriptionEvent, Error> {
    let active = resolvedEngine()
    if active == .appleSpeech {
      return apple.transcribe(
        fileURL: fileURL,
        workspaceURL: workspaceURL,
        localeIdentifier: localeIdentifier
      )
    }
    return cohere.transcribe(
      engine: active,
      fileURL: fileURL,
      workspaceURL: workspaceURL
    )
  }
}
