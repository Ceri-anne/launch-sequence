import Foundation

/// The product page Header and Search Results images (iOS 27 and later), one of each per
/// language at `<creative_assets_dir>/<lang>/header.png` and `search-results.png`. Either
/// can be left out: App Store Connect then keeps whatever that locale already has.
public enum CreativeAssets {
    public enum Kind: String, CaseIterable, Sendable {
        case header = "PRODUCT_PAGE_HEADER_ASSET"
        case searchResults = "APP_STORE_SEARCH_RESULTS_ASSET"

        public var fileName: String { self == .header ? "header.png" : "search-results.png" }
        public var label: String { self == .header ? "Header" : "Search Results" }

        /// Apple's spec: the header is 3840×1646; the search results image is 3:2, from
        /// 1920×1280 up to 3840×2560.
        func sizeProblem(width w: Int, height h: Int) -> String? {
            switch self {
            case .header:
                return w == 3840 && h == 1646 ? nil : "must be 3840×1646"
            case .searchResults:
                return w * 2 == h * 3 && w >= 1920 && w <= 3840 ? nil : "must be 3:2, from 1920×1280 to 3840×2560"
            }
        }
    }

    public struct File: Sendable { public var kind: Kind; public var url: URL; public var relativePath: String }

    /// The images present for one language, header first.
    public static func files(config: Config, root: URL, language: String) throws -> [File] {
        guard let dir = config.appStore.creativeAssetsDir else { return [] }
        let folder = try SafePath.resolve("\(dir)/\(language)", under: root)
        return Kind.allCases.compactMap { kind in
            let url = folder.appendingPathComponent(kind.fileName)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return File(kind: kind, url: url, relativePath: "\(dir)/\(language)/\(kind.fileName)")
        }
    }

    /// Size and format problems in the images that are there. Missing ones aren't a problem.
    public static func validate(config: Config, root: URL) throws -> [String] {
        var problems: [String] = []
        for language in config.languages where language.ascLocale != nil {
            for file in try files(config: config, root: root, language: language.code) {
                guard let data = FileManager.default.contents(atPath: file.url.path), let size = PNG.size(of: data) else {
                    problems.append("\(file.relativePath) isn't a PNG"); continue
                }
                if let problem = file.kind.sizeProblem(width: size.width, height: size.height) {
                    problems.append("\(file.relativePath) is \(size.width)×\(size.height); a \(file.kind.label) image \(problem)")
                }
                if PNG.hasAlpha(data) {
                    problems.append("\(file.relativePath) has an alpha channel; App Store Connect wants \(file.kind.label) images without one")
                }
            }
        }
        return problems
    }
}
