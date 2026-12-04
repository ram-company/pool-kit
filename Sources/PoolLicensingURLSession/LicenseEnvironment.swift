import Foundation
@_spi(PoolCLI) package import PoolLicensing

/// The process the check would run in: why it never sends here, or the app it sends for.
package struct LicenseEnvironment: Sendable, Hashable {
    /// Set when no request is ever made in this process.
    package var off: LicenseStatus.Off?
    /// The app's bundle identifier, the `appId` the server checks the key against.
    package var appID: String

    /// An app that checks, for tests of the rules.
    package static func app(_ appID: String) -> LicenseEnvironment { LicenseEnvironment(off: nil, appID: appID) }

    /// This process, read now; `appID` names a process that is not an app bundle and has no bundle identifier.
    package static func current(appID override: String? = nil) -> LicenseEnvironment {
        #if DEBUG
        let debugBuild = true
        #else
        let debugBuild = false
        #endif
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        return evaluate(
            debugBuild: debugBuild, simulator: simulator, mainBundle: Bundle.main.bundleURL, bundleID: Bundle.main.bundleIdentifier,
            override: override, loadedBundles: Bundle.allBundles.map(\.bundleURL), variables: ProcessInfo.processInfo.environment)
    }

    /// What the test runner sets in the process it starts or injects tests into.
    static let testRunnerVariables = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]

    /// Tests are known by what a test run is made of, a loaded `.xctest` bundle or the runner's variables, which a
    /// shipped app never has; not by looking up a test class. An app sends its bundle identifier as the system reports
    /// it; `override` counts only for a process with no bundle identifier.
    static func evaluate(
        debugBuild: Bool, simulator: Bool, mainBundle: URL, bundleID: String?, override: String? = nil, loadedBundles: [URL],
        variables: [String: String]
    ) -> LicenseEnvironment {
        // The server trims what it is sent (JavaScript's trim, which takes a byte-order mark too), so it is the same name.
        let appID = bundleID ?? override?.trimmingCharacters(in: .whitespacesAndNewlines.union(["\u{FEFF}"])) ?? ""
        if debugBuild { return LicenseEnvironment(off: .debugBuild, appID: appID) }
        if simulator { return LicenseEnvironment(off: .simulator, appID: appID) }
        if loadedBundles.contains(where: { $0.pathExtension == "xctest" }) || testRunnerVariables.contains(where: { variables[$0] != nil }) {
            return LicenseEnvironment(off: .tests, appID: appID)
        }
        // An extension has its own container and bundle id: it would count the device twice, under an id no key names.
        let isApp = mainBundle.pathExtension == "app" || (bundleID == nil && override != nil && mainBundle.pathExtension != "appex")
        guard isApp, !appID.isEmpty else { return LicenseEnvironment(off: .notAnApp, appID: appID) }
        guard accepts(appID) else { return LicenseEnvironment(off: .invalidAppID, appID: appID) }
        return LicenseEnvironment(off: nil, appID: appID)
    }

    /// The server's rule for `appId`, so an identifier it answers 400 to is never sent.
    static func accepts(_ appID: String) -> Bool {
        guard (1...155).contains(appID.utf8.count), let first = appID.unicodeScalars.first, isLetterOrDigit(first) else { return false }
        return appID.unicodeScalars.allSatisfy { isLetterOrDigit($0) || $0 == "." || $0 == "-" }
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }
}
