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

@MainActor
final class GzipControllerTests: XCTestCase {
    func testParseAndCopyDisplayedRepresentation() async throws {
        let board = GzipTestPasteboard()
        let controller = GzipController(pasteboard: board)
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
        let controller = GzipController(pasteboard: board, limits: GzipLimits(inputBytes: 4))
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
        let controller = GzipController()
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
        let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) })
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
        XCTAssertFalse(controller.isBusy)
    }

    func testClearAndCancelDiscardLateResults() async throws {
        for clear in [true, false] {
            let gate = GzipParseGate()
            let controller = GzipController(engine: { text, _, _ in try await gate.parse(text) })
            controller.input = "7B7D"
            let task = controller.parse()
            await waitFor(gate, "7B7D")
            if clear { controller.clear() } else { controller.cancel() }
            XCTAssertFalse(controller.isBusy)
            try await gate.finish("7B7D")
            await task?.value
            XCTAssertNil(controller.result)
            XCTAssertNil(controller.lastError)
            XCTAssertEqual(controller.input, clear ? "" : "7B7D")
        }
    }

    func testInvalidAndOversizeInputFailWithoutChangingDraft() async {
        let controller = GzipController(limits: GzipLimits(inputBytes: 4))
        for input in ["GG", "7B 7D"] {
            controller.input = input
            await controller.parse()?.value
            XCTAssertNotNil(controller.lastError)
            XCTAssertNil(controller.result)
            XCTAssertEqual(controller.input, input)
            XCTAssertFalse(controller.isBusy)
        }
    }

    private func waitFor(_ gate: GzipParseGate, _ input: String) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.ready(input)), ContinuousClock.now < deadline { await Task.yield() }
        let ready = await gate.ready(input)
        XCTAssertTrue(ready, "Parser did not start")
    }
}
