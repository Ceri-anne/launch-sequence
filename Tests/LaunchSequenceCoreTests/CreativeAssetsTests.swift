import Foundation
import Testing
@testable import LaunchSequenceCore

/// A tiny in-memory App Asset Library with one localization's placements.
final class FakeAssetLibrary: @unchecked Sendable {
    let lock = NSLock()
    var images: [String: JSONValue] = [:]       // id -> resource
    var placements: [String: JSONValue] = [:]   // id -> resource
    var nextID = 0
    var processingPolls = 0
    var pollsLeft: [String: Int] = [:]

    func id(_ prefix: String) -> String { nextID += 1; return "\(prefix)\(nextID)" }

    func handle(_ r: URLRequest) throws -> (Data, Int) {
        lock.lock(); defer { lock.unlock() }
        let path = r.url!.path
        let method = r.httpMethod ?? "GET"
        let query = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { query.first { $0.name == name }?.value }
        func doc(_ v: JSONValue) throws -> (Data, Int) { (try v.data(), 200) }
        if r.url!.host != HostPolicy.ascHost { return (Data(), 200) }  // upload chunk
        switch (method, path) {
        case ("GET", "/v1/apps/app1/assetLibrary"):
            return try doc(["data": ["id": "lib1", "type": "appAssetLibraries"]])
        case ("GET", "/v1/appStoreVersionLocalizations/loc1/placements"):
            let type = q("filter[placementType]")
            #expect(q("include") == "image", "placements carry their image only when it's included")
            return try doc(["data": .array(placements.values.filter { type == nil || $0["attributes"]["placementType"].string == type })])
        case ("GET", "/v1/appAssetLibraries/lib1/images"):
            let name = q("filter[referenceName]")
            return try doc(["data": .array(images.values.filter { name == nil || $0["attributes"]["referenceName"].string == name })])
        case ("POST", "/v1/appAssetLibraryImages"):
            let body = try JSONValue.parse(r.httpBody!)
            #expect(body["data"]["attributes"]["category"].string == "CREATIVE_ASSETS")
            #expect(body["data"]["relationships"]["assetLibrary"]["data"]["id"].string == "lib1")
            let id = id("img")
            images[id] = ["id": .string(id), "attributes": ["referenceName": body["data"]["attributes"]["referenceName"],
                                                            "fileSize": body["data"]["attributes"]["fileSize"], "state": "AWAITING_UPLOAD"]]
            let size = body["data"]["attributes"]["fileSize"].int!
            return try doc(["data": ["id": .string(id), "attributes": ["uploadOperations": [["method": "PUT", "url": .string("https://store-1.blobstore.apple.com/\(id)"), "offset": 0, "length": .number(Double(size)), "requestHeaders": []]]]]])
        case ("PATCH", let p) where p.hasPrefix("/v1/appAssetLibraryImages/"):
            let id = String(p.dropFirst("/v1/appAssetLibraryImages/".count))
            images[id] = ["id": .string(id), "attributes": ["referenceName": images[id]!["attributes"]["referenceName"],
                                                            "fileSize": images[id]!["attributes"]["fileSize"], "state": "COMPLETE"]]
            pollsLeft[id] = processingPolls
            return try doc(["data": images[id]!])
        case ("GET", let p) where p.hasPrefix("/v1/appAssetLibraryImages/"):
            let id = String(p.dropFirst("/v1/appAssetLibraryImages/".count))
            if let left = pollsLeft[id], left > 0 {
                pollsLeft[id] = left - 1
                return try doc(["data": ["id": .string(id), "attributes": ["state": "UPLOAD_COMPLETE"]]])
            }
            return try doc(["data": images[id]!])
        case ("POST", "/v1/appAssetLibraryPlacements"):
            let body = try JSONValue.parse(r.httpBody!)
            let type = body["data"]["attributes"]["placementType"]
            #expect(!placements.values.contains { $0["attributes"]["placementType"] == type }, "one placement of each type")
            #expect(body["data"]["relationships"]["appStoreVersionLocalization"]["data"]["id"].string == "loc1")
            let id = id("place")
            placements[id] = ["id": .string(id), "attributes": ["placementType": type],
                              "relationships": ["image": body["data"]["relationships"]["image"]]]
            return try doc(["data": placements[id]!])
        case ("DELETE", let p) where p.hasPrefix("/v1/appAssetLibraryPlacements/"):
            placements[String(p.dropFirst("/v1/appAssetLibraryPlacements/".count))] = nil
            return (Data(), 204)
        default:
            return (try (["errors": [["title": "Not found", "detail": .string("\(method) \(path)")]]] as JSONValue).data(), 404)
        }
    }

    func placedImage(_ kind: CreativeAssets.Kind) -> String? {
        lock.lock(); defer { lock.unlock() }
        return placements.values.first { $0["attributes"]["placementType"].string == kind.rawValue }?["relationships"]["image"]["data"]["id"].string
    }
}

