import CryptoKit
import Foundation

/// The App Store Connect operations liftoff needs. Each one reads first and only
/// changes what differs, so running liftoff again after a failure is safe.
public struct AppStoreConnect: Sendable {
    public let client: ASCClient
    let console: Console

    public init(client: ASCClient, console: Console) {
        self.client = client; self.console = console
    }

    // MARK: App

    public func appID(bundleID: String, configured: String?) async throws -> String {
        let apps = try await client.getAll("/v1/apps", query: [("filter[bundleId]", bundleID), ("fields[apps]", "bundleId,name")])
        guard let app = apps.first(where: { $0["attributes"]["bundleId"].string == bundleID }), let id = app["id"].string else {
            throw LaunchError.api("No app with bundle ID \(bundleID) in this App Store Connect account")
        }
        if let configured, configured != id {
            throw LaunchError.config("`app_store.app_id` is \(configured) but \(bundleID) is app \(id)")
        }
        return id
    }

    // MARK: Version

    static let editableStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"]

    public struct Version: Sendable {
        public var id: String
        public var versionString: String
        public var state: String
        /// In a dry run the new version doesn't exist yet. App Store Connect copies the latest
        /// version's localizations into a new one, so the preview compares against those.
        public var previewFrom: String? = nil
    }

    static func state(of v: JSONValue) -> String {
        v["attributes"]["appVersionState"].string ?? v["attributes"]["appStoreState"].string ?? "UNKNOWN"
    }

    /// Finds the version, reuses an editable one, or creates it.
    public func prepareVersion(appID: String, version: String, platform: String, releaseType: String) async throws -> Version {
        let versions = try await client.getAll("/v1/apps/\(appID)/appStoreVersions", query: [("filter[platform]", platform)])
        if let existing = versions.first(where: { $0["attributes"]["versionString"].string == version }), let id = existing["id"].string {
            let state = Self.state(of: existing)
            guard Self.editableStates.contains(state) else {
                throw LaunchError.precondition("Version \(version) already exists in App Store Connect in state \(state), so it can't be edited")
            }
            console.ok("Using existing App Store version \(version) (\(state))")
            if existing["attributes"]["releaseType"].string != releaseType {
                try await client.patch("/v1/appStoreVersions/\(id)", ["data": ["type": "appStoreVersions", "id": .string(id), "attributes": ["releaseType": .string(releaseType)]]])
            }
            return Version(id: id, versionString: version, state: state)
        }
        if let other = versions.first(where: { Self.editableStates.contains(Self.state(of: $0)) }), let id = other["id"].string {
            let old = other["attributes"]["versionString"].string ?? "?"
            try console.require("App Store Connect already has an editable version \(old). Rename it to \(version)?")
            try await client.patch("/v1/appStoreVersions/\(id)", ["data": ["type": "appStoreVersions", "id": .string(id), "attributes": ["versionString": .string(version), "releaseType": .string(releaseType)]]])
            return Version(id: id, versionString: version, state: Self.state(of: other))
        }
        let created = try await client.post("/v1/appStoreVersions", [
            "data": [
                "type": "appStoreVersions",
                "attributes": ["platform": .string(platform), "versionString": .string(version), "releaseType": .string(releaseType)],
                "relationships": ["app": ["data": ["type": "apps", "id": .string(appID)]]],
            ],
        ])
        guard let id = created["data"]["id"].string else { throw LaunchError.api("Creating version \(version) returned no ID") }
        if client.dryRun {
            func semver(_ v: JSONValue) -> SemVer { SemVer(marketing: v["attributes"]["versionString"].string ?? "") ?? SemVer(0, 0, 0) }
            let latest = versions.max { semver($0) < semver($1) }?["id"].string
            return Version(id: id, versionString: version, state: "PREPARE_FOR_SUBMISSION", previewFrom: latest)
        }
        console.ok("Created App Store version \(version)")
        return Version(id: id, versionString: version, state: "PREPARE_FOR_SUBMISSION")
    }

