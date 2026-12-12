import XCTest
@testable import Vella

final class PermissionTests: XCTestCase {
    @MainActor private func freshHistory() -> PermissionPromptHistory {
        var shown = false
        return PermissionPromptHistory(read: { shown }, write: { shown = true })
    }

    @MainActor func testMissingPermissionPromptsAndBlocksRecording() {
        var prompts = 0
        let permission = InsertionPermission(isTrusted: { false }, prompt: { prompts += 1 }, history: freshHistory())
        let model = DictationController(insertionPermission: permission)
        model.toggle()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.recorder.url)
    }
    @MainActor func testGrantedPermissionDoesNotPrompt() {
        var prompts = 0
        let permission = InsertionPermission(isTrusted: { true }, prompt: { prompts += 1 }, history: freshHistory())
        XCTAssertTrue(permission.ensure())
        XCTAssertEqual(prompts, 0)
    }
    @MainActor func testRechecksPermissionAfterGrantAndRevocation() {
        var trusted = false
        var prompts = 0
        let permission = InsertionPermission(isTrusted: { trusted }, prompt: { prompts += 1 }, history: freshHistory())
        XCTAssertFalse(permission.ensure())
        trusted = true
        XCTAssertTrue(permission.ensure())
        XCTAssertEqual(prompts, 1)
        trusted = false
        XCTAssertFalse(permission.ensure())
        XCTAssertEqual(prompts, 1) // No repeated dialog in the same process.
    }
    @MainActor func testCopyAndPasteHaveDifferentStatus() {
        let model = DictationController()
        model.phase = .success
        XCTAssertEqual(model.title, "Copied—press ⌘V")
        model.insertionWasAutomatic = true
        XCTAssertEqual(model.title, "Paste sent")
    }
    @MainActor func testRepeatedDeniedAttemptsDoNotReopenPrompt() {
        var prompts = 0
        let permission = InsertionPermission(isTrusted: { false }, prompt: { prompts += 1 }, history: freshHistory())
        XCTAssertFalse(permission.ensure())
        XCTAssertFalse(permission.ensure())
        XCTAssertFalse(permission.ensure())
        XCTAssertEqual(prompts, 1)
    }
    @MainActor func testNewProcessDoesNotPromptAfterPreviousSetup() {
        let history = freshHistory()
        var prompts = 0
        let first = InsertionPermission(isTrusted: { false }, prompt: { prompts += 1 }, history: history)
        XCTAssertFalse(first.ensure())
        let relaunched = InsertionPermission(isTrusted: { false }, prompt: { prompts += 1 }, history: history)
        XCTAssertFalse(relaunched.ensure())
        XCTAssertEqual(prompts, 1)
    }
    @MainActor func testExistingGrantNeverPromptsEvenAfterRevocation() {
        let history = freshHistory()
        var prompts = 0
        XCTAssertTrue(InsertionPermission(isTrusted: { true }, prompt: { prompts += 1 }, history: history).ensure())
        XCTAssertFalse(InsertionPermission(isTrusted: { false }, prompt: { prompts += 1 }, history: history).ensure())
        XCTAssertEqual(prompts, 0)
    }
    /// Regression: a row registered by an earlier, differently signed build stays "on" in System Settings but never
    /// matches (tccd -67050). The explicit allow click must clear Vella's row and register a fresh one, even when the
    /// first-setup prompt was already shown.
    @MainActor func testAllowClickWhileUntrustedResetsStaleRowThenPromptsAgain() {
        var calls: [String] = []
        let history = freshHistory()
        history.markShown()
        let permission = InsertionPermission(
            isTrusted: { false }, prompt: { calls.append("prompt") }, history: history,
            resetRecord: { calls.append("reset") }, showSettings: { calls.append("settings") })
        permission.settleDelay = 0
        permission.openSettings()
        XCTAssertEqual(calls, ["reset", "prompt", "settings"])
    }
    @MainActor func testAllowClickWhileTrustedNeverResets() {
        var calls: [String] = []
        let permission = InsertionPermission(
            isTrusted: { true }, prompt: { calls.append("prompt") }, history: freshHistory(),
            resetRecord: { calls.append("reset") }, showSettings: { calls.append("settings") })
        permission.openSettings()
        XCTAssertEqual(calls, ["settings"])
    }
    /// A switch turned on a moment before the click must not be cleared while trust catches up.
    @MainActor func testAllowClickRightAfterGrantKeepsTheNewRow() {
        var calls: [String] = []
        var checks = 0
        let trustArrivesLate = {
            checks += 1
            return checks > 1
        }
        let permission = InsertionPermission(
            isTrusted: trustArrivesLate, prompt: { calls.append("prompt") }, history: freshHistory(),
            resetRecord: { calls.append("reset") }, showSettings: { calls.append("settings") })
        permission.settleDelay = 0
        permission.openSettings()
        XCTAssertEqual(calls, ["settings"])
    }
}
