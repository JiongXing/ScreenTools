import AppKit
import XCTest
@testable import ScreenTools

@MainActor
private final class GzipTestPasteboard: TextPasteboard {
    var content: String?
    var denied = false
    func readText() throws -> String? {
        if denied { throw ClipboardFailure.denied }
        return content
    }
    func writeText(_ text: String) throws {
        if denied { throw ClipboardFailure.denied }
        content = text
    }
}

private actor GzipParseGate {
    private var pending: [String: CheckedContinuation<GzipResult, Error>] = [:]
    func parse(_ text: String) async throws -> GzipResult {
        try await withCheckedThrowingContinuation { pending[text] = $0 }
    }
    func ready(_ text: String) -> Bool { pending[text] != nil }
    func finish(_ text: String) throws {
        let result = try GzipParser.parse(text)
        pending.removeValue(forKey: text)?.resume(returning: result)
    }
}

/// Wraps the real file store while holding a save at a deterministic shutdown boundary.
private actor DeferredHistoryStore: WSSHistoryStorage {
    private let backing: WSSHistoryStore
    private var saveContinuation: CheckedContinuation<Void, Never>?
    private(set) var saveStarted = false
    init(backing: WSSHistoryStore) { self.backing = backing }
    func list() async throws -> WSSHistoryListing { try await backing.list() }
    func load(_ id: UUID) async throws -> WSSHistorySnapshot { try await backing.load(id) }
    func clear() async throws -> WSSHistoryListing { try await backing.clear() }
    func save(input: String, format: GzipInputFormat, result: GzipResult, at date: Date) async throws -> WSSHistoryListing {
        saveStarted = true
        await withCheckedContinuation { saveContinuation = $0 }
        return try await backing.save(input: input, format: format, result: result, at: date)
    }
    func releaseSave() { saveContinuation?.resume(); saveContinuation = nil }
}

@MainActor
final class GzipControllerTests: XCTestCase {
    func testParseAndCopyDisplayedRepresentation() async throws {
        let board = GzipTestPasteboard()
        let controller = GzipController(pasteboard: board, historyStore: temporaryStore())
        controller.input = "7B2261223A317D"
        await controller.parse()?.value
        XCTAssertEqual(controller.result?.rawText, "{\"a\":1}")
        XCTAssertFalse(controller.isBusy)
        XCTAssertNil(controller.lastError)
        controller.copyResult()
        XCTAssertEqual(board.content, "{\n    \"a\": 1\n}")
        controller.showFormatted = false
        controller.copyResult()
        XCTAssertEqual(board.content, "{\"a\":1}")
    }

    func testReadFailuresPreserveInputAndDoNotWritePasteboard() {
        let board = GzipTestPasteboard()
        let controller = GzipController(pasteboard: board, limits: GzipLimits(inputBytes: 4), historyStore: temporaryStore())
        controller.input = "7B7D"
        controller.readClipboard()
        XCTAssertEqual(controller.input, "7B7D")
        XCTAssertNotNil(controller.lastError)
        board.denied = true
        controller.readClipboard()
        XCTAssertEqual(controller.input, "7B7D")
        board.denied = false
        board.content = "too large"
        controller.readClipboard()
        XCTAssertEqual(controller.input, "7B7D")
        XCTAssertEqual(board.content, "too large")
        board.content = ""
        controller.readClipboard()
        XCTAssertEqual(controller.input, "")
    }

    func testEditingAndFormatChangeInvalidateResult() async {
        let controller = GzipController(historyStore: temporaryStore())
        controller.input = "7B7D"
        await controller.parse()?.value
        XCTAssertNotNil(controller.result)
        controller.format = .hex
        XCTAssertNil(controller.result)
        await controller.parse()?.value
        controller.input = "5B5D"
        XCTAssertNil(controller.result)
    }

