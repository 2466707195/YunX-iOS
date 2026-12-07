import Foundation

// MARK: - 下载错误

enum DownloadError: LocalizedError {

    /// 只拿到状态码（探测阶段，不读正文）
    case badStatus(Int)
    /// 拿到状态码 + 服务器原始应答片段（分片阶段，读了一小段正文）
    case serverRejected(code: Int, detail: String)
    case notResumable
    case noSpace(need: Int64, free: Int64)
    case cancelled
    case io(String)
    /// 分片长度不够：服务器提前断了连接
    case incomplete(expect: Int64, got: Int64)
    case empty

    /// 这些状态码值得重试：CDN 边缘节点抽风、风控临时限流、直链签名抖动。
    /// ★ 412 是各平台 CDN 最爱的「风控/限流」状态码（B 站、快手、夸克都会用它），
    ///   同一时刻换个连接、换台边缘节点往往就通了，所以必须重试而不是直接判失败。
    static let retryableCodes: Set<Int> = [403, 408, 412, 416, 425, 429, 500, 502, 503, 504, 520, 521, 522, 524]

    /// 限流类：需要**降低并发**，光重试不够
    static let throttleCodes: Set<Int> = [403, 412, 429, 503]

    var statusCode: Int? {
        switch self {
        case .badStatus(let code): return code
        case .serverRejected(let code, _): return code
        default: return nil
        }
    }

    /// 重试有没有意义
    var isRetryable: Bool {
        if let code = statusCode { return Self.retryableCodes.contains(code) }
        switch self {
        // 网络层中断、超时、长度不够：换条连接基本能救回来
        case .io, .incomplete: return true
        default: return false
        }
    }

    /// 是不是「被限流」——命中时要把并发降下来
    var isThrottled: Bool {
        guard let code = statusCode else { return false }
        return Self.throttleCodes.contains(code)
    }

    var errorDescription: String? {
        switch self {
        case .badStatus(let code):
            return Self.describe(code: code, detail: "")
        case .serverRejected(let code, let detail):
            return Self.describe(code: code, detail: detail)
        case .notResumable:
            return "该直链不支持分片，已回退单线程下载"
        case .noSpace(let need, let free):
            let n = ByteCountFormatter.string(fromByteCount: need, countStyle: .file)
            let f = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
            return "存储空间不足：需要约 \(n)，剩余 \(f)"
        case .cancelled:
            return "已取消"
        case .io(let detail):
            return "写入失败：\(detail)"
        case .incomplete(let expect, let got):
            let e = ByteCountFormatter.string(fromByteCount: expect, countStyle: .file)
            let g = ByteCountFormatter.string(fromByteCount: got, countStyle: .file)
            return "连接被提前断开（分片只下到 \(g) / \(e)）"
        case .empty:
            return "服务器返回了空内容"
        }
    }

    /// 把 HTTP 状态码翻成用户能看懂的下一步动作。
    private static func describe(code: Int, detail: String) -> String {
        let tail = detail.isEmpty ? "" : "（服务器原文：\(detail)）"
        switch code {
        case 401, 403:
            return "直链被拒绝（\(code)），通常是登录态过期或防盗链校验失败；请到「账号」页重新登录后再解析\(tail)"
        case 404, 410:
            return "直链已失效（\(code)），请回到解析页重新点一次下载\(tail)"
        case 412:
            return "直链签名被拒（412）：要么是网盘直链过期（有效期通常十几分钟），要么是并发过高被 CDN 风控。已自动降速重试；仍失败请回到解析页重新取一次直链\(tail)"
        case 416:
            return "分片区间不被接受（416），已尝试重算区间\(tail)"
        case 429:
            return "请求过于频繁被限流（429），已自动降速\(tail)"
        case 500...599:
            return "服务器临时故障（\(code)），已自动重试\(tail)"
        default:
            return "服务器返回 \(code)，直链可能已过期（网盘直链通常只有 15~30 分钟有效期）\(tail)"
        }
    }
}

// MARK: - 分片规划

struct ChunkRange: Equatable {

    let index: Int
    let offset: Int64
    let length: Int64

    var end: Int64 { offset + length - 1 }
}

/// 探测结果：总大小 + 是否支持 Range。
struct RangeProbe {

    let totalSize: Int64
    let supportsRange: Bool
    let finalURL: String
    let contentType: String
}

// MARK: - 并发闸门

