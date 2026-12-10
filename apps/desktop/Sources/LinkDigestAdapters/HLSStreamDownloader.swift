import Foundation
import LinkDigestCore

/// 使用本机 / 内置 `ffmpeg` 将点播 HLS（`.m3u8`）流无损转封装为本地 MP4。
///
/// 复用 `SafeMediaStreamDownloader.admit` 的公网 SSRF 门禁，支持 Swift Task 取消联动终止子进程，
/// 并在落盘期间轮询文件体积，防止把无限直播流当点播下载时撑爆磁盘。
public enum HLSStreamDownloader {
  public static func defaultFFmpegExecutable(
    bundleResourceURL: URL? = Bundle.main.resourceURL,
    executableURL: URL? = Bundle.main.executableURL,
    isExecutable: (URL) -> Bool = { FileManager.default.isExecutableFile(atPath: $0.path) }
  ) -> URL? {
    var candidates: [URL] = []
    if let bundleResourceURL {
      candidates.append(bundleResourceURL.appendingPathComponent("ffmpeg", isDirectory: false))
    }
    if let executableURL {
      candidates.append(
        executableURL.deletingLastPathComponent()
          .appendingPathComponent("Resources", isDirectory: true)
          .appendingPathComponent("ffmpeg", isDirectory: false)
      )
    }
    candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"))
    candidates.append(URL(fileURLWithPath: "/usr/local/bin/ffmpeg"))
    return candidates.first(where: isExecutable)
  }

  public static func buildArguments(
    inputURL: String,
    outputURL: URL,
    userAgent: String,
    referer: String?
  ) -> [String] {
    var args = [
      "-hide_banner", "-nostdin", "-y",
      // 静音：避免把带签名的 HLS 地址写进 stderr 日志。
      "-loglevel", "quiet",
    ]
    let lower = inputURL.lowercased()
    if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
      args.append(contentsOf: ["-user_agent", userAgent])
      if let referer, !referer.isEmpty {
        args.append(contentsOf: ["-headers", "Referer: \(referer)\r\n"])
      }
      args.append(contentsOf: ["-rw_timeout", "15000000"])
    }
    args.append(contentsOf: [
      "-i", inputURL,
      "-map", "0:v:0?",
      "-map", "0:a:0?",
      "-c", "copy",
      "-movflags", "+faststart",
      outputURL.path,
    ])
    return args
  }

  /// 将 `.m3u8` 无损拉流转封装到 `outputURL`，返回最终字节数。
  public static func downloadToMP4(
    from url: URL,
    to outputURL: URL,
    userAgent: String,
    referer: String?,
    byteLimit: Int,
    ffmpegURL: URL,
    admitURL: (@Sendable (URL) async throws -> Void)? = nil
  ) async throws -> Int64 {
    guard byteLimit > 0 else { throw MediaDownloadError.responseTooLarge }
    if let admitURL {
      do {
        try await admitURL(url)
      } catch is CancellationError {
        throw MediaDownloadError.cancelled
      } catch {
        throw MediaDownloadError.unsafeURL
      }
    } else if url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" {
      do {
        try await SafeMediaStreamDownloader().admit(url)
      } catch is CancellationError {
        throw MediaDownloadError.cancelled
      } catch {
        throw MediaDownloadError.unsafeURL
      }
    }

    let args = buildArguments(
      inputURL: url.isFileURL ? url.path : url.absoluteString,
      outputURL: outputURL,
      userAgent: userAgent,
      referer: referer
    )
    let box = ProcessBox()
    let limit = Int64(byteLimit)

    let monitorTask = Task.detached(priority: .utility) {
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 500_000_000)
        if Task.isCancelled { break }
        let size = Int64((try? outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if size > limit {
          box.markTooLargeAndTerminate()
          break
        }
      }
    }
    defer { monitorTask.cancel() }

    let exitStatus: Int32 = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { finished in
          continuation.resume(returning: finished.terminationStatus)
        }
        guard box.install(process) else {
          continuation.resume(throwing: MediaDownloadError.cancelled)
          return
        }
        do {
          try process.run()
        } catch {
          box.clear()
          continuation.resume(throwing: MediaDownloadError.network)
        }
      }
    } onCancel: {
      box.cancelAndTerminate()
    }

    if box.wasCancelled || Task.isCancelled {
      try? FileManager.default.removeItem(at: outputURL)
      throw MediaDownloadError.cancelled
    }
    if box.wasTooLarge {
      try? FileManager.default.removeItem(at: outputURL)
      throw MediaDownloadError.responseTooLarge
    }
    guard exitStatus == 0 else {
      try? FileManager.default.removeItem(at: outputURL)
      throw MediaDownloadError.network
    }
    let size = Int64((try? outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    guard size > 0 else {
      try? FileManager.default.removeItem(at: outputURL)
      throw MediaDownloadError.emptyBody
    }
    guard size <= limit else {
      try? FileManager.default.removeItem(at: outputURL)
      throw MediaDownloadError.responseTooLarge
    }
    return size
  }

  private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var tooLarge = false

    var wasCancelled: Bool {
      lock.lock()
      defer { lock.unlock() }
      return cancelled
    }

    var wasTooLarge: Bool {
      lock.lock()
      defer { lock.unlock() }
      return tooLarge
    }

    func install(_ proc: Process) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if cancelled || tooLarge { return false }
      process = proc
      return true
    }

    func clear() {
      lock.lock()
      process = nil
      lock.unlock()
    }

    func cancelAndTerminate() {
      lock.lock()
      cancelled = true
      let proc = process
      lock.unlock()
      if let proc, proc.isRunning { proc.terminate() }
    }

    func markTooLargeAndTerminate() {
      lock.lock()
      tooLarge = true
      let proc = process
      lock.unlock()
      if let proc, proc.isRunning { proc.terminate() }
    }
  }
}
