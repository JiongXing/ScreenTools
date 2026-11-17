import Foundation

/// Iterative grammar validation avoids stack overflow; only whitespace is changed.
/// Formatting limits disable output, but validation continues through the entire input.
enum LosslessJSON {
    struct InvalidJSON: Error {}
    struct LimitFailure: Error { let message: String }

    static func format(_ text: String, limits: GzipLimits,
                       checkCancellation: @escaping GzipParser.CancellationCheck) throws -> String {
        var parser = Parser(input: Array(text.utf8), limits: limits, check: checkCancellation)
        try parser.run()
        if let failure = parser.failure { throw failure }
        return String(decoding: parser.output, as: UTF8.self)
    }

    private enum Phase {
        case objectFirstKey, objectKey, objectColon, objectValue, objectSeparator
        case arrayFirstValue, arrayValue, arraySeparator
    }

    private struct Parser {
        let input: [UInt8]
        let limits: GzipLimits
        let check: GzipParser.CancellationCheck
        var i = 0
        var output: [UInt8] = []
        var stack: [Phase] = []
        var failure: LimitFailure?

        mutating func run() throws {
            try value()
            while let phase = stack.last {
                try check()
                try whitespace()
                switch phase {
                case .objectFirstKey, .objectKey:
                    if phase == .objectFirstKey, consume(125) { try close(empty: true); continue }
                    if phase == .objectFirstKey { try newline(stack.count) }
                    try string()
                    stack[stack.count - 1] = .objectColon
                case .objectColon:
                    guard consume(58) else { throw InvalidJSON() }
                    try append([58, 32])
                    stack[stack.count - 1] = .objectValue
                case .objectValue:
                    stack[stack.count - 1] = .objectSeparator
                    try value()
                case .arrayFirstValue, .arrayValue:
                    if phase == .arrayFirstValue, consume(93) { try close(empty: true); continue }
                    if phase == .arrayFirstValue { try newline(stack.count) }
                    stack[stack.count - 1] = .arraySeparator
                    try value()
                case .objectSeparator, .arraySeparator:
                    let closeByte: UInt8 = phase == .objectSeparator ? 125 : 93
                    if consume(closeByte) { try close(empty: false); continue }
                    guard consume(44) else { throw InvalidJSON() }
                    try append([44])
                    try newline(stack.count)
                    stack[stack.count - 1] = phase == .objectSeparator ? .objectKey : .arrayValue
                }
            }
            try whitespace()
            guard i == input.count else { throw InvalidJSON() }
        }

        mutating func whitespace() throws {
            while i < input.count, [9, 10, 13, 32].contains(input[i]) {
                if i % 4096 == 0 { try check() }
                i += 1
            }
        }

        mutating func append<S: Sequence>(_ bytes: S) throws where S.Element == UInt8 {
            guard failure == nil else { return }
            for byte in bytes {
                if output.count % 4096 == 0 { try check() }
                guard output.count < limits.formattedBytes else {
                    failure = LimitFailure(message: "JSON 格式化输出超过上限")
                    output.removeAll()
                    return
                }
                output.append(byte)
            }
        }

        mutating func newline(_ depth: Int) throws {
            try append([10])
            try append(repeatElement(UInt8(32), count: depth * 4))
        }

        mutating func close(empty: Bool) throws {
            let phase = stack.removeLast()
            if !empty { try newline(stack.count) }
            try append([phase == .objectFirstKey || phase == .objectSeparator ? 125 : 93])
        }

        mutating func value() throws {
            try check()
            try whitespace()
            guard i < input.count else { throw InvalidJSON() }
            switch input[i] {
            case 123, 91:
                let open = input[i]
                i += 1
                if stack.count >= limits.jsonDepth, failure == nil {
                    failure = LimitFailure(message: "JSON 嵌套深度超过上限")
                    output.removeAll()
                }
                try append([open])
                stack.append(open == 123 ? .objectFirstKey : .arrayFirstValue)
            case 34: try string()
            case 116: try literal("true")
            case 102: try literal("false")
            case 110: try literal("null")
            default: try number()
            }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            guard i < input.count, input[i] == byte else { return false }
            i += 1
            return true
        }

        mutating func string() throws {
            let start = i
            guard consume(34) else { throw InvalidJSON() }
            while i < input.count {
                if i % 4096 == 0 { try check() }
                let byte = input[i]
                i += 1
                if byte == 34 { try append(input[start..<i]); return }
                guard byte >= 32 else { throw InvalidJSON() }
                if byte == 92 {
                    guard i < input.count else { throw InvalidJSON() }
                    let escape = input[i]
                    i += 1
                    if escape == 117 {
                        for _ in 0..<4 {
                            guard i < input.count, (48...57).contains(input[i]) || (65...70).contains(input[i]) || (97...102).contains(input[i]) else { throw InvalidJSON() }
                            i += 1
                        }
                    } else if ![34, 92, 47, 98, 102, 110, 114, 116].contains(escape) { throw InvalidJSON() }
                }
            }
            throw InvalidJSON()
        }

        mutating func literal(_ value: String) throws {
            let bytes = Array(value.utf8)
            guard i + bytes.count <= input.count, input[i..<i + bytes.count].elementsEqual(bytes) else { throw InvalidJSON() }
            i += bytes.count
            try append(bytes)
        }

        mutating func number() throws {
            let start = i
            _ = consume(45)
            if !consume(48) { try digits() }
            if consume(46) { try digits() }
            if consume(101) || consume(69) {
                if !consume(43) { _ = consume(45) }
                try digits()
            }
            guard i > start else { throw InvalidJSON() }
            try append(input[start..<i])
        }

        mutating func digits() throws {
            let start = i
            while i < input.count, (48...57).contains(input[i]) {
                if i % 4096 == 0 { try check() }
                i += 1
            }
            guard i > start else { throw InvalidJSON() }
        }
    }
}
