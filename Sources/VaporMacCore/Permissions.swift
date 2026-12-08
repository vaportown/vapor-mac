import Foundation

/// The macOS permissions Vapor asks for. Vapor needs no Accessibility, Input Monitoring or
/// Screen Recording access: its shortcut uses a Carbon hot key, which needs none.
public enum PermissionKind: String, CaseIterable, Sendable {
    case automation
    case notifications
    case microphone
    case loginItem

    public var title: String {
        switch self {
        case .automation: return "Control Rex"
        case .notifications: return "Notifications"
        case .microphone: return "Microphone"
        case .loginItem: return "Open at login"
        }
    }

    /// Why Vapor asks, in the words the row shows before anyone clicks.
    public var reason: String {
        switch self {
        case .automation: return "Click a session to jump straight to its Rex pane."
        case .notifications: return "Hear when a session needs you or finishes, even when Vapor is closed."
        case .microphone: return "Hold the dictation key to speak a prompt. Speech stays on this Mac."
        case .loginItem: return "Keep Vapor in the menu bar after you restart."
        }
    }

    /// Recommended permissions are preselected; optional ones wait for the person.
    public var isRecommended: Bool { self != .microphone }

    /// The System Settings pane where a denied permission is turned back on.
    public var settingsURL: URL {
        switch self {
        case .automation:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
        case .notifications:
            return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .loginItem:
            return URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
        }
    }
}

public enum PermissionStatus: Equatable, Sendable {
    case granted
    /// macOS will show its own prompt when asked.
    case notDetermined
    /// Refused before; only System Settings can turn it back on.
    case denied
    /// Waiting on the person in System Settings, such as a login item to approve.
    case needsApproval
    /// Can't be asked yet, with what to do first.
    case unavailable(String)

    public var isGranted: Bool { self == .granted }

    /// The button a row shows for this status, if any.
    public var actionLabel: String? {
        switch self {
        case .granted, .unavailable: return nil
        case .notDetermined: return "Allow"
        case .denied, .needsApproval: return "Open Settings"
        }
    }

    public var opensSettings: Bool { self == .denied || self == .needsApproval }
}

/// The pages of the first-run welcome window.
public enum OnboardingPage: Int, CaseIterable, Sendable {
    case welcome
    case install
    case permissions
    case ready

    public var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .install: return "Install"
        case .permissions: return "Permissions"
        case .ready: return "Try it"
        }
    }

    public var next: OnboardingPage? { OnboardingPage(rawValue: rawValue + 1) }
    public var previous: OnboardingPage? { OnboardingPage(rawValue: rawValue - 1) }
}

public enum OnboardingPolicy {
    public static let completedKey = "vapor.onboarding.completed.v1"

    /// Shows the welcome on a new install only. Someone updating from a version without
    /// it already has Vapor set up, so it stays out of their way; Settings can open it.
    public static func showsAtLaunch(completed: Bool, existingDefaultsKeys: some Sequence<String>) -> Bool {
        guard !completed else { return false }
        return !existingDefaultsKeys.contains { $0.hasPrefix("vapor.") && $0 != completedKey }
    }
}
