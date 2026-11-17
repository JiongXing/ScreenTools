import Foundation
import XCTest
@testable import ScreenTools

final class WSSHistoryTests: XCTestCase {
    func testFiveNewestSurviveRestartAndDuplicatesCount() async throws {
        let (store, directory) = try makeStore()
        let result = try GzipParser.parse("7B7D")
        var savedIDs: [UUID] = []
        for n in 0..<6 {
            let listing = try await store.save(input: "7B7D", format: .automatic, result: result, at: Date(timeIntervalSince1970: Double(n)))
            savedIDs.append(try XCTUnwrap(listing.items.first).id)
        }
        let restarted = WSSHistoryStore(directory: directory)
        let listing = try await restarted.list()
        XCTAssertEqual(listing.items.map(\.id), Array(savedIDs.dropFirst().reversed()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(savedIDs[0].uuidString).path))
        let bodyDirectories = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { UUID(uuidString: $0.lastPathComponent) != nil }
        XCTAssertEqual(bodyDirectories.count, 5)
    }

    func testSnapshotRestoresInputFormatUnicodeAndIntegrity() async throws {
        let (store, _) = try makeStore()
        let input = "1f8b0800000000000013aa567ab6ade359e37a252ba5277b173c5dbaf7c3fc89dd4a3a4a794a56960606e686969646a626e626069696c68646c626a6b500000000ffff"
        let result = try GzipParser.parse(input)
        let listing = try await store.save(input: input, format: .automatic, result: result)
        let snapshot = try await store.load(try XCTUnwrap(listing.items.first).id)
        XCTAssertEqual(snapshot.input, input)
        XCTAssertEqual(snapshot.format, .automatic)
        XCTAssertEqual(snapshot.result.rawText, "{\"消息\":\"你好👋\",\"n\":900719925474099312345}")
        XCTAssertEqual(snapshot.result.integrity, .incomplete)
        XCTAssertEqual(snapshot.result.warnings, result.warnings)
        XCTAssertNil(snapshot.result.formattedText) // regenerated on selection, never duplicated on disk
    }

    func testCorruptBodyIsLoadedLazilyAndOtherRecordsRemainReadable() async throws {
        let (store, directory) = try makeStore()
        let first = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let oldID = try XCTUnwrap(first.items.first).id
        let second = try await store.save(input: "5B5D", format: .hex, result: GzipParser.parse("5B5D"))
        let newID = try XCTUnwrap(second.items.first).id
        try Data([0xff, 0xff]).write(to: directory.appendingPathComponent(oldID.uuidString).appendingPathComponent("output.txt"))
        let listing = try await store.list()
        XCTAssertEqual(listing.items.count, 2) // no eager body decode
        do { _ = try await store.load(oldID); XCTFail("Invalid UTF-8 must fail") } catch {}
        let good = try await store.load(newID)
        XCTAssertEqual(good.result.rawText, "[]")
    }

    func testMissingBodyAndCorruptIndexDoNotCrash() async throws {
        let (store, directory) = try makeStore()
        let listing = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let id = try XCTUnwrap(listing.items.first).id
        try FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString).appendingPathComponent("input.txt"))
        let missing = try await store.list()
        XCTAssertTrue(missing.items.isEmpty)
        XCTAssertNotNil(missing.warning)
        try Data("{invalid".utf8).write(to: directory.appendingPathComponent("index.json"))
        let corrupt = try await store.list()
        XCTAssertTrue(corrupt.items.isEmpty)
        XCTAssertNotNil(corrupt.warning)
    }

    func testClearPersistsAndRemovesBodies() async throws {
        let (store, directory) = try makeStore()
        _ = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let cleared = try await store.clear()
        XCTAssertTrue(cleared.items.isEmpty)
        let restarted = try await WSSHistoryStore(directory: directory).list()
        XCTAssertTrue(restarted.items.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["index.json"])
    }

    func testUnicodePreviewRemainsRestorableAcrossRestartAndNextSave() async throws {
        let (store, directory) = try makeStore()
        // Both many multi-scalar emoji and a single oversized grapheme are valid JSON.
        for text in [String(repeating: "👨‍👩‍👧‍👦", count: 30), "a" + String(repeating: "\u{0301}", count: 600)] {
            let raw = "\"\(text)\""
            let input = raw.utf8.map { String(format: "%02x", $0) }.joined()
            let saved = try await store.save(input: input, format: .hex, result: GzipParser.parse(input))
            let item = try XCTUnwrap(saved.items.first)
            XCTAssertLessThanOrEqual(item.preview.utf8.count, 512)
            let restarted = WSSHistoryStore(directory: directory)
            let loaded = try await restarted.load(item.id)
            XCTAssertEqual(loaded.result.rawText, raw)
            let next = try await restarted.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
            XCTAssertTrue(next.items.contains { $0.id == item.id })
        }
    }

    func testClearRemovesBodiesEvenWithCorruptIndex() async throws {
        let (store, directory) = try makeStore()
        _ = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        try Data("bad".utf8).write(to: directory.appendingPathComponent("index.json"))
        let listing = try await store.list()
        XCTAssertTrue(listing.items.isEmpty)
        _ = try await store.clear()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["index.json"])
    }

    private func makeStore() throws -> (WSSHistoryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WSSHistoryTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (WSSHistoryStore(directory: directory), directory)
    }
}
