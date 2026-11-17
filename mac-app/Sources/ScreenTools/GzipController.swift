import AppKit

/// App-owned draft and bounded local history. Parsing never reads a device or logs body text.
@MainActor
final class GzipController: ObservableObject {
    typealias Engine = @Sendable (String, GzipInputFormat, GzipLimits) async throws -> GzipResult

    @Published var input = "" { didSet { if input != oldValue { invalidate() } } }
    @Published var format = GzipInputFormat.automatic { didSet { if format != oldValue { invalidate() } } }
    @Published var showFormatted = true
    @Published private(set) var result: GzipResult?
    @Published private(set) var isBusy = false
    @Published private(set) var lastError: String?
    @Published private(set) var status: String?

    @Published private(set) var history: [WSSHistoryItem] = []
    @Published private(set) var historyMessage: String?
    @Published private(set) var isHistoryLoading = false

    @Published private(set) var isTerminating = false
    private var terminationTask: Task<Void, Never>?
    private let historyStore: any WSSHistoryStorage
    private var hasRequestedHistory = false
    private var historyTail: Task<Void, Never>?
    private var historyEpoch: UInt64 = 0
    private var restoreWorker: Task<WSSHistorySnapshot, Error>?
    private let pasteboard: TextPasteboard
    private let limits: GzipLimits
    private let engine: Engine
    private var request: UInt64 = 0
    private var worker: Task<GzipResult, Error>?

    init(pasteboard: TextPasteboard? = nil, limits: GzipLimits = GzipLimits(), engine: Engine? = nil, historyStore: (any WSSHistoryStorage)? = nil) {
        self.pasteboard = pasteboard ?? MacTextPasteboard()
        self.historyStore = historyStore ?? WSSHistoryStore(limits: limits)
        self.limits = limits
        self.engine = engine ?? { input, format, limits in
            try GzipParser.parse(input, format: format, limits: limits,
                                 checkCancellation: { try Task.checkCancellation() })
        }
    }

    deinit { worker?.cancel(); restoreWorker?.cancel() }

    var canClearHistory: Bool { !isHistoryLoading }

    var displayedText: String {
        guard let result else { return "" }
        return showFormatted ? result.formattedText ?? result.rawText : result.rawText
    }

    var integrityLabel: String {
        guard let result else { return "" }
        switch result.integrity {
        case .complete: return "完整 GZIP · 尾部校验通过"
        case .incomplete: return "GZIP 未结束 · 完整性未验证"
        case .uncompressed: return "未压缩 JSON"
        }
    }

    /// The returned task observes completion; the owned worker is cancelled explicitly.
    @discardableResult
    func parse() -> Task<Void, Never>? {
        guard !isBusy, !isTerminating else { return nil }
        invalidate()
        let id = request
        let snapshot = input
        let format = format
        let limits = limits
        let engine = engine
        isBusy = true
        status = "正在解析…"
        let task = Task.detached(priority: .userInitiated) { try await engine(snapshot, format, limits) }
        worker = task
        return Task { [weak self] in
            let outcome = await task.result
            guard let self, self.request == id else { return }
            self.worker = nil
            self.isBusy = false
            switch outcome {
            case .success(let result):
                self.result = result
                self.showFormatted = result.formattedText != nil
                self.status = "解析完成"
                await self.enqueueHistory { try await $0.save(input: snapshot, format: format, result: result, at: Date()) }.value
            case .failure(is CancellationError): self.status = "已取消"
            case .failure(let error):
                self.lastError = error.localizedDescription
                self.status = nil
            }
        }
    }

    func cancel() {
        invalidate()
        status = "已取消"
    }

    func clear() {
        input = ""
        invalidate()
        status = "已清空"
    }

    func readClipboard() {
        do {
            guard let text = try pasteboard.readText() else { throw ClipboardFailure.noText }
            guard text.utf8.count <= limits.inputBytes else { throw GzipFailure("剪贴板文本超过输入上限（\(limits.inputBytes) 字节）；原输入已保留") }
            input = text
            lastError = nil
            status = "已读取剪贴板，点击解析查看结果"
        } catch { lastError = error.localizedDescription }
    }

    func copyResult() {
        guard result != nil else { return }
        do {
            try pasteboard.writeText(displayedText)
            lastError = nil
            status = "已复制当前显示的结果"
        } catch { lastError = error.localizedDescription }
    }

    /// Called on page appearance. The app-owned controller keeps the cache across views.
    @discardableResult
    func loadHistoryIfNeeded() -> Task<Void, Never>? {
        guard !hasRequestedHistory, !isTerminating else { return nil }
        return retryHistoryLoad()
    }