    public func setPhasedRelease(versionID: String, enabled: Bool) async throws {
        let current = try await client.get("/v1/appStoreVersions/\(versionID)/appStoreVersionPhasedRelease")
        let existingID = current["data"]["id"].string
        switch (enabled, existingID) {
        case (true, nil):
            try await client.post("/v1/appStoreVersionPhasedReleases", [
                "data": [
                    "type": "appStoreVersionPhasedReleases",
                    "attributes": ["phasedReleaseState": "INACTIVE"],
                    "relationships": ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": .string(versionID)]]],
                ],
            ])
            console.done("Phased release on", dryRun: client.dryRun)
        case (false, let id?):
            try await client.delete("/v1/appStoreVersionPhasedReleases/\(id)")
            console.done("Phased release off", dryRun: client.dryRun)
        default:
            console.ok("Phased release already \(enabled ? "on" : "off")")
        }
    }

    // MARK: Copy

    /// Updates version-level copy (description, keywords, what's new, promo text, URLs).
    /// Returns the localization ID for each locale, for screenshots.
    public func syncVersionLocalizations(versionID: String, metadata: [LocaleMetadata], isFirstVersion: Bool, readFrom: String? = nil) async throws -> [String: String] {
        let existing = try await client.getAll("/v1/appStoreVersions/\(readFrom ?? versionID)/appStoreVersionLocalizations")
        var ids: [String: String] = [:]
        for m in metadata {
            var attrs: [String: JSONValue] = [:]
            func set(_ key: String, _ field: LocaleMetadata.Field) { if let v = m[field] { attrs[key] = .string(v) } }
            set("description", .description)
            set("keywords", .keywords)
            set("promotionalText", .promotionalText)
            set("supportUrl", .supportURL)
            set("marketingUrl", .marketingURL)
            if !isFirstVersion { set("whatsNew", .releaseNotes) }

            if let loc = existing.first(where: { $0["attributes"]["locale"].string == m.locale }), let id = loc["id"].string {
                ids[m.locale] = id
                let changed = attrs.filter { loc["attributes"][$0.key] != $0.value }
                if changed.isEmpty { console.ok("\(m.locale): version copy already up to date"); continue }
                try await client.patch("/v1/appStoreVersionLocalizations/\(id)", ["data": ["type": "appStoreVersionLocalizations", "id": .string(id), "attributes": .object(changed)]])
                console.done("\(m.locale): updated \(changed.keys.sorted().joined(separator: ", "))", dryRun: client.dryRun)
            } else {
                attrs["locale"] = .string(m.locale)
                let created = try await client.post("/v1/appStoreVersionLocalizations", [
                    "data": [
                        "type": "appStoreVersionLocalizations",
                        "attributes": .object(attrs),
                        "relationships": ["appStoreVersion": ["data": ["type": "appStoreVersions", "id": .string(versionID)]]],
                    ],
                ])
                ids[m.locale] = created["data"]["id"].string
                console.done("\(m.locale): added localization", dryRun: client.dryRun)
            }
        }
        return ids
    }

