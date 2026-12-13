// Single source of the build version. scripts/build-app.sh overwrites this file with the release
// version for the duration of a build and restores it afterwards.
public enum ThermaVersion {
    public static let current = "0.1.0-dev"
}

public enum ThermaIdentifiers {
    public static let appBundleID = "io.github.gitpash.therma"
    public static let helperLabel = "io.github.gitpash.thermad"
    public static let helperBinaryPath = "/Library/PrivilegedHelperTools/io.github.gitpash.thermad"
    public static let helperPlistPath = "/Library/LaunchDaemons/io.github.gitpash.thermad.plist"
    public static let helperLogPath = "/var/log/therma-thermad.log"
    /// Pre-publication identifier; install/uninstall scripts still clean it up.
    public static let legacyHelperLabel = "local.therma.thermad"
}
