import Foundation
import XCTest
@testable import ScreenTools

final class GzipParserTests: XCTestCase {
    private let complete = "1f8b08000000000002ffab567ab6ade359e37a252ba5277b173c5dbaf7c3fc89dd4a3a4a794a56960606e686969646a626e626069696c68646c626a6b5004796365931000000"
    private let partial = "1f8b0800000000000013aa567ab6ade359e37a252ba5277b173c5dbaf7c3fc89dd4a3a4a794a56960606e686969646a626e626069696c68646c626a6b500000000ffff"
    private let text = "{\"消息\":\"你好👋\",\"n\":900719925474099312345}"

    func testCompleteGzipPreservesUnicodeAndLargeNumber() throws {
        let result = try GzipParser.parse(complete)
        XCTAssertEqual(result.rawText, text)
        XCTAssertEqual(result.integrity, .complete)
        XCTAssertEqual(result.gzipOffset, 0)
        XCTAssertTrue(result.formattedText?.contains("900719925474099312345") == true)
        XCTAssertEqual(result.outputBytes, 49)
    }

    func testSyncFlushAndTruncatedTrailerRemainIncomplete() throws {
        for input in [partial, String(complete.dropLast(8))] {
            let result = try GzipParser.parse(input)
            XCTAssertEqual(result.rawText, text)
            XCTAssertEqual(result.integrity, .incomplete)
            XCTAssertFalse(result.warnings.isEmpty)
        }
    }

    func testCorruptCRCAndSizeAreNeverAcceptedAsPartial() {
        // Fixture is 70 bytes: CRC32 starts at 62, ISIZE starts at 66.
        for byte in [62, 66] {
            var data = bytes(complete)
            data[byte] ^= 1
            XCTAssertThrowsError(try GzipParser.parse(hex(data)))
        }
    }

    func testCorruptDeflateIsRejected() {
        var data = bytes(complete)
        data[10] = 0x07 // reserved block type
        XCTAssertThrowsError(try GzipParser.parse(hex(data)))
    }

