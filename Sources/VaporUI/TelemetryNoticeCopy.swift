/// Words for the telemetry notice and setting, shared by Vapor for Mac and Vapor for iOS.
public enum TelemetryNoticeCopy {
    public static let toggle = "Share anonymous usage data and crash reports"
    public static let notice = "Vapor sends anonymous usage counts and crash reports to vapor.town to find bugs. It never sends prompts, terminal output, file paths, or your e-mail address. Change this in Settings."
    public static let detail = "Counts of app launches, updates, and features used, and crash reports with personal data removed. Never prompts, terminal output, file paths, or your e-mail address. When you are signed in, reports carry your vapor.town account id."
    public static let overridden = "Turned off on this Mac by an environment variable, a managed setting, or a development build."
    public static let promptTitle = "Help improve Vapor"
    public static let promptBody = "Share anonymous usage counts and crash reports with vapor.town. Vapor never sends prompts, terminal output, file paths, or your e-mail address. You can change this in Settings."
}