/// 自适应并发闸门。
///
/// 为什么需要它：抖音/快手/B 站的 CDN 在同一个 IP 上开 16 条 Range 连接时，
/// 边缘节点会直接拿 412/429 回你——这不是直链坏了，是「你太快了」。
/// 正确做法是**降并发重试**，而不是整条任务判失败：
/// - 命中限流 → 并发腰斩（最低 1 条）；
/// - 连续若干个分片顺利下完 → 每次 +1 缓慢回升，别一上来又炸。
final class ConcurrencyGovernor {

    private let lock = NSLock()
    private let maxCap: Int
    private var cap: Int
    private var successStreak = 0

    init(maxCap: Int) {
        self.maxCap = max(1, maxCap)
        self.cap = self.maxCap
    }

    /// 当前允许同时在跑的分片数
    var limit: Int {
        lock.lock()
        defer { lock.unlock() }
        return cap
    }

    /// 命中限流：并发腰斩
    func slowDown() {
        lock.lock()
        cap = max(1, cap / 2)
        successStreak = 0
        lock.unlock()
    }

    /// 顺利下完一片：攒够 4 片回升 1 条
    func speedUp() {
        lock.lock()
        successStreak += 1
        if successStreak >= 4 {
            successStreak = 0
            cap = min(maxCap, cap + 1)
        }
        lock.unlock()
    }
}

// MARK: - 重试策略

/// 单片重试策略：指数退避 + 抖动，避免多片同时重试又撞在一起。
struct RetryPolicy {

    var attempts: Int = 4
    var baseDelay: TimeInterval = 0.6
    var maxDelay: TimeInterval = 6

    static let `default` = RetryPolicy()

    func delay(forAttempt attempt: Int, throttled: Bool) -> TimeInterval {
        let growth = baseDelay * pow(2, Double(max(0, attempt - 1)))
        // 被限流时等更久，让节点的限流窗口过去
        let scaled = throttled ? growth * 2.5 : growth
        let capped = min(maxDelay, scaled)
        // ±30% 抖动
        let jitter = Double.random(in: 0.7...1.3)
        return max(0.2, capped * jitter)
    }
}

// MARK: - 分片下载器

/// Range 分片并发 + 断点续传 + 自适应重试。
///
/// 工作方式（与上游 `ChunkDownloader` 的关键行为一致）：
/// 1. `probe`：用 `Range: bytes=0-0` 探一次，拿 `Content-Range` 里的总大小，并确认服务器支持分片；
/// 2. `plan`：把文件均分成 N 片（N = 平台线程设置），**规划只依赖总大小与 N**，
///    所以进程被杀之后能算出完全一样的切片，已下载的分片不会重下；
/// 3. 每片独立下载到分片临时文件 → 按偏移写入预分配的 `.part` 文件 → 删临时文件；
///    中途取消时临时文件留在原地，下次从它的长度接着要 Range；
/// 4. 全部完成后 `.part` 直接改名成成品，**不需要再合并一遍**（省一次全量磁盘拷贝）。
///
/// ★ 单片失败不再直接毁掉整个任务：先就地重试；命中 412/429 这类风控码时
///   同时把并发降下来（见 `ConcurrencyGovernor`），绝大多数「下载到一半报 412」
///   都是并发过高被 CDN 边缘节点拦下的，降速后能自己走完。
final class RangeDownloader {

    private let lock = NSLock()
    private var activeFetchers: [UUID: ChunkFetcher] = [:]
    private var cancelled = false
    private let retryPolicy = RetryPolicy.default

    // MARK: 探测