    /// Updates app-level copy (name, subtitle, privacy URL) on the editable App Info.
    public func syncAppInfoLocalizations(appID: String, metadata: [LocaleMetadata]) async throws {
        let infos = try await client.getAll("/v1/apps/\(appID)/appInfos")
        let liveStates: Set<String> = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_INFO"]
        let editable = infos.first(where: { !liveStates.contains($0["attributes"]["state"].string ?? $0["attributes"]["appStoreState"].string ?? "") })
        // A dry run hasn't created the version, so there's no editable App Info yet: preview against the live one.
        guard let info = editable ?? (client.dryRun ? infos.first : nil), let infoID = info["id"].string else {
            throw LaunchError.api("No editable App Info found. It usually appears once a new version has been created.")
        }
        let existing = try await client.getAll("/v1/appInfos/\(infoID)/appInfoLocalizations")
        for m in metadata {
            var attrs: [String: JSONValue] = [:]
            if let v = m[.name] { attrs["name"] = .string(v) }
            if let v = m[.subtitle] { attrs["subtitle"] = .string(v) }
            if let v = m[.privacyURL] { attrs["privacyPolicyUrl"] = .string(v) }
            if let loc = existing.first(where: { $0["attributes"]["locale"].string == m.locale }), let id = loc["id"].string {
                let changed = attrs.filter { loc["attributes"][$0.key] != $0.value }
                if changed.isEmpty { continue }
                try await client.patch("/v1/appInfoLocalizations/\(id)", ["data": ["type": "appInfoLocalizations", "id": .string(id), "attributes": .object(changed)]])
                console.done("\(m.locale): updated \(changed.keys.sorted().joined(separator: ", "))", dryRun: client.dryRun)
            } else {
                attrs["locale"] = .string(m.locale)
                try await client.post("/v1/appInfoLocalizations", [
                    "data": [
                        "type": "appInfoLocalizations",
                        "attributes": .object(attrs),
                        "relationships": ["appInfo": ["data": ["type": "appInfos", "id": .string(infoID)]]],
                    ],
                ])
                console.done("\(m.locale): added app info localization", dryRun: client.dryRun)
            }
        }
    }

    // MARK: Screenshots

    public struct LocalScreenshot: Sendable {
        public var fileName: String
        public var data: Data
        public var md5: String { Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        public init(fileName: String, data: Data) { self.fileName = fileName; self.data = data }
    }

    public enum ScreenshotResult: Equatable, Sendable { case unchanged, replaced(Int) }

    /// How a set in App Store Connect compares with the local files.
    public enum SetCheck: Equatable, Sendable {
        case matches
        /// The right files, but Apple is still processing this many.
        case processing(Int)
        case different([String])
    }

    /// Compares one localization × display type's set with `files`, changing nothing.
    public func checkScreenshots(localizationID: String, displayType: String, files: [LocalScreenshot]) async throws -> SetCheck {
        let sets = try await client.getAll("/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets")
        guard let setID = sets.first(where: { $0["attributes"]["screenshotDisplayType"].string == displayType })?["id"].string else {
            return .different(["there are no screenshots here yet"])
        }
        return Self.compare(try await client.getAll("/v1/appScreenshotSets/\(setID)/appScreenshots"), with: files)
    }

    /// Same files in the same order: names match, and so do checksums (or, for an upload
    /// that has no checksum, file sizes). Failed processing counts as different.
    static func compare(_ remote: [JSONValue], with local: [LocalScreenshot]) -> SetCheck {
        var problems: [String] = []
        if remote.count != local.count {
            problems.append("there \(remote.count == 1 ? "is" : "are") \(remote.count), and there should be \(local.count)")
        }
        let remoteNames = remote.map { $0["attributes"]["fileName"].string ?? "?" }
        for (i, file) in local.enumerated() {
            guard i < remote.count else { problems.append("\(file.fileName) is missing"); continue }
            let shot = remote[i]["attributes"]
            guard remoteNames[i] == file.fileName else {
                problems.append(remoteNames.contains(file.fileName)
                    ? "\(file.fileName) should be number \(i + 1), but it's number \(remoteNames.firstIndex(of: file.fileName)! + 1)"
                    : "number \(i + 1) is \(remoteNames[i]), and it should be \(file.fileName)")
                continue
            }
            if let checksum = shot["sourceFileChecksum"].string {
                if checksum.lowercased() != file.md5 { problems.append("\(file.fileName) isn't the same image as the local file") }
            } else if let size = shot["fileSize"].int, size != file.data.count {
                problems.append("\(file.fileName) isn't the same size as the local file")
            }
        }
        for extra in remoteNames.dropFirst(local.count) where !local.contains(where: { $0.fileName == extra }) {
            problems.append("\(extra) shouldn't be there")
        }
        for shot in remote where shot["attributes"]["assetDeliveryState"]["state"].string == "FAILED" {
            let errors = shot["attributes"]["assetDeliveryState"]["errors"].array.compactMap { $0["description"].string }
            problems.append("\(shot["attributes"]["fileName"].string ?? "?") failed processing\(errors.isEmpty ? "" : ": " + errors.joined(separator: "; "))")
        }
        if !problems.isEmpty { return .different(problems) }
        let processing = remote.filter { $0["attributes"]["assetDeliveryState"]["state"].string != "COMPLETE" }.count
        return processing == 0 ? .matches : .processing(processing)
    }

