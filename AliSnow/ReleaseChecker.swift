import Foundation

enum ReleaseChecker {
    static let releasesPage = URL(string: "https://github.com/Alizhan-T/AliSnow/releases/latest")!

    struct Release: Decodable {
        let tag_name: String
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

    static func availableVersion(current: String, latest: String) throws -> String? {
        guard let installed = components(current), let published = components(latest) else {
            throw URLError(.cannotParseResponse)
        }
        return installed.lexicographicallyPrecedes(published) ? latest : nil
    }

    static func check() async throws -> String? {
        let endpoint = URL(string: "https://api.github.com/repos/Alizhan-T/AliSnow/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let latest = try JSONDecoder().decode(Release.self, from: data)
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return try availableVersion(current: current, latest: latest.tag_name)
    }
}
