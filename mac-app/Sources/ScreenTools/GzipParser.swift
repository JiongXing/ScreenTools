import Foundation
import zlib

enum GzipInputFormat: String, CaseIterable, Sendable, Codable {
    case automatic = "自动", hex = "纯 Hex", whistle = "Whistle"
}

struct GzipLimits: Sendable {
    var inputBytes = 8 * 1024 * 1024
    var outputBytes = 16 * 1024 * 1024
    var formattedBytes = 32 * 1024 * 1024
    var jsonDepth = 256
}

struct GzipFailure: LocalizedError, Sendable {
    let message: String
    let isAmbiguous: Bool
    init(_ message: String, isAmbiguous: Bool = false) { self.message = message; self.isAmbiguous = isAmbiguous }
    var errorDescription: String? { message }
}

struct GzipResult: Sendable {
    enum Integrity: String, Sendable, Codable { case complete, incomplete, uncompressed }
    let rawText: String
    let formattedText: String?
    let source: GzipInputFormat
    let inputBytes: Int
    let outputBytes: Int
    let gzipOffset: Int?
    let integrity: Integrity
    let warnings: [String]
}

enum GzipParser {
    typealias CancellationCheck = @Sendable () throws -> Void

    static func parse(_ input: String, format: GzipInputFormat = .automatic,
                      limits: GzipLimits = GzipLimits(),
                      checkCancellation: @escaping CancellationCheck = {}) throws -> GzipResult {
        try checkCancellation()
        let extracted = try extractBytes(input, format: format, limits: limits, checkCancellation: checkCancellation)
        let bytes = extracted.bytes
        let offset = bytes.indices.dropLast(2).first {
            bytes[$0] == 0x1f && bytes[$0 + 1] == 0x8b && bytes[$0 + 2] == 8
        }
        let decoded: [UInt8]
        let integrity: GzipResult.Integrity
        var warnings: [String] = []
        if let offset {
            if offset > 0 { warnings.append("已跳过 GZIP 头之前的 \(offset) 个字节。") }
            (decoded, integrity) = try inflate(Array(bytes[offset...]), limits: limits, checkCancellation: checkCancellation)
            if integrity == .incomplete {
                warnings.append("压缩流未结束：仅展示已解出的内容，完整性未验证。")
            }
        } else {
            decoded = bytes
            integrity = .uncompressed
        }
        guard decoded.count <= limits.outputBytes else { throw GzipFailure("解压输出超过上限（\(limits.outputBytes) 字节）") }
        guard let text = String(bytes: decoded, encoding: .utf8) else {
            throw GzipFailure("解析内容不是有效的 UTF-8 文本；未用替换字符掩盖无效字节")
        }
        try checkCancellation()
        var formatted: String?
        do {
            formatted = try LosslessJSON.format(text, limits: limits, checkCancellation: checkCancellation)
        } catch let error as LosslessJSON.LimitFailure {
            warnings.append(error.message + "；已保留原文。")
        } catch is LosslessJSON.InvalidJSON {
            if offset == nil { throw GzipFailure("未找到 GZIP 头（1F 8B 08），解码内容也不是合法 JSON") }
        }
        return GzipResult(rawText: text, formattedText: formatted, source: extracted.source,
                          inputBytes: bytes.count, outputBytes: decoded.count, gzipOffset: offset,
                          integrity: integrity, warnings: warnings)
    }