    /// 用 `Range: bytes=0-0` 探一次。
    ///
    /// ★ 必须「拿到响应头就掐断」：如果服务器**不支持** Range，它会无视 Range 头返回 200 +
    ///   整个文件，用 `data(for:)` 会把 13 GB 全塞进内存直接 OOM。所以这里用 delegate
    ///   在 `didReceive response` 里读完头部立刻 `completionHandler(.cancel)`。
    func probe(url: String, headers: [String: String]) async throws -> RangeProbe {
        var attempt = 0
        var lastError: Error = DownloadError.empty
        while attempt <= retryPolicy.attempts {
            if isCancelled() { throw DownloadError.cancelled }
            do {
                return try await RangeProber().run(url: url, headers: headers)
            } catch {
                lastError = error
                guard attempt < retryPolicy.attempts,
                      let downloadError = error as? DownloadError,
                      downloadError.isRetryable || downloadError.isThrottled else { throw error }
                attempt += 1
                let wait = retryPolicy.delay(forAttempt: attempt, throttled: downloadError.isThrottled)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        throw lastError
    }

    // MARK: 分片规划

    static func plan(totalSize: Int64, chunkCount: Int, minChunkBytes: Int64) -> [ChunkRange] {
        guard totalSize > 0 else { return [] }
        let minBytes = max(1, minChunkBytes)
        var count = max(1, chunkCount)
        let maxBySize = Int(max(1, totalSize / minBytes))
        count = min(count, maxBySize)
        guard count > 0 else { return [] }
        let base = totalSize / Int64(count)
        var ranges: [ChunkRange] = []
        var offset: Int64 = 0
        for index in 0..<count {
            let length = index == count - 1 ? totalSize - offset : base
            ranges.append(ChunkRange(index: index, offset: offset, length: length))
            offset += length
        }
        return ranges
    }

    // MARK: 下载

    /// - Parameters:
    ///   - partURL: 预分配的半成品文件
    ///   - completedChunks: 已下完的分片下标（断点续传的账本）
    ///   - parallelism: 同时开几条连接（不超过分片数），运行中会被自适应闸门压低
    func download(
        url: String,
        headers: [String: String],
        totalSize: Int64,
        chunkCount: Int,
        minChunkBytes: Int64,
        partURL: URL,
        taskID: UUID,
        completedChunks: Set<Int>,
        parallelism: Int,
        onProgress: @escaping (Int, Int64) -> Void,
        onChunkCompleted: @escaping (Int) -> Void,
        isCancelled: @escaping () -> Bool
    ) async throws {
        let ranges = Self.plan(totalSize: totalSize, chunkCount: chunkCount, minChunkBytes: minChunkBytes)
        guard !ranges.isEmpty else { throw DownloadError.empty }
        try preparePart(partURL, size: totalSize)

        let pending = ranges.filter { !completedChunks.contains($0.index) }
        guard !pending.isEmpty else { return }

        // 已存在的分片临时文件说明上次是在这一片里被中断的，先把进度报上去
        for range in pending {
            let existing = fileSize(DownloadStore.shared.chunkURL(for: taskID, index: range.index))
            if existing > 0 { onProgress(range.index, min(existing, range.length)) }
        }

        let governor = ConcurrencyGovernor(maxCap: max(1, min(parallelism, pending.count)))
        let policy = retryPolicy

        try await withThrowingTaskGroup(of: Void.self) { group in
            var cursor = 0
            var running = 0
            while cursor < pending.count && running < governor.limit {
                let range = pending[cursor]
                cursor += 1
                running += 1
                group.addTask { [weak self] in
                    guard let self else { return }
                    try await self.fetchChunk(
                        range: range,
                        url: url,
                        headers: headers,
                        partURL: partURL,
                        taskID: taskID,
                        policy: policy,
                        governor: governor,
                        onProgress: onProgress,
                        onChunkCompleted: onChunkCompleted,
                        isCancelled: isCancelled
                    )
                }
            }
            while running > 0 {
                _ = try await group.next()
                running -= 1
                // 闸门被压低时不再补新片，等前面几片收尾
                guard cursor < pending.count, running < governor.limit else { continue }
                let range = pending[cursor]
                cursor += 1
                running += 1
                group.addTask { [weak self] in
                    guard let self else { return }
                    try await self.fetchChunk(
                        range: range,
                        url: url,
                        headers: headers,
                        partURL: partURL,
                        taskID: taskID,
                        policy: policy,
                        governor: governor,
                        onProgress: onProgress,
                        onChunkCompleted: onChunkCompleted,
                        isCancelled: isCancelled
                    )
                }
            }
        }
    }

    /// 取消所有在途连接（暂停时调用，让 `download` 尽快抛出 `.cancelled`）
    func cancel() {
        lock.lock()
        cancelled = true
        let fetchers = Array(activeFetchers.values)
        lock.unlock()
        for fetcher in fetchers { fetcher.cancel() }
    }

    private func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    // MARK: 单片

    private func fetchChunk(
        range: ChunkRange,
        url: String,
        headers: [String: String],
        partURL: URL,
        taskID: UUID,
        policy: RetryPolicy,
        governor: ConcurrencyGovernor,
        onProgress: @escaping (Int, Int64) -> Void,
        onChunkCompleted: @escaping (Int) -> Void,
        isCancelled: @escaping () -> Bool
    ) async throws {
        let chunkURL = DownloadStore.shared.chunkURL(for: taskID, index: range.index)

        for attempt in 0...policy.attempts {
            if isCancelled() || Task.isCancelled { throw DownloadError.cancelled }

            // 每一轮都重新读账本：重试时要从已经落盘的长度接着要 Range
            var existing = fileSize(chunkURL)
            if existing > range.length {
                existing = 0
                try? FileManager.default.removeItem(at: chunkURL)
            }
            if existing == range.length {
                onProgress(range.index, range.length)
                onChunkCompleted(range.index)
                return
            }

            do {
                try await fetchOnce(
                    range: range,
                    existing: existing,
                    url: url,
                    headers: headers,
                    chunkURL: chunkURL,
                    taskID: taskID,
                    onProgress: onProgress
                )
                try copyChunk(chunkURL, to: partURL, at: range.offset)
                try? FileManager.default.removeItem(at: chunkURL)
                governor.speedUp()
                onProgress(range.index, range.length)
                onChunkCompleted(range.index)
                return
            } catch {
                if Task.isCancelled || isCancelled() { throw DownloadError.cancelled }
                let downloadError = error as? DownloadError
                if let downloadError, case .cancelled = downloadError { throw DownloadError.cancelled }

                let retryable = downloadError?.isRetryable ?? false
                let throttled = downloadError?.isThrottled ?? false
                // 最后一行必须抛出去，没有「跳出循环再统一抛」这种说法
                guard retryable, attempt < policy.attempts else { throw error }

                if throttled { governor.slowDown() }
                let wait = policy.delay(forAttempt: attempt + 1, throttled: throttled)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        // for 循环正常走完意味着所有尝试都失败且最后一轮没有抛错（理论上不会发生）
        throw DownloadError.empty
    }

    /// 单次抓取：从 `existing` 续到 `range.end`，落盘后校验长度。
    private func fetchOnce(
        range: ChunkRange,
        existing: Int64,
        url: String,
        headers: [String: String],
        chunkURL: URL,
        taskID: UUID,
        onProgress: @escaping (Int, Int64) -> Void
    ) async throws {
        guard let target = URL(string: url) else { throw DownloadError.io("直链不合法") }
        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.timeoutInterval = 60
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("bytes=\(range.offset + existing)-\(range.end)", forHTTPHeaderField: "Range")

        let fetcherID = UUID()
        let fetcher = ChunkFetcher(scratchURL: chunkURL, existingBytes: existing) { bytes in
            onProgress(range.index, min(range.length, existing + bytes))
        }
        lock.lock()
        if cancelled {
            lock.unlock()
            throw DownloadError.cancelled
        }
        activeFetchers[fetcherID] = fetcher
        lock.unlock()

        defer {
            lock.lock()
            activeFetchers[fetcherID] = nil
            lock.unlock()
        }

        _ = try await fetcher.run(request: request)

        // 服务器可能在 Content-Length 承诺之后提前掐断，长度对不上就不算成功
        let got = fileSize(chunkURL)
        if got < range.length {
            throw DownloadError.incomplete(expect: range.length, got: got)
        }
    }

    // MARK: 文件操作

    private func preparePart(_ url: URL, size: Int64) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            guard manager.createFile(atPath: url.path, contents: nil) else {
                throw DownloadError.io("无法创建半成品文件")
            }
            let free = StoragePaths.freeSpace()
            if free > 0 && size > free {
                try? manager.removeItem(at: url)
                throw DownloadError.noSpace(need: size, free: free)
            }
        }
        let current = fileSize(url)
        if current < size {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
    }

    private func copyChunk(_ source: URL, to destination: URL, at offset: Int64) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seek(toOffset: UInt64(offset))
        while true {
            guard let data = try reader.read(upToCount: 1 << 20), !data.isEmpty else { break }
            try writer.write(contentsOf: data)
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }
}

// MARK: - 单分片抓取

/// 一个分片 = 一个 `URLSessionDownloadTask`。
///
/// 为什么用 downloadTask 而不是 `data(for:)`：13 GB 的文件不能进内存；
/// downloadTask 由系统直接落盘，内存占用恒定。
/// 进度靠 `didWriteData` 回调（这是唯一能在下载过程中拿到字节数的路径）。
final class ChunkFetcher: NSObject, URLSessionDownloadDelegate {

    private let scratchURL: URL
    private let existingBytes: Int64
    private let onProgress: (Int64) -> Void

    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var movedURL: URL?
    private var failure: Error?
    private var finished = false
    private let lock = NSLock()

    init(scratchURL: URL, existingBytes: Int64, onProgress: @escaping (Int64) -> Void) {
        self.scratchURL = scratchURL
        self.existingBytes = existingBytes
        self.onProgress = onProgress
        super.init()
    }

    /// 下载成功后，分片内容会**追加**到 `scratchURL`（断点续传复用它）
    func run(request: URLRequest) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            config.httpShouldSetCookies = false
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.downloadTask(with: request)
            self.task = task
            task.resume()
        }
        return scratchURL
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        finish(error: DownloadError.cancelled)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            // 错误响应体本身通常就是答案（"Precondition Failed"、"请求被拦截"…），截一段带出去
            failure = DownloadError.serverRejected(
                code: http.statusCode,
                detail: Self.snippet(at: location)
            )
            return
        }
        let manager = FileManager.default
        do {
            // 系统给的临时文件在本次回调返回后就会被删，必须立刻搬走
            let staged = scratchURL.appendingPathExtension("incoming")
            if manager.fileExists(atPath: staged.path) { try? manager.removeItem(at: staged) }
            do {
                try manager.moveItem(at: location, to: staged)
            } catch {
                // 跨卷时 move 会失败，退回复制
                try manager.copyItem(at: location, to: staged)
            }

            if existingBytes > 0, manager.fileExists(atPath: scratchURL.path) {
                // 续传：把新下的字节追加到已有分片后面
                let writer = try FileHandle(forWritingTo: scratchURL)
                defer { try? writer.close() }
                _ = try writer.seekToEnd()
                let reader = try FileHandle(forReadingFrom: staged)
                defer { try? reader.close() }
                while true {
                    guard let data = try reader.read(upToCount: 1 << 20), !data.isEmpty else { break }
                    try writer.write(contentsOf: data)
                }
                try? manager.removeItem(at: staged)
            } else {
                if manager.fileExists(atPath: scratchURL.path) { try? manager.removeItem(at: scratchURL) }
                try manager.moveItem(at: staged, to: scratchURL)
            }
            movedURL = scratchURL
        } catch {
            failure = DownloadError.io(error.localizedDescription)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error: error)
    }

