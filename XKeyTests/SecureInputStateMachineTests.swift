//
//  SecureInputStateMachineTests.swift
//  XKeyTests
//
//  Unit tests for the pure Secure Input decision logic.
//  No NSApplication and no real Secure Input holder required.
//

import XCTest
@testable import XKey

final class SecureInputStateMachineTests: XCTestCase {

    private let holderA: pid_t = 501
    private let holderB: pid_t = 602

    func testSecureInputHeldWhileVietnamese_showsOverlayAndLogs() {
        let old = SecureInputState(pid: 0, vietnamese: true)
        let new = SecureInputState(pid: holderA, vietnamese: true)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "1Password"),
            [.showOverlay(appName: "1Password"), .logHeld(appName: "1Password")]
        )
    }

    func testSecureInputHeldWhileEnglish_logsWithoutOverlay() {
        let old = SecureInputState(pid: 0, vietnamese: false)
        let new = SecureInputState(pid: holderA, vietnamese: false)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "1Password"),
            [.logHeld(appName: "1Password")]
        )
    }

    /// Regression: the old level-triggered code logged "Secure Input released"
    /// every time Vietnamese mode toggled while Secure Input was already off.
    func testTogglingVietnameseWhileSecureInputOff_doesNothing() {
        let old = SecureInputState(pid: 0, vietnamese: false)
        let new = SecureInputState(pid: 0, vietnamese: true)

        XCTAssertEqual(secureInputActions(from: old, to: new, appName: "Unknown"), [])
    }

    func testEnablingVietnameseWhileSecureInputHeld_showsOverlayWithoutRelogging() {
        let old = SecureInputState(pid: holderA, vietnamese: false)
        let new = SecureInputState(pid: holderA, vietnamese: true)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "1Password"),
            [.showOverlay(appName: "1Password")]
        )
    }

    func testDisablingVietnameseWhileSecureInputHeld_hidesOverlay() {
        let old = SecureInputState(pid: holderA, vietnamese: true)
        let new = SecureInputState(pid: holderA, vietnamese: false)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "1Password"),
            [.hideOverlay]
        )
    }

    func testSecureInputReleasedWhileVietnamese_hidesOverlayAndLogs() {
        let old = SecureInputState(pid: holderA, vietnamese: true)
        let new = SecureInputState(pid: 0, vietnamese: true)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "Unknown"),
            [.hideOverlay, .logReleased]
        )
    }

    func testHolderChanges_reshowsOverlayAndLogsNewHolder() {
        let old = SecureInputState(pid: holderA, vietnamese: true)
        let new = SecureInputState(pid: holderB, vietnamese: true)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "Terminal"),
            [.showOverlay(appName: "Terminal"), .logHeld(appName: "Terminal")]
        )
    }

    func testUnchangedState_doesNothing() {
        let state = SecureInputState(pid: holderA, vietnamese: true)

        XCTAssertEqual(secureInputActions(from: state, to: state, appName: "1Password"), [])
    }

    func testHolderChangesWhileVietnameseTurnsOff_hidesOverlayAndLogsNewHolder() {
        let old = SecureInputState(pid: holderA, vietnamese: true)
        let new = SecureInputState(pid: holderB, vietnamese: false)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "Terminal"),
            [.hideOverlay, .logHeld(appName: "Terminal")]
        )
    }

    /// Releasing while the engine is off is the common desync path: the poll stops in
    /// that mode, so the release is first observed later. Logging must still fire on its
    /// own, with no overlay action — the property that keeps logs decoupled from the overlay.
    func testSecureInputReleasedWhileEngineOff_logsWithoutOverlayAction() {
        let old = SecureInputState(pid: holderA, vietnamese: false)
        let new = SecureInputState(pid: 0, vietnamese: false)

        XCTAssertEqual(
            secureInputActions(from: old, to: new, appName: "Unknown"),
            [.logReleased]
        )
    }

    // MARK: - SecureInputFallbackStateMachine

    func testFallback_entersWhenArmedAndSecureInputActivates() {
        var machine = SecureInputFallbackStateMachine()

        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: false,
                             hasActiveComposition: false),
            .none
        )
        XCTAssertFalse(machine.isInFallback)

        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: true,
                             hasActiveComposition: false,
                             allowExit: false),
            .enterFallback
        )
        XCTAssertTrue(machine.isInFallback)

        // Repeated evaluation while Secure Input stays active is idempotent.
        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: true,
                             hasActiveComposition: true),
            .none
        )
        XCTAssertTrue(machine.isInFallback)
    }

    func testFallback_neverExitsMidWordWhileCompositionIsActive() {
        var machine = SecureInputFallbackStateMachine()
        _ = machine.evaluate(isTapArmed: true,
                             secureInputActive: true,
                             hasActiveComposition: false)
        XCTAssertTrue(machine.isInFallback)

        // Secure Input turned off mid-word while IMKit still holds marked text.
        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: false,
                             hasActiveComposition: true,
                             allowExit: true),
            .none
        )
        XCTAssertTrue(machine.isInFallback)

        // Once the word commits, fallback exits cleanly and resumes CGEventTap.
        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: false,
                             hasActiveComposition: false,
                             allowExit: true),
            .exitFallback
        )
        XCTAssertFalse(machine.isInFallback)
    }

    func testFallback_doesNotExitBeforeHandlingKeystrokeMissedBySuspendedTap() {
        var machine = SecureInputFallbackStateMachine()
        _ = machine.evaluate(isTapArmed: true,
                             secureInputActive: true,
                             hasActiveComposition: false)

        // Secure Input cleared just before this keystroke reached IMKit (tap was suspended).
        // Entry evaluation passes allowExit: false so IMKit handles this key first.
        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: false,
                             hasActiveComposition: false,
                             allowExit: false),
            .none
        )
        XCTAssertTrue(machine.isInFallback)

        // After the keystroke completes with no composition, exit is permitted.
        XCTAssertEqual(
            machine.evaluate(isTapArmed: true,
                             secureInputActive: false,
                             hasActiveComposition: false,
                             allowExit: true),
            .exitFallback
        )
        XCTAssertFalse(machine.isInFallback)
    }

    func testFallback_unarmedTapNeverEntersOrExitsFallback() {
        var machine = SecureInputFallbackStateMachine()

        XCTAssertEqual(
            machine.evaluate(isTapArmed: false,
                             secureInputActive: true,
                             hasActiveComposition: false),
            .none
        )
        XCTAssertFalse(machine.isInFallback)
    }

    func testFallback_disarmingClearsFallbackState() {
        var machine = SecureInputFallbackStateMachine()
        _ = machine.evaluate(isTapArmed: true,
                             secureInputActive: true,
                             hasActiveComposition: false)
        XCTAssertTrue(machine.isInFallback)

        XCTAssertEqual(
            machine.evaluate(isTapArmed: false,
                             secureInputActive: true,
                             hasActiveComposition: false),
            .none
        )
        XCTAssertFalse(machine.isInFallback)
    }

    func testShouldBypassIMKitForSecureField_blocksRealSecureFieldsAndSyntheticEvents() {
        XCTAssertTrue(shouldBypassIMKitForSecureField(bundleIdentifier: "com.apple.SecurityAgent",
                                                      isSecureField: false,
                                                      isSyntheticXKeyEvent: false))
        XCTAssertTrue(shouldBypassIMKitForSecureField(bundleIdentifier: "com.google.Chrome",
                                                      isSecureField: true,
                                                      isSyntheticXKeyEvent: false))
        XCTAssertTrue(shouldBypassIMKitForSecureField(bundleIdentifier: "com.apple.TextEdit",
                                                      isSecureField: false,
                                                      isSyntheticXKeyEvent: true))
        XCTAssertFalse(shouldBypassIMKitForSecureField(bundleIdentifier: "com.onicode.desktop",
                                                       isSecureField: false,
                                                       isSyntheticXKeyEvent: false))
        XCTAssertFalse(shouldBypassIMKitForSecureField(bundleIdentifier: nil,
                                                       isSecureField: false,
                                                       isSyntheticXKeyEvent: false))
    }

    // MARK: - Warning Presentation Policy & Subtitles

    func testShouldPresentWarning_suppressesOnlySameProcessAliveHolderInXKeyIM() {
        // Same-app leak in XKeyIM: IMKit fallback works silently -> suppress toast.
        XCTAssertFalse(shouldPresentSecureInputWarning(isXKeyIMFallback: true,
                                                       holderPID: 1001,
                                                       frontmostPID: 1001,
                                                       isHolderAlive: true))
        // Cross-app live holder in XKeyIM: WindowServer blocks IMKit too -> warn.
        XCTAssertTrue(shouldPresentSecureInputWarning(isXKeyIMFallback: true,
                                                      holderPID: 2002,
                                                      frontmostPID: 1001,
                                                      isHolderAlive: true))
        // Dead PID stuck in WindowServer: warn with lock/unlock recovery guidance.
        XCTAssertTrue(shouldPresentSecureInputWarning(isXKeyIMFallback: true,
                                                      holderPID: 27853,
                                                      frontmostPID: 27853,
                                                      isHolderAlive: false))
        // Unknown holder PID (-1): warn.
        XCTAssertTrue(shouldPresentSecureInputWarning(isXKeyIMFallback: true,
                                                      holderPID: -1,
                                                      frontmostPID: 1001,
                                                      isHolderAlive: true))
        // Non-IMKit host (XKey.app): always warn even on same-app leak.
        XCTAssertTrue(shouldPresentSecureInputWarning(isXKeyIMFallback: false,
                                                      holderPID: 1001,
                                                      frontmostPID: 1001,
                                                      isHolderAlive: true))
    }

    func testWarningSubtitle_distinguishesDeadPIDLoginwindowAndLiveApp() {
        let dead = secureInputWarningSubtitle(appName: "PID 27853",
                                              holderPID: 27853,
                                              isHolderAlive: false)
        XCTAssertTrue(dead.contains("27853"))
        XCTAssertTrue(dead.contains("Ctrl+Cmd+Q"))

        let lw = secureInputWarningSubtitle(appName: "loginwindow",
                                            holderPID: 424,
                                            isHolderAlive: true)
        XCTAssertTrue(lw.contains("loginwindow"))
        XCTAssertTrue(lw.contains("Ctrl+Cmd+Q"))

        let app = secureInputWarningSubtitle(appName: "System Settings",
                                             holderPID: 999,
                                             isHolderAlive: true)
        XCTAssertTrue(app.contains("System Settings"))
        XCTAssertTrue(app.contains("Cmd+Q"))
    }
}