/// The first bytes of a PNG: enough for `PNG.size` and `PNG.hasAlpha`.
func pngHeader(width: Int, height: Int, colourType: UInt8 = 2) -> Data {
    func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    // Built in steps: one long `+` chain is too slow for CI's type checker.
    var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    bytes.append(contentsOf: be32(13))
    bytes.append(contentsOf: Array("IHDR".utf8))
    bytes.append(contentsOf: be32(width))
    bytes.append(contentsOf: be32(height))
    bytes.append(contentsOf: [8, colourType, 0, 0, 0] as [UInt8])
    return Data(bytes)
}

@Suite("Product page images")
struct CreativeAssetsTests {
    func asc(_ fake: FakeAssetLibrary, dryRun: Bool = false) -> (AppStoreConnect, RecordingTransport) {
        let transport = RecordingTransport { try fake.handle($0) }
        let client = ASCClient(credentials: testCredentials(), transport: transport, console: quietConsole, dryRun: dryRun, sleep: { _ in })
        return (AppStoreConnect(client: client, console: quietConsole), transport)
    }

    let header = AppStoreConnect.LocalScreenshot(fileName: "en-header.png", data: Data("header".utf8))

    @Test func uploadsPlacesAndThenLeavesAnUnchangedImageAlone() async throws {
        let fake = FakeAssetLibrary()
        let (asc, transport) = asc(fake)
        let lib = try await asc.assetLibraryID(appID: "app1")
        #expect(lib == "lib1")

        #expect(try await asc.syncCreativeAsset(libraryID: lib, localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .replaced(1))
        #expect(fake.placedImage(.header) == "img1")
        #expect(transport.requests.contains { $0.url!.host == "store-1.blobstore.apple.com" })

        let before = transport.requests.count
        #expect(try await asc.syncCreativeAsset(libraryID: lib, localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .unchanged)
        #expect(transport.requests[before...].allSatisfy { $0.httpMethod == "GET" })
    }

    @Test func aChangedImageReplacesTheOldPlacementAndLeavesTheOtherKindAlone() async throws {
        let fake = FakeAssetLibrary()
        let (asc, _) = asc(fake)
        let search = AppStoreConnect.LocalScreenshot(fileName: "en-search-results.png", data: Data("search".utf8))
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .searchResults, file: search)
        let searchImage = fake.placedImage(.searchResults)