    static func extractBytes(_ input: String, format: GzipInputFormat = .automatic,
                             limits: GzipLimits = GzipLimits(),
                             checkCancellation: CancellationCheck = {}) throws -> (bytes: [UInt8], source: GzipInputFormat) {
        try checkCancellation()
        guard input.utf8.count <= limits.inputBytes else { throw GzipFailure("输入超过上限（\(limits.inputBytes) 字节 UTF-8）") }
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw GzipFailure("请先粘贴十六进制数据") }
        switch format {
        case .hex: return (try rawHex(input, checkCancellation), .hex)
        case .whistle: return (try whistle(input, checkCancellation), .whistle)
        case .automatic:
            let raw = Result { try rawHex(input, checkCancellation) }
            let dump = Result { try whistle(input, checkCancellation) }
            try checkCancellation()
            if case .failure(let error as GzipFailure) = dump, error.isAmbiguous { throw error }
            switch (raw, dump) {
            case (.success(let a), .success(let b)):
                guard a == b else { throw GzipFailure("输入可被解释为纯 Hex 或 Whistle，字节结果不同；请手动选择输入格式") }
                return (a, .hex)
            case (.success(let a), .failure): return (a, .hex)
            case (.failure, .success(let b)): return (b, .whistle)
            case (.failure(let a), .failure(let b)):
                if a is CancellationError || b is CancellationError { throw CancellationError() }
                throw GzipFailure("无法识别输入。纯 Hex：\(a.localizedDescription)；Whistle：\(b.localizedDescription)")
            }
        }
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func rawHex(_ text: String, _ check: CancellationCheck) throws -> [UInt8] {
        let input = Array(text.utf8)
        var bytes: [UInt8] = []
        var i = 0
        func separator(_ byte: UInt8) -> Bool { [9, 10, 13, 32, 44].contains(byte) }
        while i < input.count {
            try check()
            if separator(input[i]) { i += 1; continue }
            if input[i] == 48, i + 1 < input.count, input[i + 1] == 120 || input[i + 1] == 88 { i += 2 }
            let start = i
            var high: UInt8?
            while i < input.count, !separator(input[i]) {
                if i % 4096 == 0 { try check() }
                guard let value = nibble(input[i]) else { throw GzipFailure("第 \(i + 1) 个 UTF-8 字节不是合法十六进制字符") }
                if let h = high { bytes.append(h * 16 + value); high = nil } else { high = value }
                i += 1
            }
            guard i > start, high == nil else { throw GzipFailure("第 \(start + 1) 个字节处的 Hex 必须包含偶数个十六进制数字") }
        }
        guard !bytes.isEmpty else { throw GzipFailure("没有找到十六进制字节") }
        return bytes
    }

    private static func whistle(_ text: String, _ check: CancellationCheck) throws -> [UInt8] {
        var result: [UInt8] = []
        var nextOffset: UInt64?
        for (lineNumber, line) in text.components(separatedBy: .newlines).enumerated() {
            try check()
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let input = Array(line.utf8)
            var i = 0
            while i < input.count, nibble(input[i]) != nil {
                if i % 4096 == 0 { try check() }
                i += 1
            }
            guard i >= 4, i < input.count, input[i] == 32 || input[i] == 9,
                  let offset = UInt64(String(decoding: input[..<i], as: UTF8.self), radix: 16) else {
                throw GzipFailure("第 \(lineNumber + 1) 行缺少合法偏移地址")
            }
            if let nextOffset, offset != nextOffset { throw GzipFailure("第 \(lineNumber + 1) 行偏移不连续，可能漏行或重复粘贴") }
            while i < input.count, input[i] == 32 || input[i] == 9 { i += 1 }
            let byteColumnStart = i
            var row: [UInt8] = []
            while i < input.count {
                let before = i
                while i < input.count, input[i] == 32 || input[i] == 9 { i += 1 }
                if i == input.count { break }
                let rest = String(decoding: input[i...], as: UTF8.self)
                let ascii = String(decoding: row.map { (32...126).contains($0) ? $0 : 46 }, as: UTF8.self)
                if !row.isEmpty {
                    let piped = rest.hasPrefix("|")
                    let aligned = i - byteColumnStart >= 49
                    let expected = ascii.trimmingCharacters(in: .whitespaces)
                    // Literal pipe characters can also be part of an ordinary ASCII column.
                    let matchesRaw = rest.trimmingCharacters(in: .whitespaces) == expected
                    let matchesDelimited = piped && rest.hasSuffix("|") &&
                        rest.dropFirst().dropLast().trimmingCharacters(in: .whitespaces) == expected
                    let matchesASCII = matchesRaw || matchesDelimited
                    if piped || aligned || row.count == 16 {
                        guard matchesASCII else { throw GzipFailure("第 \(lineNumber + 1) 行 ASCII 列与字节不匹配") }
                        break
                    }
                    if i - before >= 2 {
                        let tokens = rest.split(whereSeparator: { $0 == " " || $0 == "\t" })
                        let couldBeBytes = tokens.allSatisfy { token in
                            token.utf8.count == 2 && token.utf8.allSatisfy { nibble($0) != nil }
                        }
                        if couldBeBytes, matchesASCII || row.count != 8 {
                            throw GzipFailure("第 \(lineNumber + 1) 行的短 Hex／ASCII 后缀有歧义；请保留固定宽度 ASCII 列、使用 |ASCII|，或只复制中间字节按纯 Hex 解析", isAmbiguous: true)
                        }
                        if matchesASCII { break }
                    }
                }
                guard row.count < 16, i + 1 < input.count,
                      let a = nibble(input[i]), let b = nibble(input[i + 1]),
                      i + 2 == input.count || input[i + 2] == 32 || input[i + 2] == 9 else {
                    throw GzipFailure("第 \(lineNumber + 1) 行的字节列或 ASCII 列无法识别，请复制完整 HexView")
                }
                row.append(a * 16 + b)
                i += 2
            }
            guard !row.isEmpty else { throw GzipFailure("第 \(lineNumber + 1) 行没有字节") }
            let (end, overflow) = offset.addingReportingOverflow(UInt64(row.count))
            guard !overflow else { throw GzipFailure("偏移地址溢出") }
            nextOffset = end
            result += row
        }
        guard !result.isEmpty else { throw GzipFailure("没有找到 Whistle 数据行") }
        return result
    }