    func testOldNonCooperativeTaskCannotOverwriteNewResult() async throws {
        let gate = GzipParseGate()
        let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) }, historyStore: temporaryStore())
        controller.input = "7B7D"
        let old = controller.parse()
        await waitFor(gate, "7B7D")
        XCTAssertNil(controller.parse()) // no duplicate submission
        controller.input = "5B5D"
        let new = controller.parse()
        await waitFor(gate, "5B5D")
        try await gate.finish("5B5D")
        await new?.value
        XCTAssertEqual(controller.result?.rawText, "[]")
        try await gate.finish("7B7D")
        await old?.value
        XCTAssertEqual(controller.result?.rawText, "[]")
        XCTAssertEqual(controller.history.count, 1)
        XCTAssertFalse(controller.isBusy)
    }

    func testClearAndCancelDiscardLateResults() async throws {
        for clear in [true, false] {
            let gate = GzipParseGate()
            let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) }, historyStore: temporaryStore())
            controller.input = "7B7D"
            let task = controller.parse()
            await waitFor(gate, "7B7D")
            if clear { controller.clear() } else { controller.cancel() }
            XCTAssertFalse(controller.isBusy)
            try await gate.finish("7B7D")
            await task?.value
            XCTAssertNil(controller.result)
            await controller.waitForHistory()
            XCTAssertTrue(controller.history.isEmpty)
            XCTAssertNil(controller.lastError)
            XCTAssertEqual(controller.input, clear ? "" : "7B7D")
        }
    }

    func testInvalidAndOversizeInputFailWithoutChangingDraft() async {
        let controller = GzipController(limits: GzipLimits(inputBytes: 4), historyStore: temporaryStore())
        for input in ["GG", "7B 7D"] {
            controller.input = input
            await controller.parse()?.value
            XCTAssertNotNil(controller.lastError)
            XCTAssertNil(controller.result)
            XCTAssertEqual(controller.input, input)
            XCTAssertFalse(controller.isBusy)
        }
    }

    func testHistorySuccessDuplicatesRestartRestoreAndSeparateClear() async throws {
        let store = temporaryStore()
        let controller = GzipController(historyStore: store)
        controller.format = .hex
        for _ in 0..<6 {
            controller.input = "7B2261223A317D"
            await controller.parse()?.value
        }
        XCTAssertEqual(controller.history.count, 5)
        let ids = controller.history.map(\.id)
        controller.clear()
        XCTAssertEqual(controller.history.count, 5)
        await controller.restoreHistory(ids[2]).value
        XCTAssertEqual(controller.format, .hex)
        XCTAssertEqual(controller.input, "7B2261223A317D")
        XCTAssertEqual(controller.displayedText, "{\n    \"a\": 1\n}")
        XCTAssertEqual(controller.history.map(\.id), ids)
        let restarted = GzipController(historyStore: store)
        await restarted.loadHistoryIfNeeded()?.value
        XCTAssertEqual(restarted.history.map(\.id), ids)
        await controller.clearHistory().value
        XCTAssertEqual(controller.input, "7B2261223A317D")
        XCTAssertNotNil(controller.result)
        XCTAssertTrue(controller.history.isEmpty)
        let listing = try await store.list()
        XCTAssertTrue(listing.items.isEmpty)
    }

    func testIncompleteSavedButFailureNotSaved() async {
        let controller = GzipController(historyStore: temporaryStore())
        controller.input = "1f8b0800000000000013aa567ab6ade359e37a252ba5277b173c5dbaf7c3fc89dd4a3a4a794a56960606e686969646a626e626069696c68646c626a6b500000000ffff"
        await controller.parse()?.value
        XCTAssertEqual(controller.history.first?.integrity, .incomplete)
        controller.input = "GG"
        await controller.parse()?.value
        XCTAssertEqual(controller.history.count, 1)
    }

    func testStorageFailureKeepsSuccessfulOutput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let controller = GzipController(historyStore: WSSHistoryStore(directory: directory))
        controller.input = "7B7D"
        await controller.parse()?.value
        XCTAssertEqual(controller.result?.rawText, "{}")
        XCTAssertNil(controller.lastError)
        XCTAssertNotNil(controller.historyMessage)
    }

    func testMissingHistoryPreservesDraftAndLateParserCannotOverwriteRestore() async throws {
        let store = temporaryStore()
        let saved = try await store.save(input: "5B5D", format: .hex, result: GzipParser.parse("5B5D"))
        let gate = GzipParseGate()
        let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) }, historyStore: store)
        await controller.loadHistoryIfNeeded()?.value
        controller.input = "7B7D"
        await controller.restoreHistory(UUID()).value
        XCTAssertEqual(controller.input, "7B7D")
        XCTAssertNotNil(controller.historyMessage)
        let parsing = controller.parse()
        await waitFor(gate, "7B7D")
        await controller.restoreHistory(try XCTUnwrap(saved.items.first).id).value
        try await gate.finish("7B7D")
        await parsing?.value
        XCTAssertEqual(controller.result?.rawText, "[]")
        XCTAssertEqual(controller.history.count, 1)
    }

    func testClearQueuedAfterSaveDoesNotResurrectHistory() async {
        let controller = GzipController(historyStore: temporaryStore())
        controller.input = "7B7D"
        let parsing = controller.parse()
        while controller.isBusy { await Task.yield() }
        let clear = controller.clearHistory()
        await parsing?.value
        await clear.value
        XCTAssertTrue(controller.history.isEmpty)
        controller.input = "5B5D"
        await controller.parse()?.value
        XCTAssertEqual(controller.history.count, 1)
    }

    func testFailedClearPreservesVisibleHistoryAndAllowsRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = WSSHistoryStore(directory: directory)
        let controller = GzipController(historyStore: store)
        controller.input = "7B7D"
        await controller.parse()?.value
        let ids = controller.history.map(\.id)
        let index = directory.appendingPathComponent("index.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await controller.clearHistory().value
        XCTAssertEqual(controller.history.map(\.id), ids)
        XCTAssertNotNil(controller.historyMessage)
        XCTAssertTrue(controller.canClearHistory)
        try FileManager.default.removeItem(at: index)
        await controller.clearHistory().value
        XCTAssertTrue(controller.history.isEmpty)
        XCTAssertNil(controller.historyMessage)
        XCTAssertTrue(controller.canClearHistory) // permits cleanup of hidden/corrupt remnants too
    }

    func testInitializationDoesNotLoadHistory() async throws {
        let store = temporaryStore()
        _ = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let controller = GzipController(historyStore: store)
        await controller.waitForHistory()
        XCTAssertTrue(controller.history.isEmpty, "History must remain unread until the WSS page appears")
        XCTAssertFalse(controller.isHistoryLoading)
        XCTAssertNil(controller.historyMessage)
    }

    func testFirstAppearanceLoadsOnceAndReappearanceUsesCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = WSSHistoryStore(directory: directory)
        let saved = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let controller = GzipController(historyStore: store)
        let first = controller.loadHistoryIfNeeded()
        XCTAssertNotNil(first)
        XCTAssertTrue(controller.isHistoryLoading)
        XCTAssertNil(controller.loadHistoryIfNeeded(), "Repeated appearance must not enqueue another read")
        await first?.value
        XCTAssertFalse(controller.isHistoryLoading)
        XCTAssertEqual(controller.history.map(\.id), saved.items.map(\.id))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("index.json"))
        XCTAssertNil(controller.loadHistoryIfNeeded())
        XCTAssertEqual(controller.history.map(\.id), saved.items.map(\.id), "Reappearance must retain the memory cache")
    }

    func testCorruptHistoryIsNotReadUntilAppearanceAndCanBeRetried() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appendingPathComponent("index.json")
        try Data("bad".utf8).write(to: index)
        let store = WSSHistoryStore(directory: directory)
        let controller = GzipController(historyStore: store)
        await controller.waitForHistory()
        XCTAssertNil(controller.historyMessage)
        controller.input = "unchanged draft"
        await controller.loadHistoryIfNeeded()?.value
        XCTAssertNotNil(controller.historyMessage)
        XCTAssertFalse(controller.isHistoryLoading)
        XCTAssertNil(controller.loadHistoryIfNeeded(), "Re-entering must not retry automatically")
        try FileManager.default.removeItem(at: index)
        let saved = try await store.save(input: "5B5D", format: .hex, result: GzipParser.parse("5B5D"))
        await controller.retryHistoryLoad().value
        XCTAssertNil(controller.historyMessage)
        XCTAssertEqual(controller.history.map(\.id), saved.items.map(\.id))
        XCTAssertEqual(controller.input, "unchanged draft")
    }

    func testInitialLoadCannotResurrectHistoryAfterClear() async throws {
        let store = temporaryStore()
        _ = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let controller = GzipController(historyStore: store)
        let load = controller.loadHistoryIfNeeded()
        let clear = controller.clearHistory()
        await load?.value
        await clear.value
        XCTAssertTrue(controller.history.isEmpty)
        XCTAssertFalse(controller.isHistoryLoading)
        XCTAssertNil(controller.loadHistoryIfNeeded())
        let listing = try await store.list()
        XCTAssertTrue(listing.items.isEmpty)
    }

    func testSaveAfterInitialLoadRetainsNewestResult() async throws {
        let store = temporaryStore()
        let saved = try await store.save(input: "7B7D", format: .hex, result: GzipParser.parse("7B7D"))
        let controller = GzipController(historyStore: store)
        let load = controller.loadHistoryIfNeeded()
        controller.input = "5B5D"
        await controller.parse()?.value
        await load?.value
        XCTAssertEqual(controller.history.count, 2)
        XCTAssertEqual(controller.history.last?.id, saved.items.first?.id)
        XCTAssertEqual(controller.result?.rawText, "[]")
    }

    func testSuccessfulSaveBeforeAppearanceAlreadyPopulatesCache() async {
        let controller = GzipController(historyStore: temporaryStore())
        controller.input = "7B7D"
        await controller.parse()?.value
        XCTAssertEqual(controller.history.count, 1)
        XCTAssertNil(controller.loadHistoryIfNeeded())
    }

    func testRestorePreservesFormattingLimitWarningWithoutDuplicates() async throws {
        let controller = GzipController(limits: GzipLimits(formattedBytes: 4), historyStore: temporaryStore())
        controller.input = "7B2261223A317D"
        await controller.parse()?.value
        let warnings = try XCTUnwrap(controller.result).warnings
        XCTAssertEqual(warnings.count, 1)
        let id = try XCTUnwrap(controller.history.first).id
        controller.clear()
        await controller.restoreHistory(id).value
        XCTAssertEqual(controller.result?.rawText, "{\"a\":1}")
        XCTAssertNil(controller.result?.formattedText)
        XCTAssertEqual(controller.result?.warnings, warnings)
    }

    func testTerminationWaitsForAcceptedSaveAndQueuedClear() async throws {
        for shouldClear in [false, true] {
            let store = DeferredHistoryStore(backing: temporaryStore())
            let controller = GzipController(historyStore: store)
            controller.input = "7B7D"
            let parsing = controller.parse()
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await store.saveStarted), ContinuousClock.now < deadline { await Task.yield() }
            let started = await store.saveStarted
            XCTAssertTrue(started)
            let clear = shouldClear ? controller.clearHistory() : nil
            let termination = controller.prepareForTermination()
            XCTAssertTrue(controller.isTerminating)
            XCTAssertNil(controller.parse())
            var finished = false
            let observation = Task { await termination.value; finished = true }
            await Task.yield()
            XCTAssertFalse(finished, "Normal termination must wait for the blocked disk operation")
            // Actions arriving after shutdown starts must not append another operation.
            await controller.clearHistory().value
            await store.releaseSave()
            await termination.value
            await observation.value
            await parsing?.value
            await clear?.value
            let persisted = try await store.list()
            XCTAssertEqual(persisted.items.count, shouldClear ? 0 : 1)
        }
    }

    func testTerminationDiscardsUnacceptedParserResult() async throws {
        let store = temporaryStore()
        let gate = GzipParseGate()
        let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) }, historyStore: store)
        controller.input = "7B7D"
        let parsing = controller.parse()
        await waitFor(gate, "7B7D")
        await controller.prepareForTermination().value
        try await gate.finish("7B7D")
        await parsing?.value
        let persisted = try await store.list()
        XCTAssertTrue(persisted.items.isEmpty)
    }

    private func temporaryStore() -> WSSHistoryStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GzipControllerTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return WSSHistoryStore(directory: directory)
    }

    private func waitFor(_ gate: GzipParseGate, _ input: String) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.ready(input)), ContinuousClock.now < deadline { await Task.yield() }
        let ready = await gate.ready(input)
        XCTAssertTrue(ready, "Parser did not start")
    }
}
