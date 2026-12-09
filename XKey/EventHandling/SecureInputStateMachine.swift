//
//  SecureInputStateMachine.swift
//  XKey
//
//  Pure decision logic for Secure Input warnings.
//  Deliberately free of AppKit and IOKit so it can be unit tested without
//  NSApplication or a real Secure Input holder.
//

import Darwin

enum SecureInputTransition: Equatable, Sendable {
    case becameActive(SecureInputObservation)
    case holderChanged(SecureInputObservation)
    case becameInactive
}

struct SecureInputStateMachine {
    private var state: SecureInputState
    private var observation: SecureInputObservation

    init(initialObservation: SecureInputObservation = .inactive) {
        state = SecureInputState(pid: initialObservation.statePID, vietnamese: true)
        observation = initialObservation
    }

    var isActive: Bool {
        state.pid != 0
    }

    mutating func evaluate(_ observation: SecureInputObservation) -> SecureInputTransition? {
        let previous = state
        let previousObservation = self.observation
        let next = SecureInputState(pid: observation.statePID, vietnamese: true)
        let actions = secureInputActions(from: previous,
                                         to: next,
                                         appName: observation.holderAppName)
        state = next
        self.observation = observation
        if actions.contains(.logReleased) {
            return .becameInactive
        }
        if actions.contains(where: { if case .logHeld = $0 { return true }; return false }) {
            return previous.pid == 0
                ? .becameActive(observation)
                : .holderChanged(observation)
        }
        if observation.isEnabled && observation != previousObservation {
            return .holderChanged(observation)
        }
        return nil
    }
}

/// Everything that decides whether a Secure Input warning is warranted.
struct SecureInputState: Equatable {
    /// PID of the process holding Secure Input; 0 when Secure Input is off.
    var pid: pid_t = 0
    /// Whether XKey is currently in Vietnamese mode.
    var vietnamese: Bool = false
}

/// A side effect for the caller to perform. The state machine never performs them itself.
enum SecureInputAction: Equatable {
    case showOverlay(appName: String)
    case hideOverlay
    case logHeld(appName: String)
    case logReleased
}

/// Decide which side effects a state transition warrants.
///
/// Edge-triggered: an unchanged state yields no actions. That is what makes the
/// caller safe to invoke from a poll timer and several event hooks at once.
///
/// `appName` describes the holder in `new`, and is ignored when `new.pid == 0`.
func secureInputActions(from old: SecureInputState,
                        to new: SecureInputState,
                        appName: String) -> [SecureInputAction] {
    guard new != old else { return [] }

    var actions: [SecureInputAction] = []

    // The overlay is visible only while Secure Input is held AND the XKey engine is on.
    // Note `vietnamese` means "the XKey engine is on", not "the user types Vietnamese":
    // XKeyIM mode also clears it while the user keeps typing Vietnamese through IMKit.
    if new.pid != 0 && new.vietnamese {
        actions.append(.showOverlay(appName: appName))
    } else if old.pid != 0 && old.vietnamese {
        actions.append(.hideOverlay)
    }

    // Log only when the holder itself changes. Keying this off the whole state
    // would log a spurious "released" every time Vietnamese mode toggles.
    if new.pid != old.pid {
        actions.append(new.pid != 0 ? .logHeld(appName: appName) : .logReleased)
    }

    return actions
}

/// Transition emitted when XKeyIM switches between its armed CGEventTap and IMKit
/// fallback while macOS Secure Event Input blinds the tap.
enum SecureInputFallbackAction: Equatable, Sendable {
    case none
    case enterFallback
    case exitFallback
}

/// Pure state machine governing automatic CGEventTap ↔ IMKit fallback in XKeyIM.
///
/// While Secure Input is held (commonly leaked by background Electron/Chromium apps
/// or password managers), macOS blinds CGEventTap system-wide but continues delivering
/// normal text-field keystrokes to IMKit. Suspending the tap on entry guarantees the
/// two channels never race or double-process a keystroke if Secure Input flickers off;
/// keeping fallback active until any in-progress IMKit composition commits avoids
/// splitting a word across channels.
struct SecureInputFallbackStateMachine: Equatable, Sendable {
    private(set) var isInFallback: Bool = false