    private static func inflate(_ input: [UInt8], limits: GzipLimits,
                                checkCancellation: CancellationCheck) throws -> ([UInt8], GzipResult.Integrity) {
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw GzipFailure("无法初始化系统 GZIP 解压器")
        }
        defer { inflateEnd(&stream) }
        var output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 32768)
        return try input.withUnsafeBufferPointer { buffer in
            stream.next_in = UnsafeMutablePointer(mutating: buffer.baseAddress)
            stream.avail_in = uInt(buffer.count)
            while true {
                try checkCancellation()
                let previousInput = stream.avail_in
                let status = chunk.withUnsafeMutableBufferPointer { target -> Int32 in
                    stream.next_out = target.baseAddress
                    stream.avail_out = uInt(target.count)
                    return zlib.inflate(&stream, Z_SYNC_FLUSH)
                }
                let produced = chunk.count - Int(stream.avail_out)
                guard produced <= limits.outputBytes - output.count else { throw GzipFailure("解压输出超过上限（\(limits.outputBytes) 字节）") }
                output.append(contentsOf: chunk.prefix(produced))
                if status == Z_STREAM_END {
                    if stream.avail_in == 0 { return (output, .complete) }
                    let remaining = Int(stream.avail_in)
                    let at = input.count - remaining
                    guard remaining >= 3, input[at] == 0x1f, input[at + 1] == 0x8b, input[at + 2] == 8 else {
                        throw GzipFailure("完整 GZIP 后存在无法识别的尾随字节")
                    }
                    let next = stream.next_in
                    let available = stream.avail_in
                    guard inflateReset2(&stream, 31) == Z_OK else { throw GzipFailure("无法重置 GZIP 解压器") }
                    stream.next_in = next
                    stream.avail_in = available
                    continue
                }
                guard status == Z_OK || status == Z_BUF_ERROR else {
                    // Never bypass a CRC/length/block error by switching to raw deflate.
                    throw GzipFailure("GZIP 数据损坏或校验失败（zlib \(status)）")
                }
                if stream.avail_in == 0, stream.avail_out > 0 {
                    guard !output.isEmpty else { throw GzipFailure("GZIP 不完整，尚未解出内容") }
                    return (output, .incomplete)
                }
                if produced == 0, previousInput == stream.avail_in { throw GzipFailure("GZIP 解压无法继续") }
            }
        }
    }
}