    /// 从错误响应体里截一小段可读文本（最多 180 字），用于把「为什么 412」告诉用户。
    private static func snippet(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 2048)) ?? Data()
        guard !data.isEmpty else { return "" }
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = text.split(separator: " ").joined(separator: " ")
        return String(cleaned.prefix(180))
    }

    // MARK: 收尾

    private func finish(error: Error?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()

        session?.finishTasksAndInvalidate()

        if let error {
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled {
                continuation?.resume(throwing: DownloadError.cancelled)
            } else {
                continuation?.resume(throwing: DownloadError.io(error.localizedDescription))
            }
            return
        }
        if let failure {
            continuation?.resume(throwing: failure)
            return
        }
        if movedURL != nil {
            continuation?.resume(returning: ())
            return
        }
        continuation?.resume(throwing: DownloadError.empty)
    }
}

// MARK: - 大小探测

/// 只读响应头、不读正文的探测会话。
final class RangeProber: NSObject, URLSessionDataDelegate {

    private var continuation: CheckedContinuation<RangeProbe, Error>?
    private var session: URLSession?
    private var result: RangeProbe?
    private var statusError: Error?
    private var finished = false
    private let lock = NSLock()

    func run(url: String, headers: [String: String]) async throws -> RangeProbe {
        guard let target = URL(string: url) else { throw DownloadError.io("直链不合法") }
        var request = URLRequest(url: target)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 40
            config.httpShouldSetCookies = false
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let contentLength = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            let finalURL = http.url?.absoluteString ?? dataTask.originalRequest?.url?.absoluteString ?? ""
            if let groups = RegexUtil.match("bytes\\s+(\\d+)-(\\d+)/(\\d+|\\*)", in: contentRange),
               groups.count > 3,
               let total = Int64(groups[3]),
               total > 0 {
                result = RangeProbe(
                    totalSize: total,
                    supportsRange: true,
                    finalURL: finalURL,
                    contentType: contentType
                )
            } else if http.statusCode == 200 && contentLength > 0 {
                // 服务器无视了 Range：只能单线程整文件下载
                result = RangeProbe(
                    totalSize: contentLength,
                    supportsRange: false,
                    finalURL: finalURL,
                    contentType: contentType
                )
            } else {
                statusError = DownloadError.badStatus(http.statusCode)
            }
        } else {
            statusError = DownloadError.empty
        }
        // 头部信息已经够用，正文一个字节都不收
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish()
    }

    private func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let probe = result
        let failure = statusError
        lock.unlock()

        session?.finishTasksAndInvalidate()

        if let probe = probe {
            continuation?.resume(returning: probe)
        } else {
            continuation?.resume(throwing: failure ?? DownloadError.empty)
        }
    }
}