    /// Evaluate whether the armed CGEventTap should suspend into IMKit fallback or
    /// resume from it.
    /// - Parameters:
    ///   - isTapArmed: Whether XKeyIM currently owns the CGEventTap.
    ///   - secureInputActive: Current result of `IsSecureEventInputEnabled()`.
    ///   - hasActiveComposition: True while IMKit has uncommitted marked text or queued
    ///     events waiting on async context resolution.
    ///   - allowExit: Pass `false` at the *start* of an IMKit keystroke handler so a
    ///     keystroke that already bypassed the suspended tap is never dropped on the
    ///     floor; pass `true` after finishing a keystroke, on idle polls, or on commit/
    ///     deactivation.
    mutating func evaluate(isTapArmed: Bool,
                           secureInputActive: Bool,
                           hasActiveComposition: Bool,
                           allowExit: Bool = true) -> SecureInputFallbackAction {
        guard isTapArmed else {
            isInFallback = false
            return .none
        }

        if !isInFallback {
            guard secureInputActive else { return .none }
            isInFallback = true
            return .enterFallback
        }

        guard allowExit, !secureInputActive, !hasActiveComposition else {
            return .none
        }
        isInFallback = false
        return .exitFallback
    }

    mutating func reset() {
        isInFallback = false
    }
}

/// Pure guard deciding whether an IMKit keystroke must bypass Vietnamese transformation
/// for a real password / secure text input or an already-injected XKey synthetic event.
///
/// Note: AppKit (`NSSecureTextField`), Chromium/Electron (`TEXT_INPUT_TYPE_PASSWORD`),
/// WebKit, and Gecko already suppress `NSTextInputContext` / restrict to ASCII-capable
/// sources in real password fields, so those keystrokes never reach `IMKInputController`.
/// Checking `com.apple.SecurityAgent` and `AXSecureTextField` adds defense-in-depth for
/// custom password controls while letting leaked system-wide Secure Input keep typing.
func shouldBypassIMKitForSecureField(bundleIdentifier: String?,
                                      isSecureField: Bool,
                                      isSyntheticXKeyEvent: Bool) -> Bool {
    if isSyntheticXKeyEvent {
        return true
    }
    if bundleIdentifier == "com.apple.SecurityAgent" {
        return true
    }
    return isSecureField
}

/// Decide whether the Secure Input warning overlay should be shown.
///
/// Measured on macOS:
/// - In XKey.app (`CGEventTap` only), any Secure Input holder blinds the tap → always warn.
/// - In XKeyIM (`IMKit` fallback), macOS still delivers keystrokes to `IMKInputController`
///   when the frontmost app itself leaked `EnableSecureEventInput()` (same-process holder),
///   so typing succeeds silently without a warning. When a *different* or *dead* PID holds
///   `kCGSSessionSecureInputPID`, macOS blocks both `CGEventTap` and third-party `IMKit`
///   at the WindowServer level → warn the user with recovery steps.
func shouldPresentSecureInputWarning(isXKeyIMFallback: Bool,
                                     holderPID: pid_t,
                                     frontmostPID: pid_t,
                                     isHolderAlive: Bool) -> Bool {
    guard isXKeyIMFallback else { return true }
    if isHolderAlive && holderPID > 0 && frontmostPID > 0 && holderPID == frontmostPID {
        return false
    }
    return true
}

/// Actionable warning subtitle describing who holds Secure Input and how to clear it.
func secureInputWarningSubtitle(appName: String,
                                holderPID: pid_t,
                                isHolderAlive: Bool) -> String {
    if !isHolderAlive && holderPID > 0 {
        return "PID \(holderPID) đã tắt nhưng macOS vẫn kẹt — nhấn Ctrl+Cmd+Q rồi mở bằng mật khẩu"
    }
    if appName.lowercased() == "loginwindow" {
        return "loginwindow đang giữ Secure Input — nhấn Ctrl+Cmd+Q rồi mở bằng mật khẩu"
    }
    return "\(appName) đang chặn XKey xử lý Tiếng Việt — thử thoát \(appName) (Cmd+Q)"
}
