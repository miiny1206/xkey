import Cocoa
import Carbon
import Darwin
import IOKit

struct SecureInputObservation: Equatable, Sendable {
    let isEnabled: Bool
    let holderPID: pid_t
    let holderAppName: String
    let isHolderAlive: Bool

    init(isEnabled: Bool,
         holderPID: pid_t,
         holderAppName: String,
         isHolderAlive: Bool = true) {
        self.isEnabled = isEnabled
        self.holderPID = holderPID
        self.holderAppName = holderAppName
        self.isHolderAlive = isHolderAlive
    }

    static let inactive = SecureInputObservation(isEnabled: false,
                                                 holderPID: 0,
                                                 holderAppName: "Unknown",
                                                 isHolderAlive: true)

    var statePID: pid_t {
        guard isEnabled else { return 0 }
        return holderPID == 0 ? -1 : holderPID
    }

    nonisolated static func == (
        lhs: SecureInputObservation,
        rhs: SecureInputObservation
    ) -> Bool {
        lhs.isEnabled == rhs.isEnabled
            && lhs.holderPID == rhs.holderPID
            && lhs.holderAppName == rhs.holderAppName
            && lhs.isHolderAlive == rhs.isHolderAlive
    }
}

protocol SecureInputDetecting {
    var observation: SecureInputObservation { get }
}

final class SystemSecureInputDetector: SecureInputDetecting {
    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func processName(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    var observation: SecureInputObservation {
        let isEnabled = IsSecureEventInputEnabled()
        guard isEnabled else { return .inactive }

        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else {
            return SecureInputObservation(isEnabled: true,
                                          holderPID: -1,
                                          holderAppName: "Unknown")
        }
        defer { IOObjectRelease(root) }

        guard let value = IORegistryEntryCreateCFProperty(
            root,
            "IOConsoleUsers" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue(),
        let users = value as? [[String: Any]]
        else {
            return SecureInputObservation(isEnabled: true,
                                          holderPID: -1,
                                          holderAppName: "Unknown")
        }

        for user in users {
            guard user["kCGSSessionOnConsoleKey"] as? Bool == true,
                  let value = user["kCGSSessionSecureInputPID"] as? Int,
                  value != 0
            else { continue }

            let pid = pid_t(value)
            let alive = Self.isProcessAlive(pid)
            let app = alive ? NSRunningApplication(processIdentifier: pid) : nil
            let name = app?.localizedName
                ?? app?.bundleIdentifier
                ?? (alive ? Self.processName(for: pid) : nil)
                ?? "PID \(pid)"
            return SecureInputObservation(
                isEnabled: true,
                holderPID: pid,
                holderAppName: name,
                isHolderAlive: alive
            )
        }

        return SecureInputObservation(isEnabled: true,
                                      holderPID: -1,
                                      holderAppName: "Unknown")
    }

    static var isXKeyIMSelectedInputSource: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)
        else { return false }
        let identifier = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        return identifier.hasPrefix("com.codetay.inputmethod.XKey")
    }
}
