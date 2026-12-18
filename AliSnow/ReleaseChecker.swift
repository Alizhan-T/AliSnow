import Foundation

enum ReleaseChecker {
    static let releasesPage = URL(string: "https://github.com/Alizhan-T/AliSnow/releases/latest")!

    struct Release: Decodable {
        let tag_name: String
    }

    enum CheckError: Error, Equatable {
        /// GitHub refused the anonymous request (HTTP 403/429), usually because of the hourly rate limit.
        case rateLimited
        case badResponse
        case unparsableVersion
    }

    struct Version: Equatable {
        var core: [Int]
        /// Pre-release label after "-", e.g. "beta.1" in "1.4.0-beta.1". Build metadata after "+" is ignored.
        var prerelease: String?
    }

    static func parse(_ version: String) -> Version? {
        var raw = Substring(version.trimmingCharacters(in: .whitespacesAndNewlines))
        if raw.hasPrefix("v") || raw.hasPrefix("V") { raw = raw.dropFirst() }
        if let plus = raw.firstIndex(of: "+") { raw = raw[..<plus] }
        var prerelease: String?
        if let dash = raw.firstIndex(of: "-") {
            let label = raw[raw.index(after: dash)...]
            guard !label.isEmpty else { return nil }
            prerelease = String(label)
            raw = raw[..<dash]
        }
        guard let core = components(String(raw)) else { return nil }
        return Version(core: core, prerelease: prerelease)
    }

    static func components(_ version: String) -> [Int]? {
        let raw = version.hasPrefix("v") ? String(version.dropFirst()) : version
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let values = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        return values.count == 3 ? values : nil
    }

    /// Returns `latest` when it is newer than `current`, otherwise nil.
    /// A pre-release (1.4.0-beta.1) is older than the stable release with the same core (1.4.0).
    static func availableVersion(current: String, latest: String) throws -> String? {
        guard let installed = parse(current), let published = parse(latest) else {
            throw CheckError.unparsableVersion
        }
        if installed.core != published.core {
            return installed.core.lexicographicallyPrecedes(published.core) ? latest : nil
        }
        // Same core: only a stable release supersedes an installed pre-release.
        return installed.prerelease != nil && published.prerelease == nil ? latest : nil
    }

    static func check() async throws -> String? {
        let endpoint = URL(string: "https://api.github.com/repos/Alizhan-T/AliSnow/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AliSnow", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            break
        case 403, 429:
            throw CheckError.rateLimited
        default:
            throw CheckError.badResponse
        }
        let latest = try JSONDecoder().decode(Release.self, from: data)
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return try availableVersion(current: current, latest: latest.tag_name)
    }
}
