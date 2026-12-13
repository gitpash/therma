import Foundation

public enum HelperInstallAction: String, Sendable {
    case install, uninstall

    public var scriptName: String { self == .install ? "install-helper.sh" : "uninstall-helper.sh" }
    public var prompt: String {
        self == .install
            ? "Therma needs administrator rights to install its fan-control helper."
            : "Therma needs administrator rights to remove its fan-control helper."
    }
}

public enum HelperInstallOutcome: Equatable, Sendable {
    case success(String)
    case cancelled
    case failure(String)
}

/// Builds the `osascript … with administrator privileges` invocation for the bundled install scripts.
/// The script path is quoted twice (shell, then AppleScript string literal); it comes from `Bundle.main`,
/// never from user input, and control characters are rejected outright.
public enum HelperInstaller {
    public static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func appleScriptLiteral(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }

    static func hasControlCharacters(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    public static func scriptPath(_ action: HelperInstallAction, resourcesDir: String) -> String {
        (resourcesDir as NSString).appendingPathComponent(action.scriptName)
    }

    /// The command line executed as root by `do shell script`.
    public static func shellCommand(_ action: HelperInstallAction, resourcesDir: String) -> String? {
        let path = scriptPath(action, resourcesDir: resourcesDir)
        guard !hasControlCharacters(path), path.hasPrefix("/") else { return nil }
        return "/bin/bash " + shellQuote(path)
    }

    /// Arguments for `/usr/bin/osascript` (no shell involved when launching it).
    public static func osascriptArguments(_ action: HelperInstallAction, resourcesDir: String) -> [String]? {
        guard let cmd = shellCommand(action, resourcesDir: resourcesDir) else { return nil }
        let script = "do shell script \(appleScriptLiteral(cmd)) with prompt \(appleScriptLiteral(action.prompt)) with administrator privileges"
        return ["-e", script]
    }

    public static func classify(exitCode: Int32, stdout: String, stderr: String) -> HelperInstallOutcome {
        if exitCode == 0 { return .success(stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if stderr.contains("(-128)") || stderr.localizedCaseInsensitiveContains("User canceled") { return .cancelled }
        let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(msg.isEmpty ? "exit code \(exitCode)" : msg)
    }

    /// Runs the action. Blocks until the admin prompt is answered and the script finishes: call off the main thread.
    public static func run(_ action: HelperInstallAction, resourcesDir: String) -> HelperInstallOutcome {
        guard let args = osascriptArguments(action, resourcesDir: resourcesDir) else {
            return .failure("unsafe or relative path to \(action.scriptName)")
        }
        guard FileManager.default.fileExists(atPath: scriptPath(action, resourcesDir: resourcesDir)) else {
            return .failure("\(action.scriptName) not found in the app bundle (use a release build of Therma.app)")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return .failure("cannot launch osascript: \(error)") }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return classify(
            exitCode: p.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self), stderr: String(decoding: errData, as: UTF8.self))
    }
}