    /// An explicit retry is available after IO warnings; appearances never retry on their own.
    @discardableResult
    func retryHistoryLoad() -> Task<Void, Never> {
        guard !isTerminating else { return Task {} }
        if isHistoryLoading, let pending = historyTail { return pending }
        isHistoryLoading = true
        return enqueueHistory(endsLoading: true) { try await $0.list() }
    }

    func waitForHistory() async { await historyTail?.value }

    @discardableResult
    func clearHistory() -> Task<Void, Never> {
        guard !isTerminating else { return Task {} }
        historyEpoch &+= 1
        isHistoryLoading = true
        return enqueueHistory(endsLoading: true) { try await $0.clear() }
    }

    /// All index mutations are ordered, even when an earlier save is still on disk.
    @discardableResult
    private func enqueueHistory(endsLoading: Bool = false, _ operation: @escaping @Sendable (any WSSHistoryStorage) async throws -> WSSHistoryListing) -> Task<Void, Never> {
        // Set before starting the task: repeated appearances cannot queue another load.
        // Save/clear also return a full listing, so they populate the same cache.
        hasRequestedHistory = true
        let previous = historyTail
        let store = historyStore
        let epoch = historyEpoch
        let task = Task { [weak self] in
            await previous?.value
            let outcome: Result<WSSHistoryListing, Error>
            do { outcome = .success(try await operation(store)) }
            catch { outcome = .failure(error) }
            guard let self, self.historyEpoch == epoch else { return }
            // A save ahead of a queued read must not end that read's loading UI.
            if endsLoading { self.isHistoryLoading = false }
            switch outcome {
            case .success(let listing):
                self.history = listing.items
                self.historyMessage = listing.warning
            case .failure(let error):
                self.historyMessage = "历史记录操作失败：\(error.localizedDescription)"
            }
        }
        historyTail = task
        return task
    }

    @discardableResult
    func restoreHistory(_ id: UUID) -> Task<Void, Never> {
        guard !isTerminating else { return Task {} }
        stopWork()
        let generation = request
        let store = historyStore
        let pending = historyTail
        let limits = limits
        isBusy = true
        status = "正在恢复记录…"
        lastError = nil
        let task = Task.detached(priority: .userInitiated) {
            await pending?.value
            try Task.checkCancellation()
            let snapshot = try await store.load(id)
            try Task.checkCancellation()
            let raw = snapshot.result
            var formatted: String?
            var warnings = raw.warnings
            do {
                formatted = try LosslessJSON.format(raw.rawText, limits: limits, checkCancellation: { try Task.checkCancellation() })
            } catch is LosslessJSON.InvalidJSON {
                // Compressed text need not be JSON.
            } catch let failure as LosslessJSON.LimitFailure {
                let warning = failure.message + "；已保留原文。"
                if !warnings.contains(warning) { warnings.append(warning) }
            }
            try Task.checkCancellation()
            return WSSHistorySnapshot(input: snapshot.input, format: snapshot.format,
                result: GzipResult(rawText: raw.rawText, formattedText: formatted, source: raw.source,
                                   inputBytes: raw.inputBytes, outputBytes: raw.outputBytes, gzipOffset: raw.gzipOffset,
                                   integrity: raw.integrity, warnings: warnings))
        }
        restoreWorker = task
        return Task { [weak self] in
            let outcome = await task.result
            guard let self, self.request == generation else { return }
            self.restoreWorker = nil
            self.isBusy = false
            switch outcome {
            case .success(let snapshot):
                self.input = snapshot.input
                self.format = snapshot.format
                self.result = snapshot.result
                self.showFormatted = snapshot.result.formattedText != nil
                self.historyMessage = nil
                self.status = "已恢复历史记录"
            case .failure(is CancellationError): self.status = "已取消"
            case .failure(let error):
                self.historyMessage = "无法恢复记录：\(error.localizedDescription)"
                self.status = nil
            }
        }
    }

    /// Reject new work and drain only accepted history operations before normal quit.
    func prepareForTermination() -> Task<Void, Never> {
        if let terminationTask { return terminationTask }
        isTerminating = true
        cancel()
        let pending = historyTail
        let task = Task { if let pending { await pending.value } }
        terminationTask = task
        return task
    }

    private func stopWork() {
        request &+= 1
        worker?.cancel()
        restoreWorker?.cancel()
        worker = nil
        restoreWorker = nil
        isBusy = false
    }

    private func invalidate() {
        stopWork()
        result = nil
        lastError = nil
        status = nil
    }
}