    /// Makes the set for one localization × display type match `files` exactly, in order.
    /// Screenshots are matched one at a time: any already there with the same file name and
    /// checksum, fully processed, is kept wherever it is. The rest are deleted, the missing
    /// ones are uploaded, and then the set is put in the local order. If nothing differs,
    /// nothing changes.
    public func syncScreenshots(localizationID: String, displayType: String, files: [LocalScreenshot], label: String? = nil) async throws -> ScreenshotResult {
        let label = label ?? displayType
        let sets = try await client.getAll("/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets")
        var setID = sets.first(where: { $0["attributes"]["screenshotDisplayType"].string == displayType })?["id"].string
        var plan = Self.matchScreenshots([], with: files)
        if let setID {
            let current = try await client.getAll("/v1/appScreenshotSets/\(setID)/appScreenshots")
            plan = Self.matchScreenshots(current, with: files)
            if plan.isUnchanged { return .unchanged }
            for id in plan.delete { try await client.delete("/v1/appScreenshots/\(id)") }
        } else {
            let created = try await client.post("/v1/appScreenshotSets", [
                "data": [
                    "type": "appScreenshotSets",
                    "attributes": ["screenshotDisplayType": .string(displayType)],
                    "relationships": ["appStoreVersionLocalization": ["data": ["type": "appStoreVersionLocalizations", "id": .string(localizationID)]]],
                ],
            ])
            setID = created["data"]["id"].string
        }
        guard let setID else { throw LaunchError.api("No screenshot set ID for \(displayType)") }

        // One at a time: each screenshot is uploaded and processed by Apple before the next
        // starts. Only the ones uploaded now are waited for.
        var order = plan.keep
        let toUpload = order.filter { $0 == nil }.count
        let kept = files.count - toUpload
        if toUpload > 0 {
            console.step("\(label): uploading \(toUpload) screenshot\(toUpload == 1 ? "" : "s") one at a time\(kept == 0 ? "" : " (\(kept) \(kept == 1 ? "is" : "are") already there)")")
        }
        for (n, file) in files.enumerated() where order[n] == nil {
            console.info("\(label): \(n + 1)/\(files.count) \(file.fileName)")
            let reserved = try await client.post("/v1/appScreenshots", [
                "data": [
                    "type": "appScreenshots",
                    "attributes": ["fileName": .string(file.fileName), "fileSize": .number(Double(file.data.count))],
                    "relationships": ["appScreenshotSet": ["data": ["type": "appScreenshotSets", "id": .string(setID)]]],
                ],
            ])
            guard let shotID = reserved["data"]["id"].string else { throw LaunchError.api("Reserving \(file.fileName) returned no ID") }
            for op in try ASCClient.uploadOperations(reserved["data"]["attributes"]) {
                try await client.upload(op, file: file.data)
            }
            try await client.patch("/v1/appScreenshots/\(shotID)", [
                "data": ["type": "appScreenshots", "id": .string(shotID), "attributes": ["uploaded": true, "sourceFileChecksum": .string(file.md5)]],
            ])
            if !client.dryRun { try await waitForScreenshots([shotID], label: "\(label) \(file.fileName)") }
            order[n] = shotID
        }
        // Apple refuses a reorder that doesn't list the set's exact membership. Anything else
        // in the set now (a reservation left by a request that failed partway, say) goes first.
        let wanted = Set(order.compactMap { $0 })
        if !client.dryRun {
            for shot in try await client.getAll("/v1/appScreenshotSets/\(setID)/appScreenshots") {
                guard let id = shot["id"].string, !wanted.contains(id) else { continue }
                console.debug("\(label): removing \(shot["attributes"]["fileName"].string ?? id), which isn't one of the local files")
                try await client.delete("/v1/appScreenshots/\(id)")
            }
        }
        try await client.patch("/v1/appScreenshotSets/\(setID)/relationships/appScreenshots", [
            "data": .array(order.compactMap { $0 }.map { ["type": "appScreenshots", "id": .string($0)] }),
        ])
        return .replaced(toUpload)
    }

