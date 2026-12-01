import AppKit
import Foundation

/// Updates the app in place from the latest GitHub release, so every Mac that
/// updates ends up with the same build: the release's zip, byte for byte.
enum Updater {
    struct Release {
        let version: String
        let zipURL: URL
    }

    struct UpdateError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let latestURL = URL(string: "https://api.github.com/repos/amitdeb9/unibuds/releases/latest")!
    /// Redirects to the latest release's tag page. Unlike the API it has no hourly
    /// limit per network, so it's the fallback when the API refuses.
    private static let latestPageURL = URL(string: "https://github.com/amitdeb9/unibuds/releases/latest")!
    private static let installedPath = "/Applications/UniBuds.app"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Finds the latest release; `nil` when this copy is already up to date.
    static func check(completion: @escaping (Result<Release?, Error>) -> Void) {
        checkAPI { result in
            guard case .failure = result else { return completion(result) }
            checkReleasePage { fallback in
                // Report the API's error if the fallback fails too; it explains more.
                if case .failure = fallback { completion(result) } else { completion(fallback) }
            }
        }
    }

    /// Follows the latest-release redirect to its tag and builds the zip's URL from it.
    private static func checkReleasePage(completion: @escaping (Result<Release?, Error>) -> Void) {
        var request = URLRequest(url: latestPageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: request) { _, response, error in
            let result = Result<Release?, Error> {
                guard error == nil, let final = response?.url,
                      final.pathComponents.dropLast().last == "tag" else {
                    throw UpdateError("Could not reach GitHub releases.")
                }
                let tag = final.lastPathComponent
                let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                guard version.compare(currentVersion, options: .numeric) == .orderedDescending else { return nil }
                let zip = URL(string: "https://github.com/amitdeb9/unibuds/releases/download/\(tag)/UniBuds-\(version).zip")!
                return Release(version: version, zipURL: zip)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private static func checkAPI(completion: @escaping (Result<Release?, Error>) -> Void) {
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result = Result<Release?, Error> {
                if let error { throw UpdateError("Could not reach GitHub: \(error.localizedDescription)") }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String else {
                    throw UpdateError(status == 403
                        ? "GitHub's rate limit was reached. Try again in an hour."
                        : "Could not read GitHub releases (HTTP \(status)).")
                }
                let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                guard version.compare(currentVersion, options: .numeric) == .orderedDescending else { return nil }
                let assets = json["assets"] as? [[String: Any]] ?? []
                // The release also carries UnifiedBuds.zip for pre-rename versions; skip it.
                let zip = assets.first { $0["name"] as? String == "UniBuds-\(version).zip" }
                guard let link = zip?["browser_download_url"] as? String, let url = URL(string: link) else {
                    throw UpdateError("Release v\(version) has no app download yet.")
                }
                return Release(version: version, zipURL: url)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    /// Downloads, verifies and installs `release`, then quits so the new copy can
    /// take its place and relaunch. `failure` is only called if something goes wrong
    /// before quitting; nothing is replaced in that case.
    static func install(_ release: Release, failure: @escaping (Error) -> Void) {
        URLSession.shared.downloadTask(with: release.zipURL) { location, response, error in
            // The downloaded file is deleted when this handler returns, so unpack it here.
            let staged = Result { try stage(location: location, response: response, error: error, release: release) }
            Task { @MainActor in
                do {
                    try swapAndRelaunch(with: staged.get())
                } catch {
                    failure(error)
                }
            }
        }.resume()
    }

    /// Unzips the download and checks it is a validly signed UniBuds of the
    /// expected version before anything on disk is touched.
    private static func stage(location: URL?, response: URLResponse?, error: Error?, release: Release) throws -> URL {
        if let error { throw UpdateError("Download failed: \(error.localizedDescription)") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let location else { throw UpdateError("Download failed (HTTP \(status)).") }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("UniBuds-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try run("/usr/bin/ditto", "-x", "-k", location.path, staging.path)

        let app = staging.appendingPathComponent("UniBuds.app")
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info?["CFBundleShortVersionString"] as? String == release.version else {
            throw UpdateError("The download isn't a valid UniBuds v\(release.version).")
        }
        guard (try? run("/usr/bin/codesign", "--verify", "--deep", "--strict", app.path)) != nil else {
            throw UpdateError("The downloaded app's signature is broken.")
        }
        _ = try? run("/usr/bin/xattr", "-dr", "com.apple.quarantine", app.path)
        return app
    }

    /// Hands the swap to a helper that waits for this process to quit, moves the
    /// old copy aside, puts the new one in place (restoring the old one if that
    /// fails) and relaunches whichever copy is there.
    @MainActor private static func swapAndRelaunch(with newApp: URL) throws {
        let current = Bundle.main.bundlePath
        // A dev build or a copy macOS translocated: install the real copy in Applications.
        let destination = current.contains("AppTranslocation") || current.contains(".noindex")
            ? installedPath : current
        let folder = (destination as NSString).deletingLastPathComponent
        guard FileManager.default.isWritableFile(atPath: folder) else {
            throw UpdateError("No permission to replace the app in \(folder).")
        }

        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        rm -rf "$3"
        if [ -e "$2" ] && ! mv "$2" "$3"; then open "$2"; exit 1; fi
        if /usr/bin/ditto "$4" "$2"; then
            rm -rf "$3"
        else
            rm -rf "$2"
            mv "$3" "$2"
        fi
        rm -rf "$5"
        open "$2"
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/bash")
        helper.arguments = ["-c", script, "updater",
                            String(ProcessInfo.processInfo.processIdentifier),
                            destination, destination + ".old", newApp.path,
                            newApp.deletingLastPathComponent().path]
        try helper.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError("\((tool as NSString).lastPathComponent) failed (\(process.terminationStatus)).")
        }
        return process.terminationStatus
    }
}
