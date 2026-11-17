import AppKit

/// App-owned, memory-only draft. Parsing never reads a device or writes body text to logs.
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

    private let pasteboard: TextPasteboard
    private let limits: GzipLimits
    private let engine: Engine
    private var request: UInt64 = 0
    private var worker: Task<GzipResult, Error>?

    init(pasteboard: TextPasteboard? = nil, limits: GzipLimits = GzipLimits(), engine: Engine? = nil) {
        self.pasteboard = pasteboard ?? MacTextPasteboard()
        self.limits = limits
        self.engine = engine ?? { input, format, limits in
            try GzipParser.parse(input, format: format, limits: limits,
                                 checkCancellation: { try Task.checkCancellation() })
        }
    }

    deinit { worker?.cancel() }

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
        guard !isBusy else { return nil }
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

    private func invalidate() {
        request &+= 1
        worker?.cancel()
        worker = nil
        isBusy = false
        result = nil
        lastError = nil
        status = nil
    }
}