    /// What to do with a set's screenshots so it matches `local`.
    struct ScreenshotPlan: Equatable {
        /// For each local file, the ID of the screenshot already there to keep, or nil to upload it.
        var keep: [String?]
        /// Screenshots to delete: changed, failed, still processing, duplicated or not in the local files.
        var delete: [String]
        /// The IDs currently in the set, in order.
        var current: [String]
        /// Every local file is already there, in the right order, with nothing extra.
        var isUnchanged: Bool { delete.isEmpty && keep.allSatisfy { $0 != nil } && keep.compactMap { $0 } == current }
    }

    /// Matches each local file to a screenshot already in the set with the same file name and
    /// checksum that Apple has finished processing. Position doesn't matter.
    static func matchScreenshots(_ remote: [JSONValue], with local: [LocalScreenshot]) -> ScreenshotPlan {
        var available = remote.filter { $0["attributes"]["assetDeliveryState"]["state"].string == "COMPLETE" }
        let keep: [String?] = local.map { file in
            guard let i = available.firstIndex(where: {
                $0["attributes"]["fileName"].string == file.fileName
                    && $0["attributes"]["sourceFileChecksum"].string?.lowercased() == file.md5
            }) else { return nil }
            return available.remove(at: i)["id"].string
        }
        let current = remote.compactMap { $0["id"].string }
        let kept = Set(keep.compactMap { $0 })
        return ScreenshotPlan(keep: keep, delete: current.filter { !kept.contains($0) }, current: current)
    }

    /// Apple has taken 10-15 minutes to process a set of screenshots, so this waits up to
    /// `timeoutMinutes` and says how far it has got every `progressEvery` seconds.
    func waitForScreenshots(_ ids: [String], label: String, timeoutMinutes: Int = 30, pollSeconds: Double = 5, progressEvery: Double = 30) async throws {
        var pending = ids
        var elapsed: Double = 0
        var lastReport: Double = 0
        while true {
            var stillPending: [String] = []
            for id in pending {
                let shot = try await client.get("/v1/appScreenshots/\(id)", query: [("fields[appScreenshots]", "assetDeliveryState,fileName")])
                let state = shot["data"]["attributes"]["assetDeliveryState"]["state"].string ?? ""
                if state == "COMPLETE" { continue }
                if state == "FAILED" {
                    let errors = shot["data"]["attributes"]["assetDeliveryState"]["errors"].array.compactMap { $0["description"].string }
                    throw LaunchError.api("Screenshot \(shot["data"]["attributes"]["fileName"].string ?? id) failed processing: \(errors.joined(separator: "; "))")
                }
                stillPending.append(id)
            }
            pending = stillPending
            if pending.isEmpty {
                if elapsed > 0 { console.info("\(label): \(ids.count == 1 ? "" : "all \(ids.count) ")processed (\(Self.duration(elapsed)))") }
                return
            }
            if elapsed >= Double(timeoutMinutes * 60) {
                throw LaunchError.api("\(label): \(pending.count) of \(ids.count) screenshot\(ids.count == 1 ? "" : "s") still processing after \(timeoutMinutes) minutes. Wait for Apple to finish, then run liftoff again: screenshots that have finished are left alone.")
            }
            if elapsed - lastReport >= progressEvery || elapsed == 0 {
                console.info("… \(label): \(ids.count - pending.count)/\(ids.count) processed by Apple (\(Self.duration(elapsed)))")
                lastReport = elapsed
            }
            await client.sleep(pollSeconds)
            elapsed += pollSeconds
        }
    }

