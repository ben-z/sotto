import Foundation

/// Captured at packaging time; reading this never invokes Git.
enum BuildInfo {
    static let releaseVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    static let displayVersion = releaseVersion ?? "Development"

    private static let revision = Bundle.main.object(forInfoDictionaryKey: "SottoGitRevision") as? String ?? "unpackaged"
    static let version = "\(displayVersion) (\(revision))"
    static let diagnostics = "Sotto \(version) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
}
