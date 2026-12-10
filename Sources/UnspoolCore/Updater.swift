import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A newer build published on the GitHub "latest" release.
public struct UpdateInfo: Sendable, Equatable {
    public var version: String
    public var build: Int
    public var notes: String
    public var assetName: String
    public var assetAPIURL: URL
    public var size: Int64
}

public enum UpdateError: LocalizedError, Equatable {
    case needsToken
    case badToken
    case noBuild
    case noDownload(String)
    case http(Int)
    case install(String)

    public var errorDescription: String? {
        switch self {
        case .needsToken:
            return "Unspool can’t see its releases on GitHub. The repository (github.com/\(Updater.repository)) needs to be public for updates to work."
        case .badToken:
            return "GitHub didn’t accept the access token. It may have expired."
        case .noBuild:
            return "The latest release doesn’t say which build it is."
        case .noDownload(let name):
            return "The latest release has no \(name) to download."
        case .http(let code):
            return "GitHub answered with an error (HTTP \(code)). Try again later."
        case .install(let why):
            return "The update couldn’t be installed: \(why)"
        }
    }
}

public enum Updater {
    public static let repository = "ftrstep1/unspool"
    public static let releasePage = URL(string: "https://github.com/ftrstep1/unspool/releases/tag/latest")!

    /// Build number of the running app (commit time as YYYYMMDDHHMM), 0 when unknown.
    public static var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    public static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// True on Apple Silicon even when this copy is the Intel build running under Rosetta,
    /// so updating also moves people onto the native build.
    public static var isAppleSiliconMac: Bool {
        #if arch(arm64)
        return true
        #elseif canImport(Darwin)
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
        #else
        return false
        #endif
    }

    public static var preferredAssetName: String {
        isAppleSiliconMac ? "Unspool-arm64.zip" : "Unspool-x86_64.zip"
    }

    static func request(_ url: URL, token: String?, accept: String) -> URLRequest {
        let token = token ?? ProcessInfo.processInfo.environment["UNSPOOL_GITHUB_TOKEN"]
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        r.setValue(accept, forHTTPHeaderField: "Accept")
        r.setValue("Unspool-Updater", forHTTPHeaderField: "User-Agent")
        r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let token, !token.isEmpty { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    /// Fetches the latest release. Returns nil when the running build is already current.
    public static func check(token: String?, currentBuild: Int = Updater.currentBuild) async throws -> UpdateInfo? {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/tags/latest")!
        let (data, response) = try await URLSession.shared.data(for: request(url, token: token, accept: "application/vnd.github+json"))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: break
        case 401: throw UpdateError.badToken
        case 403 where token != nil: throw UpdateError.badToken
        case 404: throw (token ?? ProcessInfo.processInfo.environment["UNSPOOL_GITHUB_TOKEN"] ?? "").isEmpty ? UpdateError.needsToken : UpdateError.badToken
        default: throw UpdateError.http(status)
        }
        let info = try parseRelease(data, assetName: preferredAssetName)
        Diagnostics.shared.record("Checked for updates", "running build \(currentBuild), latest build \(info.build) (\(info.assetName))")
        return info.build > currentBuild ? info : nil
    }

    static func parseRelease(_ data: Data, assetName: String) throws -> UpdateInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UpdateError.noBuild }
        let name = root["name"] as? String ?? ""
        let body = root["body"] as? String ?? ""
        func firstMatch(_ pattern: String, in text: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
        // Releases from before the updater existed carry no build number; treat them as build 0.
        let buildText = firstMatch(#"unspool-build:\s*(\d+)"#, in: body) ?? firstMatch(#"build (\d+)"#, in: name)
        let build = buildText.flatMap { Int($0) } ?? 0
        let version = firstMatch(#"Unspool ([0-9][0-9.]*)"#, in: name) ?? "?"
        let notes = body
            .replacingOccurrences(of: #"<!--.*?-->"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let assets = root["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == assetName }),
              let urlString = asset["url"] as? String, let url = URL(string: urlString) else {
            throw UpdateError.noDownload(assetName)
        }
        let size = (asset["size"] as? NSNumber)?.int64Value ?? 0
        return UpdateInfo(version: version, build: build, notes: notes, assetName: assetName, assetAPIURL: url, size: size)
    }

}
