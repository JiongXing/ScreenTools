import Foundation

struct WSSHistoryItem: Identifiable, Codable, Sendable {
    let id: UUID
    let date: Date
    let preview: String
    let format: GzipInputFormat
    let source: GzipInputFormat
    let inputTextBytes: Int
    let inputBytes: Int
    let outputBytes: Int
    let gzipOffset: Int?
    let integrity: GzipResult.Integrity
    let warnings: [String]
}

struct WSSHistoryListing: Sendable {
    let items: [WSSHistoryItem]
    let warning: String?
}

struct WSSHistorySnapshot: Sendable {
    let input: String
    let format: GzipInputFormat
    let result: GzipResult
}

/// Async boundary used by the controller to order IO independently of its UI lifecycle.
protocol WSSHistoryStorage: Sendable {
    func list() async throws -> WSSHistoryListing
    func save(input: String, format: GzipInputFormat, result: GzipResult, at date: Date) async throws -> WSSHistoryListing
    func load(_ id: UUID) async throws -> WSSHistorySnapshot
    func clear() async throws -> WSSHistoryListing
}

/// Listing reads metadata only; the controller starts it on first page appearance.
/// Body IO stays off the main actor.
actor WSSHistoryStore: WSSHistoryStorage {
    private struct Index: Codable {
        var version = 1
        let items: [WSSHistoryItem]
    }
    private let directory: URL
    private let limits: GzipLimits
    private let fm = FileManager.default
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenTools/WSSHistory", isDirectory: true), limits: GzipLimits = GzipLimits()) {
        self.directory = directory
        self.limits = limits
    }

    func list() throws -> WSSHistoryListing {
        guard fm.fileExists(atPath: indexURL.path) else { return WSSHistoryListing(items: [], warning: nil) }
        do {
            let data = try readFile(indexURL, maximum: 128 * 1024)
            let index = try JSONDecoder().decode(Index.self, from: data)
            guard index.version == 1, index.items.count <= 5 else { throw GzipFailure("无效历史索引") }
            var seen = Set<UUID>()
            let items = index.items.filter { item in
                guard seen.insert(item.id).inserted,
                      item.inputTextBytes >= 0, item.inputTextBytes <= limits.inputBytes,
                      item.inputBytes >= 0, item.inputBytes <= limits.inputBytes,
                      item.outputBytes >= 0, item.outputBytes <= limits.outputBytes,
                      item.preview.utf8.count <= 512,
                      item.warnings.count <= 16,
                      item.warnings.allSatisfy({ $0.utf8.count <= 4096 }),
                      item.date.timeIntervalSince1970.isFinite,
                      item.gzipOffset.map({ $0 >= 0 && $0 <= item.inputBytes }) ?? true else { return false }
                return validBody(item.id, "input.txt", size: item.inputTextBytes) && validBody(item.id, "output.txt", size: item.outputBytes)
            }
            return WSSHistoryListing(items: items, warning: items.count == index.items.count ? nil : "部分历史记录缺失或损坏，已忽略")
        } catch {
            return WSSHistoryListing(items: [], warning: "无法读取历史索引：\(error.localizedDescription)")
        }
    }

    func save(input: String, format: GzipInputFormat, result: GzipResult, at date: Date = Date()) throws -> WSSHistoryListing {
        guard input.utf8.count <= limits.inputBytes, result.rawText.utf8.count <= limits.outputBytes else {
            throw GzipFailure("记录超过历史存储上限")
        }
        let previous = try list()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let target = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let staging = directory.appendingPathComponent(".pending-\(id.uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            try Data(input.utf8).write(to: staging.appendingPathComponent("input.txt"), options: .atomic)
            try Data(result.rawText.utf8).write(to: staging.appendingPathComponent("output.txt"), options: .atomic)
            try fm.moveItem(at: staging, to: target)
            // A Character may contain arbitrarily many scalars. Bound UTF-8 too,
            // including a single oversized grapheme, so our own index stays readable.
            var prefix = ""
            var previewBytes = 0
            for scalar in result.rawText.prefix(80).unicodeScalars {
                let bytes = scalar.utf8.count
                guard previewBytes + bytes <= 320 else { break }
                prefix.unicodeScalars.append(scalar)
                previewBytes += bytes
            }
            let preview = prefix.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            let item = WSSHistoryItem(id: id, date: date, preview: preview, format: format, source: result.source,
                                      inputTextBytes: input.utf8.count, inputBytes: result.inputBytes, outputBytes: result.rawText.utf8.count,
                                      gzipOffset: result.gzipOffset, integrity: result.integrity, warnings: result.warnings)
            let items = [item] + previous.items.prefix(4)
            try writeIndex(items)
            return WSSHistoryListing(items: items, warning: cleanup(keeping: Set(items.map(\.id))) ?? previous.warning)
        } catch {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: target)
            throw error
        }
    }

    func load(_ id: UUID) throws -> WSSHistorySnapshot {
        guard let item = try list().items.first(where: { $0.id == id }) else { throw GzipFailure("历史记录不存在或已损坏") }
        let folder = directory.appendingPathComponent(id.uuidString)
        let inputData = try readFile(folder.appendingPathComponent("input.txt"), maximum: limits.inputBytes)
        let outputData = try readFile(folder.appendingPathComponent("output.txt"), maximum: limits.outputBytes)
        guard inputData.count == item.inputTextBytes, outputData.count == item.outputBytes,
              let input = String(data: inputData, encoding: .utf8), let output = String(data: outputData, encoding: .utf8) else {
            throw GzipFailure("历史正文已损坏；当前内容已保留")
        }
        return WSSHistorySnapshot(input: input, format: item.format,
            result: GzipResult(rawText: output, formattedText: nil, source: item.source, inputBytes: item.inputBytes,
                               outputBytes: item.outputBytes, gzipOffset: item.gzipOffset, integrity: item.integrity, warnings: item.warnings))
    }

    func clear() throws -> WSSHistoryListing {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try writeIndex([])
        return WSSHistoryListing(items: [], warning: cleanup(keeping: []))
    }

    private func writeIndex(_ items: [WSSHistoryItem]) throws {
        let data = try JSONEncoder().encode(Index(items: items))
        guard data.count <= 128 * 1024 else { throw GzipFailure("历史索引超过上限") }
        try data.write(to: indexURL, options: .atomic)
    }

    private func validBody(_ id: UUID, _ name: String, size: Int) -> Bool {
        let folder = directory.appendingPathComponent(id.uuidString)
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true,
              let actual = try? fileSize(folder.appendingPathComponent(name)) else { return false }
        return actual == size
    }

    private func fileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else { throw GzipFailure("无效历史文件") }
        return size
    }

    private func readFile(_ url: URL, maximum: Int) throws -> Data {
        guard try fileSize(url) <= maximum else { throw GzipFailure("历史文件超过上限") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw GzipFailure("历史文件超过上限") }
        return data
    }

    private func cleanup(keeping ids: Set<UUID>) -> String? {
        do {
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                if let id = UUID(uuidString: name) {
                    if !ids.contains(id) { try fm.removeItem(at: url) }
                } else if name.hasPrefix(".pending-"), UUID(uuidString: String(name.dropFirst(9))) != nil {
                    try fm.removeItem(at: url)
                }
            }
            return nil
        } catch { return "历史索引已更新，但部分旧文件未能删除：\(error.localizedDescription)" }
    }
}