    // MARK: Product page images

    // Header and Search Results images go through the App Asset Library (API 4.5.1, checked
    // against Apple's 4.6.1 OpenAPI spec): the
    // image is uploaded to the app's library once, then placed on a version localization.
    // The library has no checksum attribute, so launchseq puts the file's MD5 in the
    // image's reference name. A placement already showing that image means nothing to do,
    // and a library image with that name is placed again rather than re-uploaded. An image
    // placed some other way (by hand, say) has no such name, so it counts as unchanged when
    // its file size matches the local file's, as screenshots without a checksum do.

    /// The app's asset library ID.
    public func assetLibraryID(appID: String) async throws -> String {
        let library = try await client.get("/v1/apps/\(appID)/assetLibrary")
        guard let id = library["data"]["id"].string else { throw LaunchError.api("App \(appID) has no asset library in App Store Connect") }
        return id
    }

    static func referenceName(locale: String, kind: CreativeAssets.Kind, file: LocalScreenshot) -> String {
        "launchseq \(locale) \(kind == .header ? "header" : "search-results") \(file.md5)"
    }

    /// Makes `kind`'s placement on one localization show `file`. Returns `.unchanged` when it
    /// already does, `.replaced(1)` after an upload and `.replaced(0)` when an image already in
    /// the library was placed again.
    public func syncCreativeAsset(libraryID: String, localizationID: String, locale: String,
                                  kind: CreativeAssets.Kind, file: LocalScreenshot) async throws -> ScreenshotResult {
        let label = "\(locale) \(kind.label)"
        let reference = Self.referenceName(locale: locale, kind: kind, file: file)
        let placements = try await client.getAll("/v1/appStoreVersionLocalizations/\(localizationID)/placements",
                                                 query: [("filter[placementType]", kind.rawValue), ("include", "image")])
            .filter { $0["attributes"]["placementType"].string == kind.rawValue }
        let library = try await client.getAll("/v1/appAssetLibraries/\(libraryID)/images", query: [("filter[referenceName]", reference)])
        let reusable = library.first {
            $0["attributes"]["referenceName"].string == reference
                // A failed or archived image, or one whose upload never finished, is uploaded again.
                && !["FAILED", "AWAITING_UPLOAD", "ARCHIVED"].contains($0["attributes"]["state"].string ?? "")
        }?["id"].string

        if placements.count == 1, placements[0]["attributes"]["state"].string != "FAILED",
           let placed = Self.placedImageID(placements[0]) {
            if placed == reusable { return .unchanged }
            if reusable == nil, try await placedImageMatchesBySize(placed, file: file) {
                console.info("\(label): the placed image is the same size as \(file.fileName), so it's left alone")
                return .unchanged
            }
        }

        var imageID = reusable
        if imageID == nil {
            console.info("\(label): uploading \(file.fileName)")
            let reserved = try await client.post("/v1/appAssetLibraryImages", [
                "data": [
                    "type": "appAssetLibraryImages",
                    "attributes": [
                        "fileName": .string(file.fileName),
                        "fileSize": .number(Double(file.data.count)),
                        "category": "CREATIVE_ASSETS",
                        "referenceName": .string(reference),
                    ],
                    "relationships": ["assetLibrary": ["data": ["type": "appAssetLibraries", "id": .string(libraryID)]]],
                ],
            ])
            guard let id = reserved["data"]["id"].string else { throw LaunchError.api("Reserving \(label) returned no ID") }
            for op in try ASCClient.uploadOperations(reserved["data"]["attributes"]) {
                try await client.upload(op, file: file.data)
            }
            try await client.patch("/v1/appAssetLibraryImages/\(id)", [
                "data": ["type": "appAssetLibraryImages", "id": .string(id), "attributes": ["uploaded": true]],
            ])
            if !client.dryRun { try await waitForLibraryImage(id, label: label) }
            imageID = id
        }
        guard let imageID else { throw LaunchError.api("No image ID for \(label)") }

        // Placements can't be edited, and a localization takes one of each kind: remove the
        // old one, then place the new image.
        for old in placements { if let id = old["id"].string { try await client.delete("/v1/appAssetLibraryPlacements/\(id)") } }
        try await client.post("/v1/appAssetLibraryPlacements", [
            "data": [
                "type": "appAssetLibraryPlacements",
                "attributes": ["placementType": .string(kind.rawValue)],
                "relationships": [
                    "image": ["data": ["type": "appAssetLibraryImages", "id": .string(imageID)]],
                    "appStoreVersionLocalization": ["data": ["type": "appStoreVersionLocalizations", "id": .string(localizationID)]],
                ],
            ],
        ])
        return .replaced(reusable == nil ? 1 : 0)
    }