        let newHeader = AppStoreConnect.LocalScreenshot(fileName: "en-header.png", data: Data("HEADER".utf8))
        #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: newHeader) == .replaced(1))
        #expect(fake.placements.count == 2)
        #expect(fake.placedImage(.header) != "img1")
        #expect(fake.placedImage(.searchResults) == searchImage)
    }

    @Test func anImageAlreadyInTheLibraryIsPlacedWithoutUploadingAgain() async throws {
        let fake = FakeAssetLibrary()
        let (asc, transport) = asc(fake)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        fake.placements = [:]   // a new version's localization, say, without a header yet

        let before = transport.requests.count
        #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .replaced(0))
        #expect(fake.placedImage(.header) == "img1")
        #expect(!transport.requests[before...].contains { $0.httpMethod == "POST" && $0.url!.path == "/v1/appAssetLibraryImages" })
    }

    @Test func waitsForAppleToProcessTheImageBeforePlacingIt() async throws {
        let fake = FakeAssetLibrary()
        fake.processingPolls = 3
        let (asc, transport) = asc(fake)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        let steps = transport.requests.filter { $0.url!.host == HostPolicy.ascHost }.compactMap { r -> String? in
            if r.httpMethod == "GET" && r.url!.path.hasPrefix("/v1/appAssetLibraryImages/") { return "poll" }
            if r.httpMethod == "POST" && r.url!.path == "/v1/appAssetLibraryPlacements" { return "place" }
            return nil
        }
        #expect(steps == ["poll", "poll", "poll", "poll", "place"])
    }

    @Test func failedOrArchivedLibraryImagesAreUploadedAgain() async throws {
        for state in ["FAILED", "ARCHIVED", "AWAITING_UPLOAD"] {
            let fake = FakeAssetLibrary()
            let (asc, _) = asc(fake)
            _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
            fake.images["img1"] = ["id": "img1", "attributes": ["referenceName": fake.images["img1"]!["attributes"]["referenceName"], "state": .string(state)]]
            #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .replaced(1), "\(state)")
            #expect(fake.placedImage(.header) != "img1")
        }
    }

    @Test func aFailedPlacementIsReplaced() async throws {
        let fake = FakeAssetLibrary()
        let (asc, _) = asc(fake)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        let id = fake.placements.keys.first!
        fake.placements[id] = ["id": .string(id), "attributes": ["placementType": "PRODUCT_PAGE_HEADER_ASSET", "state": "FAILED"],
                               "relationships": fake.placements[id]!["relationships"]]
        #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .replaced(0))
        #expect(fake.placements[id] == nil)
        #expect(fake.placedImage(.header) == "img1")
    }

    /// An image placed by hand, without launchseq's reference name.
    func placeByHand(_ fake: FakeAssetLibrary, size: Int, state: String = "COMPLETE") {
        fake.images["hand1"] = ["id": "hand1", "attributes": ["referenceName": "Header", "fileSize": .number(Double(size)), "state": .string(state)]]
        fake.placements["place-hand"] = ["id": "place-hand", "attributes": ["placementType": "PRODUCT_PAGE_HEADER_ASSET"],
                                         "relationships": ["image": ["data": ["type": "appAssetLibraryImages", "id": "hand1"]]]]
    }

    @Test func anImagePlacedByHandWithTheSameFileSizeIsLeftAlone() async throws {
        let fake = FakeAssetLibrary()
        placeByHand(fake, size: header.data.count)
        let (asc, transport) = asc(fake)
        #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .unchanged)
        #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" })
        #expect(fake.placedImage(.header) == "hand1")
    }

    @Test func anImagePlacedByHandIsReplacedWhenItsSizeDiffersOrItFailed() async throws {
        for (size, state) in [(header.data.count + 1, "COMPLETE"), (header.data.count, "FAILED")] {
            let fake = FakeAssetLibrary()
            placeByHand(fake, size: size, state: state)
            let (asc, _) = asc(fake)
            #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header) == .replaced(1))
            #expect(fake.placements["place-hand"] == nil)
            #expect(fake.placedImage(.header) != "hand1")
        }
    }

    @Test func anImageLaunchseqPlacedIsReplacedWhenItChangesEvenAtTheSameSize() async throws {
        let fake = FakeAssetLibrary()
        let (asc, _) = asc(fake)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        let sameSize = AppStoreConnect.LocalScreenshot(fileName: "en-header.png", data: Data("HEADER".utf8))
        #expect(sameSize.data.count == header.data.count)
        #expect(try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: sameSize) == .replaced(1))
        #expect(fake.placedImage(.header) != "img1")
    }

    @Test func dryRunOnlyReads() async throws {
        let fake = FakeAssetLibrary()
        let (asc, transport) = asc(fake, dryRun: true)
        _ = try await asc.syncCreativeAsset(libraryID: "lib1", localizationID: "loc1", locale: "en-GB", kind: .header, file: header)
        #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    // MARK: Local files

    func config(dir: String? = "Creative") throws -> Config {
        var yml = try fixture("launchseq.yml")
        if let dir { yml = yml.replacingOccurrences(of: "  primary_locale: en-GB\n", with: "  primary_locale: en-GB\n  creative_assets_dir: \(dir)\n") }
        return try Config.parse(yml)
    }

    func write(_ data: Data, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    @Test func findsEachLanguagesImagesAndChecksTheirSizes() throws {
        let root = try tempDir()
        let config = try config()
        try write(pngHeader(width: 3840, height: 1646), "Creative/en/header.png", in: root)
        try write(pngHeader(width: 1920, height: 1280), "Creative/en/search-results.png", in: root)
        try write(pngHeader(width: 3840, height: 2160), "Creative/fr/header.png", in: root)
        try write(pngHeader(width: 3840, height: 2560, colourType: 6), "Creative/fr/search-results.png", in: root)

        #expect(try CreativeAssets.files(config: config, root: root, language: "en").map(\.kind) == [.header, .searchResults])
        #expect(try CreativeAssets.files(config: config, root: root, language: "cy").isEmpty)
        let problems = try CreativeAssets.validate(config: config, root: root)
        #expect(problems == [
            "Creative/fr/header.png is 3840×2160; a Header image must be 3840×1646",
            "Creative/fr/search-results.png has an alpha channel; App Store Connect wants Search Results images without one",
        ])
    }

    @Test func withoutTheSettingNothingIsManaged() throws {
        let config = try config(dir: nil)
        #expect(config.appStore.creativeAssetsDir == nil)
        #expect(try CreativeAssets.files(config: config, root: try tempDir(), language: "en").isEmpty)
        #expect(throws: LaunchError.self) { try self.config(dir: "../outside") }
    }

    @Test func summaryListsTheProductPageImages() throws {
        let lines = try Liftoff(ctx: Context(config: try config(), root: try tempDir(), console: quietConsole, runner: DoctorRunner(), dryRun: false),
                                options: .init())
            .summary(build: "42", locales: ["en-GB"], screenshots: nil, productPage: ["en-GB header + search results"], appID: "1")
        #expect(lines.contains("Product page: en-GB header + search results"))
    }
}
