import Foundation
import XCTest
import QwenDiveCore
@testable import QwenDivePlatform

// Offline pure-function tests for input safety. Never posts real mouse/keyboard events
// and never touches AXUIElement or NSWorkspace.
final class InputSafetyTests: XCTestCase {
    private func stepsOrEmpty(_ result: TypePlanResult) -> [TypeStep] {
        if case .success(let steps) = result { return steps }
        return []
    }

    private func failureReason(_ result: TypePlanResult) -> String? {
        if case .failure(let reason) = result { return reason }
        return nil
    }

    private func containsClick(_ steps: [TypeStep]) -> Bool {
        return steps.contains(where: { s in
            if case .click = s { return true }
            return false
        })
    }

    private func containsUnicode(_ steps: [TypeStep]) -> Bool {
        return steps.contains(where: { s in
            if case .unicode = s { return true }
            return false
        })
    }

    private func containsEnter(_ steps: [TypeStep]) -> Bool {
        return steps.contains(.enter)
    }

    // (1) Focus on AXWebArea / AXGroup / unknown after click -> plan fails, zero cmdA/backspace/enter/text.
    func testNonInputFocusAfterClickFailsPlanWithoutDestructiveSteps() {
        for focusRole in ["AXWebArea", "AXGroup"] {
            for clickFirst in [true, false] {
                let res = TypeInputPlanner.makePlan(
                    text: "小姐姐跳舞",
                    x: 300,
                    y: 120,
                    clickFirst: clickFirst,
                    clear: true,
                    pressEnter: true,
                    screenW: 1920,
                    screenH: 1080,
                    checkFocus: { () -> (role: String?, isEditable: Bool) in (role: focusRole, isEditable: false) }
                )
                let reason = failureReason(res)
                XCTAssertNotNil(reason, "role=\(focusRole) clickFirst=\(clickFirst) must fail")
                XCTAssertTrue(reason?.hasPrefix("focus_not_input:") ?? false)
                XCTAssertTrue(reason?.contains("已拒绝清空与输入") ?? false)

                let steps = stepsOrEmpty(res)
                XCTAssertTrue(steps.isEmpty)
                XCTAssertFalse(steps.contains(.cmdA))
                XCTAssertFalse(steps.contains(.backspace))
                XCTAssertFalse(containsUnicode(steps))
                XCTAssertFalse(containsEnter(steps))
            }
        }

        // Focus element query failure (nil role) must also fail closed.
        let nilFocus = TypeInputPlanner.makePlan(
            text: "abc", x: 100, y: 100, clickFirst: true, clear: true, pressEnter: true,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: nil, isEditable: false) }
        )
        XCTAssertNotNil(failureReason(nilFocus))
        XCTAssertFalse(stepsOrEmpty(nilFocus).contains(.cmdA))
        XCTAssertFalse(stepsOrEmpty(nilFocus).contains(.backspace))
    }

    // (2) Text input roles with clear=true, pressEnter=true -> click first, cmdA before text, enter last.
    func testTextInputRolesProduceOrderedPlan() {
        let text = "小姐姐跳舞"
        for focusRole in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"] {
            let res = TypeInputPlanner.makePlan(
                text: text,
                x: 400,
                y: 300,
                clickFirst: true,
                clear: true,
                pressEnter: true,
                screenW: 1920,
                screenH: 1080,
                checkFocus: { () -> (role: String?, isEditable: Bool) in (role: focusRole, isEditable: false) }
            )
            guard case .success(let steps) = res else {
                XCTFail("expected success for \(focusRole), got \(res)")
                continue
            }

            let expectedPoint = MacCoords.pointFromNormalized(x: 400, y: 300, screenW: 1920, screenH: 1080)
            XCTAssertFalse(steps.isEmpty)
            XCTAssertEqual(steps.first, .click(x: expectedPoint.0, y: expectedPoint.1))

            guard let idxClick = steps.firstIndex(of: .click(x: expectedPoint.0, y: expectedPoint.1)),
                  let idxCmdA = steps.firstIndex(of: .cmdA),
                  let idxBackspace = steps.firstIndex(of: .backspace),
                  let idxText = steps.firstIndex(where: { $0 == .unicode(text) }),
                  let idxEnter = steps.firstIndex(of: .enter) else {
                XCTFail("missing required steps for \(focusRole): \(steps)")
                continue
            }
            XCTAssertLessThan(idxClick, idxCmdA)
            XCTAssertLessThan(idxCmdA, idxBackspace)
            XCTAssertLessThan(idxBackspace, idxText)
            XCTAssertLessThan(idxText, idxEnter)
            XCTAssertEqual(steps.last, .enter)

            // Verify 40ms settle after cmd+a and backspace and 60ms after text injection.
            XCTAssertEqual(steps[idxCmdA + 1], .sleepMs(40))
            XCTAssertEqual(steps[idxBackspace + 1], .sleepMs(40))
            XCTAssertEqual(steps[idxText + 1], .sleepMs(60))
        }
    }

    func testIsEditableElementQualifiesEvenForNonStandardRole() {
        let res = TypeInputPlanner.makePlan(
            text: "hi", x: 200, y: 200, clickFirst: false, clear: true, pressEnter: true,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXGroup", isEditable: true) }
        )
        guard case .success(let steps) = res else {
            XCTFail("isEditable=true must be accepted for contenteditable AXGroup")
            return
        }
        XCTAssertTrue(steps.contains(.cmdA))
        XCTAssertTrue(steps.contains(.backspace))
        XCTAssertEqual(steps.last, .enter)
    }

    // (3) (500, 500) is a real coordinate, never a skip sentinel.
    func test500CoordinateIsClickedUnlessClickFirstFalse() {
        let center = MacCoords.pointFromNormalized(x: 500, y: 500, screenW: 1920, screenH: 1080)
        let clicked = TypeInputPlanner.makePlan(
            text: "hi", x: 500, y: 500, clickFirst: true, clear: false, pressEnter: false,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXTextField", isEditable: false) }
        )
        let clickedSteps = stepsOrEmpty(clicked)
        XCTAssertTrue(containsClick(clickedSteps))
        XCTAssertEqual(clickedSteps.first, .click(x: center.0, y: center.1))

        let notClicked = TypeInputPlanner.makePlan(
            text: "hi", x: 500, y: 500, clickFirst: false, clear: false, pressEnter: false,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXTextField", isEditable: false) }
        )
        XCTAssertFalse(containsClick(stepsOrEmpty(notClicked)))

        // Missing either coordinate never triggers a blind click; focus check still required.
        let partialCoord = TypeInputPlanner.makePlan(
            text: "hi", x: 500, y: nil, clickFirst: true, clear: false, pressEnter: false,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXTextField", isEditable: false) }
        )
        XCTAssertFalse(containsClick(stepsOrEmpty(partialCoord)))
        let nilCoord = TypeInputPlanner.makePlan(
            text: "hi", x: nil, y: nil, clickFirst: true, clear: false, pressEnter: false,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXTextField", isEditable: false) }
        )
        XCTAssertFalse(containsClick(stepsOrEmpty(nilCoord)))
    }

    // (4) No coordinates + clear=true (or pressEnter=true) with unfocused input -> refused.
    func testNoCoordinatesClearRejectedWhenFocusNotInput() {
        for clickFirst in [true, false] {
            let res = TypeInputPlanner.makePlan(
                text: "抱怨文字", x: nil, y: nil,
                clickFirst: clickFirst, clear: true, pressEnter: false,
                screenW: 1920, screenH: 1080,
                checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXWebArea", isEditable: false) }
            )
            XCTAssertNotNil(failureReason(res))
            let steps = stepsOrEmpty(res)
            XCTAssertFalse(containsClick(steps))
            XCTAssertFalse(steps.contains(.cmdA))
            XCTAssertFalse(steps.contains(.backspace))
            XCTAssertFalse(containsUnicode(steps))
        }

        let enterOnly = TypeInputPlanner.makePlan(
            text: "", x: nil, y: nil, clickFirst: false, clear: false, pressEnter: true,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXGroup", isEditable: false) }
        )
        XCTAssertNotNil(failureReason(enterOnly))
        XCTAssertFalse(containsEnter(stepsOrEmpty(enterOnly)))

        // Already focused on a text input without coordinates is allowed (no click emitted).
        let alreadyFocused = TypeInputPlanner.makePlan(
            text: "ok", x: nil, y: nil, clickFirst: true, clear: true, pressEnter: false,
            screenW: 1920, screenH: 1080,
            checkFocus: { () -> (role: String?, isEditable: Bool) in (role: "AXSearchField", isEditable: false) }
        )
        let okSteps = stepsOrEmpty(alreadyFocused)
        XCTAssertFalse(containsClick(okSteps))
        XCTAssertTrue(okSteps.contains(.cmdA))
        XCTAssertTrue(okSteps.contains(.unicode("ok")))
    }

    // (5) AXPress role whitelist: text inputs & containers false, explicit action roles true.
    func testAXPressRoleWhitelist() {
        for role in ["AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton"] {
            XCTAssertTrue(PhysicalActionPerformer.isAXPressAllowedRole(role), "\(role) should allow AXPress")
        }
        for role in [
            "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
            "AXGroup", "AXScrollArea", "AXWebArea", "AXWindow", "AXStaticText", "AXRow", "",
        ] {
            XCTAssertFalse(PhysicalActionPerformer.isAXPressAllowedRole(role), "\(role) must not allow AXPress")
        }
        XCTAssertFalse(PhysicalActionPerformer.isAXPressAllowedRole(nil))
    }

    // (6) focus_window NOT_FOUND throws focus_not_found (no app/window activation happens on miss).
    func testFocusWindowNotFoundThrowsInsteadOfReturningOk() {
        let performer = PhysicalActionPerformer()
        let missing = ExecAction(act: "focus_window", app: "QwenDiveNoSuchWindow_9F3A7B21")
        XCTAssertThrowsError(try performer.execute(missing, abortFlag: { false })) { err in
            XCTAssertTrue(String(describing: err).contains("focus_not_found"), "unexpected error: \(err)")
        }
        let empty = ExecAction(act: "focus_window", app: "")
        XCTAssertThrowsError(try performer.execute(empty, abortFlag: { false })) { err in
            XCTAssertTrue(String(describing: err).contains("focus_not_found"), "unexpected error: \(err)")
        }
    }
}