    /// Whether an image placed without launchseq's reference name is, by file size, the local
    /// file. A failed, archived or unfinished image never matches, and neither does one
    /// launchseq uploaded: its reference name carries a checksum, and that already differs.
    func placedImageMatchesBySize(_ imageID: String, file: LocalScreenshot) async throws -> Bool {
        let image = try await client.get("/v1/appAssetLibraryImages/\(imageID)", query: [("fields[appAssetLibraryImages]", "fileSize,referenceName,state")])
        let attrs = image["data"]["attributes"]
        guard !["FAILED", "AWAITING_UPLOAD", "ARCHIVED"].contains(attrs["state"].string ?? ""),
              attrs["referenceName"].string?.hasPrefix("launchseq ") != true else { return false }
        return attrs["fileSize"].int == file.data.count
    }

    static func placedImageID(_ placement: JSONValue) -> String? {
        placement["relationships"]["image"]["data"]["id"].string
    }

    /// States in which Apple hasn't finished with a library image yet. UPLOAD_COMPLETE means
    /// uploaded and processing; COMPLETE and the review states that follow mean done.
    static let libraryImagePending: Set<String> = ["AWAITING_UPLOAD", "UPLOAD_COMPLETE"]

    /// Waits for Apple to process one library image, like `waitForScreenshots`.
    func waitForLibraryImage(_ id: String, label: String, timeoutMinutes: Int = 30, pollSeconds: Double = 5, progressEvery: Double = 30) async throws {
        var elapsed: Double = 0
        var lastReport: Double = 0
        while true {
            let image = try await client.get("/v1/appAssetLibraryImages/\(id)")
            let attrs = image["data"]["attributes"]
            let state = attrs["state"].string ?? ""
            if state == "FAILED" {
                let details = attrs["stateDetails"].array.compactMap { $0["description"].string ?? $0["code"].string }
                throw LaunchError.api("\(label) failed processing\(details.isEmpty ? "" : ": " + details.joined(separator: "; "))")
            }
            if !Self.libraryImagePending.contains(state) {
                if elapsed > 0 { console.info("\(label): processed (\(Self.duration(elapsed)))") }
                return
            }
            if elapsed >= Double(timeoutMinutes * 60) {
                throw LaunchError.api("\(label): still processing after \(timeoutMinutes) minutes. Wait for Apple to finish, then run liftoff again: it places the image without uploading it again.")
            }
            if elapsed - lastReport >= progressEvery || elapsed == 0 {
                console.info("… \(label): processing by Apple (\(Self.duration(elapsed)))")
                lastReport = elapsed
            }
            await client.sleep(pollSeconds)
            elapsed += pollSeconds
        }
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }

    // MARK: Build

    public struct BuildInfo: Sendable { public var id: String; public var number: String; public var usesNonExemptEncryption: Bool? }