    func testPrefixAndConcatenatedMembers() throws {
        let result = try GzipParser.parse("aabb" + complete + complete)
        XCTAssertEqual(result.gzipOffset, 2)
        XCTAssertEqual(result.rawText, text + text)
        XCTAssertEqual(result.integrity, .complete)
        XCTAssertNil(result.formattedText)
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func testTrailingGarbageIsRejected() {
        for tail in ["00", "1f", "1f8b0700"] {
            XCTAssertThrowsError(try GzipParser.parse(complete + tail))
        }
    }

    func testGzipOptionalNameCommentAndExtra() throws {
        var data = bytes(complete)
        data[3] = 0x1c // FEXTRA | FNAME | FCOMMENT
        data.insert(contentsOf: [2, 0, 0xab, 0xcd, 0x61, 0, 0x62, 0], at: 10)
        XCTAssertEqual(try GzipParser.parse(hex(data)).rawText, text)
    }

    func testEmptyGzipIsValid() throws {
        let result = try GzipParser.parse("1f8b080000000000020303000000000000000000")
        XCTAssertEqual(result.rawText, "")
        XCTAssertEqual(result.integrity, .complete)
    }

    func testPlainCompressedTextAndInvalidUTF8() throws {
        let result = try GzipParser.parse("1f8b08000000000002ffcb48cdc9c9070086a6103605000000")
        XCTAssertEqual(result.rawText, "hello")
        XCTAssertNil(result.formattedText)
        XCTAssertEqual(result.integrity, .complete)
        XCTAssertThrowsError(try GzipParser.parse("1f8b08000000000002fffbff0f009630f88802000000"))
        XCTAssertThrowsError(try GzipParser.parse("fffe"))
        XCTAssertThrowsError(try GzipParser.parse("1f8b080000"))
    }

    func testDeepJSONIsValidatedWithoutRecursion() throws {
        let deep = String(repeating: "[", count: 10000) + "1" + String(repeating: "]", count: 10000)
        let result = try GzipParser.parse(hex(Array(deep.utf8)))
        XCTAssertEqual(result.rawText, deep)
        XCTAssertNil(result.formattedText)
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func testJSONGrammarCorpus() throws {
        for value in ["-", "-.1", "01", "1.", "1e", "1e+", "[", "{}x", "[false null]", "{\"a\" 1}", "{\"a\":1,}", "\"\\q\"", "\"\\uGGGG\"", "\"unfinished"] {
            XCTAssertThrowsError(try GzipParser.parse(hex(Array(value.utf8))), value)
        }
        for value in ["0", "false", "null", "-1.25e-3", "\"\\u1234\"", "{\"a\":[true,{},[]]}"] {
            XCTAssertNotNil(try GzipParser.parse(hex(Array(value.utf8))).formattedText, value)
        }
    }

    func testRawHexFormats() throws {
        for input in ["7B7D", "7b 7d", "0x7B, 0X7D", " 7B\n7D\t"] {
            XCTAssertEqual(try GzipParser.parse(input).rawText, "{}")
        }
    }

    func testInvalidHexDoesNotSilentlyDiscardCharacters() {
        for input in ["", "GG7B7D", "7B7", "0x", "0x7", "7B xyz 7D", "0x7B0x7D", "7B:7D"] {
            XCTAssertThrowsError(try GzipParser.parse(input, format: .hex), input)
        }
    }

    func testWhistleGroupsShortLineAndASCII() throws {
        let result = try GzipParser.parse(dump(bytes(complete)))
        XCTAssertEqual(result.rawText, text)
        XCTAssertEqual(result.source, .whistle)
        // The ASCII column itself contains only valid hex characters.
        let asciiHex = try GzipParser.parse("000000  22 61 62 22  \"ab\"", format: .whistle)
        XCTAssertEqual(asciiHex.rawText, "\"ab\"")
        let onlyHexASCII = try GzipParser.extractBytes("000000  61 62  |ab|", format: .whistle)
        XCTAssertEqual(onlyHexASCII.bytes, [0x61, 0x62])
    }

    func testWhistleAmbiguousShortHexASCIIIsRejected() throws {
        for input in ["000000  31 32  33", "000000  31 32  12", "000000  61 62  ab"] {
            XCTAssertThrowsError(try GzipParser.extractBytes(input, format: .whistle), input)
            XCTAssertThrowsError(try GzipParser.extractBytes(input), input)
        }
        let aligned = "000000  " + "31 32".padding(toLength: 48, withPad: " ", startingAt: 0)
        XCTAssertEqual(try GzipParser.extractBytes(aligned + "  12", format: .whistle).bytes, [0x31, 0x32])
        XCTAssertThrowsError(try GzipParser.extractBytes(aligned + "  33", format: .whistle))
    }

    func testWhistleRejectsGapsInvalidLinesAndBadByteColumns() {
        let input = dump(bytes(complete))
        XCTAssertThrowsError(try GzipParser.parse(input.replacingOccurrences(of: "000010", with: "000020"), format: .whistle))
        XCTAssertThrowsError(try GzipParser.parse(input + "\nnot a dump", format: .whistle))
        XCTAssertThrowsError(try GzipParser.parse("000000  7B GG 7D  {}", format: .whistle))
    }

    func testWhistleLiteralPipesAreNotConfusedWithColumnDelimiters() throws {
        for value in ["|", "|abcdefghijklmn|"] {
            let data = Array(value.utf8)
            XCTAssertEqual(try GzipParser.extractBytes(dump(data), format: .whistle).bytes, data)
        }
    }

    func testAmbiguousInputRequiresExplicitMode() throws {
        XCTAssertThrowsError(try GzipParser.extractBytes("000000  7B 7D"))
        XCTAssertEqual(try GzipParser.extractBytes("000000  7B 7D", format: .hex).bytes, [0, 0, 0, 0x7b, 0x7d])
        XCTAssertEqual(try GzipParser.extractBytes("000000  7B 7D", format: .whistle).bytes, [0x7b, 0x7d])
    }

    func testUncompressedJSONRequiresValidGrammar() throws {
        let result = try GzipParser.parse(hex(Array("[true,null,1e400]".utf8)))
        XCTAssertEqual(result.integrity, .uncompressed)
        XCTAssertTrue(result.formattedText?.contains("1e400") == true)
        for value in ["{bad}", "[1,]", "hello", "{\"x\":01}", "\"bad\nline\""] {
            XCTAssertThrowsError(try GzipParser.parse(hex(Array(value.utf8))), value)
        }
    }

    func testJSONFormattingPreservesLiteralsAndOrder() throws {
        let original = #"{"z":-0.00e+99,"a":"\u4F60\/\"","z":123456789012345678901234567890}"#
        let result = try GzipParser.parse(hex(Array(original.utf8)))
        XCTAssertEqual(result.rawText, original)
        XCTAssertEqual(result.formattedText, "{\n    \"z\": -0.00e+99,\n    \"a\": \"\\u4F60\\/\\\"\",\n    \"z\": 123456789012345678901234567890\n}")
    }

    func testInputAndOutputLimits() throws {
        XCTAssertThrowsError(try GzipParser.parse("7B7D", limits: GzipLimits(inputBytes: 3)))
        XCTAssertEqual(try GzipParser.parse("7B7D", limits: GzipLimits(inputBytes: 4)).rawText, "{}")
        XCTAssertThrowsError(try GzipParser.parse(complete, limits: GzipLimits(outputBytes: 48)))
        XCTAssertEqual(try GzipParser.parse(complete, limits: GzipLimits(outputBytes: 49)).rawText, text)
    }

    func testMultipleOutputBuffersAndCumulativeLimit() throws {
        let compressed = "1f8b08000000000002ffedc13101000000c2a0aceb5fc21a1e4001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000af0687fae21ba0860100"
        XCTAssertEqual(try GzipParser.parse(compressed).rawText, String(repeating: "a", count: 100000))
        XCTAssertThrowsError(try GzipParser.parse(compressed, limits: GzipLimits(outputBytes: 99999)))
        XCTAssertThrowsError(try GzipParser.parse(complete + complete, limits: GzipLimits(outputBytes: 97)))
    }

    func testFormattingLimitsKeepRawText() throws {
        for limits in [GzipLimits(formattedBytes: 2), GzipLimits(jsonDepth: 1)] {
            let result = try GzipParser.parse(hex(Array("[[1]]".utf8)), limits: limits)
            XCTAssertEqual(result.rawText, "[[1]]")
            XCTAssertNil(result.formattedText)
            XCTAssertFalse(result.warnings.isEmpty)
        }
    }

    func testFormattingLimitsDoNotSkipJSONValidation() {
        for (value, limits) in [("[1,]", GzipLimits(formattedBytes: 2)), ("[[bad]]", GzipLimits(jsonDepth: 1))] {
            XCTAssertThrowsError(try GzipParser.parse(hex(Array(value.utf8)), limits: limits))
        }
    }

    func testCancellationPropagates() {
        XCTAssertThrowsError(try GzipParser.parse(complete, checkCancellation: { throw CancellationError() })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    private func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private func dump(_ bytes: [UInt8]) -> String {
        stride(from: 0, to: bytes.count, by: 16).map { offset in
            let row = Array(bytes[offset..<min(offset + 16, bytes.count)])
            let left = row.enumerated().map { ($0.offset == 8 ? " " : "") + String(format: "%02X", $0.element) }.joined(separator: " ")
            let ascii = String(row.map { Character(UnicodeScalar((32...126).contains($0) ? $0 : 46)) })
            return String(format: "%06X  ", offset) + left.padding(toLength: 48, withPad: " ", startingAt: 0) + "  " + ascii
        }.joined(separator: "\n")
    }
}