    /// Polls until a processed (VALID) build of `version` uploaded after `since` appears.
    public func waitForBuild(appID: String, version: String, since: Date, timeoutMinutes: Int) async throws -> BuildInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMinutes) * 60)
        var announced = false
        while true {
            let builds = try await client.getAll("/v1/builds", query: [
                ("filter[app]", appID),
                ("filter[preReleaseVersion.version]", version),
                ("sort", "-uploadedDate"),
                ("fields[builds]", "version,uploadedDate,processingState,expired,usesNonExemptEncryption"),
            ])
            let formatter = ISO8601DateFormatter()
            let fresh = builds.filter { b in
                guard let s = b["attributes"]["uploadedDate"].string, let d = formatter.date(from: s) else { return false }
                return d >= since.addingTimeInterval(-300) && b["attributes"]["expired"].bool != true
            }
            if let valid = fresh.first(where: { $0["attributes"]["processingState"].string == "VALID" }), let id = valid["id"].string {
                return BuildInfo(id: id, number: valid["attributes"]["version"].string ?? "?", usesNonExemptEncryption: valid["attributes"]["usesNonExemptEncryption"].bool)
            }
            if let bad = fresh.first(where: { ["FAILED", "INVALID"].contains($0["attributes"]["processingState"].string ?? "") }) {
                throw LaunchError.api("Build \(bad["attributes"]["version"].string ?? "?") of \(version) failed processing (\(bad["attributes"]["processingState"].string ?? ""))")
            }
            if client.dryRun { return nil }
            guard Date() < deadline else {
                throw LaunchError.api("No processed build of \(version) after \(timeoutMinutes) minutes. Check the Xcode Cloud Release workflow, then run liftoff again.")
            }
            if !announced {
                console.step(fresh.isEmpty ? "Waiting for Xcode Cloud to upload build \(version)…" : "Build uploaded, waiting for App Store Connect to process it…")
                announced = true
            }
            await client.sleep(60)
        }
    }

    public func attachBuild(versionID: String, buildID: String) async throws {
        let current = try await client.get("/v1/appStoreVersions/\(versionID)/relationships/build")
        if current["data"]["id"].string == buildID { console.ok("Build already attached"); return }
        try await client.patch("/v1/appStoreVersions/\(versionID)/relationships/build", ["data": ["type": "builds", "id": .string(buildID)]])
        console.done("Attached build", dryRun: client.dryRun)
    }

    /// Sets TestFlight "What to Test" for each locale.
    public func setWhatToTest(buildID: String, notes: [String: String]) async throws {
        let existing = try await client.getAll("/v1/builds/\(buildID)/betaBuildLocalizations")
        for (locale, text) in notes.sorted(by: { $0.key < $1.key }) {
            if let loc = existing.first(where: { $0["attributes"]["locale"].string == locale }), let id = loc["id"].string {
                if loc["attributes"]["whatsNew"].string == text { continue }
                try await client.patch("/v1/betaBuildLocalizations/\(id)", ["data": ["type": "betaBuildLocalizations", "id": .string(id), "attributes": ["whatsNew": .string(text)]]])
            } else {
                try await client.post("/v1/betaBuildLocalizations", [
                    "data": [
                        "type": "betaBuildLocalizations",
                        "attributes": ["locale": .string(locale), "whatsNew": .string(text)],
                        "relationships": ["build": ["data": ["type": "builds", "id": .string(buildID)]]],
                    ],
                ])
            }
        }
        console.done("TestFlight What to Test set for \(notes.count) locale\(notes.count == 1 ? "" : "s")", dryRun: client.dryRun)
    }

    /// Whether any version has been released before (What's New can't be set on a first version).
    public func hasReleasedVersion(appID: String, platform: String) async throws -> Bool {
        let versions = try await client.getAll("/v1/apps/\(appID)/appStoreVersions", query: [("filter[platform]", platform)])
        return versions.contains { ["READY_FOR_SALE", "READY_FOR_DISTRIBUTION", "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE", "REPLACED_WITH_NEW_VERSION"].contains(Self.state(of: $0)) }
    }
}
