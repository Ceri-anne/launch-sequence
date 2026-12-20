import Foundation

public enum PNG {
    /// Width and height from a PNG's IHDR chunk, without decoding the image.
    public static func size(of data: Data) -> (width: Int, height: Int)? {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= 24, Array(data.prefix(8)) == signature, String(data: data.subdata(in: 12..<16), encoding: .ascii) == "IHDR" else { return nil }
        func be32(_ offset: Int) -> Int { data.subdata(in: offset..<(offset + 4)).reduce(0) { $0 << 8 | Int($1) } }
        return (be32(16), be32(20))
    }

    /// Whether the IHDR colour type has an alpha channel (grey + alpha, or RGBA).
    public static func hasAlpha(_ data: Data) -> Bool {
        guard size(of: data) != nil, data.count > 25 else { return false }
        let colourType = data[data.startIndex + 25]
        return colourType == 4 || colourType == 6
    }
}

public struct SimulatorDevice: Sendable, Equatable { public var udid: String; public var name: String; public var runtime: String }

public enum Simulators {
    /// Finds the simulator matching name + platform + OS from `simctl list devices --json`.
    /// `os` matches the runtime identifier (`SimRuntime.iOS-26-4` for "26.4") or, given
    /// `simctl list runtimes --json`, the runtime's full version ("26.4.1"), so either
    /// spelling of a patch release finds the same device.
    public static func find(_ sim: Simulator, in json: Data, runtimes runtimesJSON: Data? = nil) throws -> SimulatorDevice? {
        let doc = try JSONValue.parse(json)
        guard case .object(let runtimes) = doc["devices"] else { return nil }
        let prefix = "com.apple.CoreSimulator.SimRuntime.\(sim.platform)-"
        var wanted: Set<String> = [prefix + sim.os.replacingOccurrences(of: ".", with: "-")]
        if let runtimesJSON, let list = try? JSONValue.parse(runtimesJSON) {
            for r in list["runtimes"].array where r["version"].string == sim.os {
                if let id = r["identifier"].string, id.hasPrefix(prefix) { wanted.insert(id) }
            }
        }
        for (runtime, devices) in runtimes.sorted(by: { $0.key < $1.key }) where wanted.contains(runtime) {
            for d in devices.array where d["name"].string == sim.name && d["isAvailable"].bool != false {
                if let udid = d["udid"].string { return SimulatorDevice(udid: udid, name: sim.name, runtime: runtime) }
            }
        }
        return nil
    }

    /// `simctl list devices --json` and `simctl list runtimes --json`, read once.
    public struct Listing: Sendable {
        public var devices: Data
        public var runtimes: Data?
        public init(devices: Data, runtimes: Data? = nil) { self.devices = devices; self.runtimes = runtimes }
        public init(devices: String, runtimes: String? = nil) { self.init(devices: Data(devices.utf8), runtimes: runtimes.map { Data($0.utf8) }) }

        public static func read(_ shell: Shell) throws -> Listing {
            let devices = try shell.read(["xcrun", "simctl", "list", "devices", "--json"]).stdout
            let runtimes = try? shell.read(["xcrun", "simctl", "list", "runtimes", "--json"], allowFailure: true)
            return Listing(devices: devices, runtimes: runtimes?.status == 0 ? runtimes?.stdout : nil)
        }

        public func find(_ sim: Simulator) -> SimulatorDevice? {
            (try? Simulators.find(sim, in: devices, runtimes: runtimes)) ?? nil
        }
    }

    /// The `xcodebuild -destination` for `sim`, by the device's UDID so xcodebuild and
    /// simctl can't disagree about how the runtime version is spelt.
    public static func destination(for sim: Simulator, shell: Shell) throws -> String {
        guard let device = try Listing.read(shell).find(sim) else {
            throw LaunchError.precondition("No \(sim.platform) \(sim.os) simulator named \"\(sim.name)\". Install the runtime or fix `.launchseq.yml`, then run `launchseq doctor`.")
        }
        return sim.destination(udid: device.udid)
    }
}

/// Captures raw screenshots from Debug builds, driven by `.launchseq.yml`.
public struct ScreenshotCapture: Sendable {
    let config: Config
    let shots: ScreenshotsSection
    let shell: Shell
    let console: Console
    let sleep: @Sendable (Double) -> Void

    public init(config: Config, shell: Shell, console: Console, sleep: @escaping @Sendable (Double) -> Void = { Thread.sleep(forTimeInterval: $0) }) throws {
        guard let shots = config.screenshots else { throw LaunchError.config("No `screenshots` section") }
        self.config = config; self.shots = shots; self.shell = shell; self.console = console; self.sleep = sleep
    }

    var derivedData: URL { shell.root.appendingPathComponent("build/launchseq/DerivedData") }
    var products: URL { derivedData.appendingPathComponent("Build/Products") }

    public func build() throws {
        for b in shots.builds {
            console.step("Building \(b.scheme) (Debug, \(b.simulator.name) \(b.simulator.os))")
            try shell.change([
                "xcodebuild", "build", "-project", config.app.project, "-scheme", b.scheme, "-configuration", "Debug",
                "-destination", try Simulators.destination(for: b.simulator, shell: shell), "-derivedDataPath", derivedData.path,
            ], mode: .log(shell.root.appendingPathComponent("build/launchseq/logs/build-\(b.scheme).log")))
        }
    }

    public func capture() throws {
        let listing = try Simulators.Listing.read(shell)
        let fm = FileManager.default
        let rawRoot = try SafePath.resolve(shots.rawDir, under: shell.root)
        for device in shots.devices {
            guard let sim = listing.find(device.simulator) else {
                throw LaunchError.precondition("No \(device.simulator.platform) \(device.simulator.os) simulator named \"\(device.simulator.name)\". Install the runtime or fix `screenshots.devices`.")
            }
            console.step("\(device.name): \(sim.name) (\(device.simulator.os))")
            if let before = device.before {
                if shell.dryRun { console.dry("ask you to: \(before)") }
                else { try console.pause(before, acknowledgement: "Got it, capturing \(device.name)…") }
            }
            console.info("Booting \(sim.name)…")
            try console.whileWorking("booting \(sim.name)") {
                try shell.change(["xcrun", "simctl", "boot", sim.udid], allowFailure: true)
                try shell.change(["xcrun", "simctl", "bootstatus", sim.udid, "-b"])
            }
            try shell.change(["xcrun", "simctl", "status_bar", sim.udid, "override"] + device.statusBar, allowFailure: true)
            let app = try SafePath.resolve(device.app, under: products)
            if !shell.dryRun && !fm.fileExists(atPath: app.path) {
                throw LaunchError.precondition("Built app not found at \(app.path). Check `screenshots.builds` and the device's `app`.")
            }
            try shell.change(["xcrun", "simctl", "install", sim.udid, app.path])
            if device.warmupSeconds > 0 {
                try shell.change(["xcrun", "simctl", "launch", sim.udid, device.bundleId])
                if !shell.dryRun { sleep(device.warmupSeconds) }
            }
            let codes = device.languages ?? config.languages.map(\.code)
            for code in codes {
                guard let lang = config.language(code: code) else { continue }
                let folder = rawRoot.appendingPathComponent(code).appendingPathComponent(device.name)
                if !shell.dryRun { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
                for (n, scene) in shots.scenes.enumerated() {
                    if !shell.dryRun { console.info("Capturing \(code)/\(device.name)/\(scene.name) (\(n + 1)/\(shots.scenes.count))") }
                    try shell.change(["xcrun", "simctl", "terminate", sim.udid, device.bundleId], allowFailure: true)
                    try shell.change(["xcrun", "simctl", "launch", sim.udid, device.bundleId, "-AppleLanguages", "(\(lang.code))", "-AppleLocale", lang.locale] + scene.args)
                    if !shell.dryRun { sleep(device.settleSeconds) }
                    var args = ["xcrun", "simctl", "io", sim.udid, "screenshot"]
                    if let display = device.display { args.append("--display=\(display)") }
                    let file = folder.appendingPathComponent("\(scene.name).png")
                    args.append(file.path)
                    try shell.change(args)
                    if !shell.dryRun { try retryIfBlank(file, args: args, what: "\(code)/\(device.name)/\(scene.name)", device: device) }
                }
                console.ok("\(code)/\(device.name): \(shots.scenes.count) \(shell.dryRun ? "to capture" : "captured")")
            }
            try shell.change(["xcrun", "simctl", "terminate", sim.udid, device.bundleId], allowFailure: true)
        }
    }

    /// How many more captures are taken when one comes out blank.
    static let blankRetries = 2

    /// A capture taken before the app has drawn is just its background. Waits
    /// `settle_seconds` again and recaptures, then fails rather than keep a blank.
    func retryIfBlank(_ file: URL, args: [String], what: String, device: Device) throws {
        for retry in 0...Self.blankRetries {
            guard let data = FileManager.default.contents(atPath: file.path), BlankCapture.isBlank(data) else { return }
            if retry == Self.blankRetries { break }
            console.warn("\(what) looks blank (nearly one colour). Waiting \(Console.duration(device.settleSeconds)) and capturing again (\(retry + 1)/\(Self.blankRetries)).")
            sleep(device.settleSeconds)
            try shell.change(args)
        }
        try? FileManager.default.removeItem(at: file)
        throw LaunchError.precondition("""
            \(what) on \(device.simulator.name) was still blank after \(Self.blankRetries + 1) captures, so it's been removed. \
            The app hadn't drawn anything yet: raise `settle_seconds` for \(device.name) (it's \(Console.duration(device.settleSeconds))), \
            or `warmup_seconds` if it's the first scene. If every capture is blank, even of other apps, screen capture \
            isn't working from this shell: run launchseq from a normal terminal.
            """)
    }

    public func render() throws {
        guard let hook = shots.render, !hook.isEmpty else { return }
        console.step("Rendering with \(Shell.display(hook))")
        try shell.change(hook, environment: [
            "LAUNCHSEQ_RAW_DIR": try SafePath.resolve(shots.rawDir, under: shell.root).path,
            "LAUNCHSEQ_OUTPUT_DIR": try SafePath.resolve(shots.outputDir, under: shell.root).path,
        ], mode: .log(shell.root.appendingPathComponent("build/launchseq/logs/render.log")))
    }
}

/// Checks that every rendered screenshot exists and matches its slot's accepted sizes.
public enum ScreenshotValidator {
    public struct Expected: Sendable { public var language: Language; public var device: Device }

    public static func expected(_ config: Config) -> [Expected] {
        guard let shots = config.screenshots else { return [] }
        return shots.devices.flatMap { device in
            (device.languages ?? config.languages.map(\.code)).compactMap(config.language(code:)).map { Expected(language: $0, device: device) }
        }
    }

    public static func validate(config: Config, root: URL) throws -> [String] {
        guard let shots = config.screenshots else { return [] }
        let out = try SafePath.resolve(shots.outputDir, under: root)
        var problems: [String] = []
        for e in expected(config) {
            let folder = out.appendingPathComponent(e.language.code).appendingPathComponent(e.device.name)
            let sizes = e.device.acceptedSizes
            if e.device.displayType != nil && sizes.isEmpty {
                problems.append("\(e.device.name): no known sizes for \(e.device.displayType!); add `sizes` to the device")
            }
            for scene in shots.scenes {
                let file = folder.appendingPathComponent("\(scene.name).png")
                let rel = "\(shots.outputDir)/\(e.language.code)/\(e.device.name)/\(scene.name).png"
                guard let data = FileManager.default.contents(atPath: file.path) else { problems.append("\(rel) is missing"); continue }
                guard let size = PNG.size(of: data) else { problems.append("\(rel) isn't a PNG"); continue }
                if !sizes.isEmpty && !DisplayTypes.accepts(sizes, width: size.width, height: size.height) {
                    problems.append("\(rel) is \(size.width)×\(size.height); \(e.device.displayType ?? e.device.name) accepts \(sizes.map { "\($0[0])×\($0[1])" }.joined(separator: ", "))")
                }
            }
        }
        return problems
    }

    public struct Slot: Sendable { public var displayType: String; public var devices: [Device] }

    /// App Store screenshot slots for one language: devices grouped by display type, in config order.
    public static func slots(config: Config, language: String) -> [Slot] {
        var slots: [Slot] = []
        for device in config.screenshots?.devices ?? [] {
            guard let type = device.displayType, (device.languages ?? config.languages.map(\.code)).contains(language) else { continue }
            if let i = slots.firstIndex(where: { $0.displayType == type }) { slots[i].devices.append(device) }
            else { slots.append(Slot(displayType: type, devices: [device])) }
        }
        return slots
    }

    /// Rendered files to upload for one language and device, in file-name order: the device's
    /// `upload_scenes`, or every scene.
    public static func files(config: Config, root: URL, language: String, device: Device) throws -> [URL] {
        guard let shots = config.screenshots else { return [] }
        let folder = try SafePath.resolve("\(shots.outputDir)/\(language)/\(device.name)", under: root)
        let wanted = Set((device.uploadScenes ?? shots.scenes.map(\.name)).map { "\($0).png" })
        return FileManager.default.files(in: folder, withExtension: "png").filter { wanted.contains($0.lastPathComponent) }
    }
}

/// Whether the framed screenshots are older than the raw captures they're made from.
public enum ScreenshotFreshness {
    /// True when any raw capture is newer than any framed image countdown expects, or
    /// when there are captures and a framed image is missing.
    public static func framesAreStale(config: Config, root: URL) throws -> Bool {
        guard let shots = config.screenshots else { return false }
        let raw = try SafePath.resolve(shots.rawDir, under: root)
        guard let newestRaw = modificationDates(under: raw).max() else { return false }
        let out = try SafePath.resolve(shots.outputDir, under: root)
        var oldestFramed: Date?
        for e in ScreenshotValidator.expected(config) {
            for scene in shots.scenes {
                let file = out.appendingPathComponent(e.language.code).appendingPathComponent(e.device.name).appendingPathComponent("\(scene.name).png")
                guard let date = modificationDate(file) else { return true }
                oldestFramed = min(oldestFramed ?? date, date)
            }
        }
        guard let oldestFramed else { return false }
        return newestRaw > oldestFramed
    }

    static func modificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static func modificationDates(under root: URL) -> [Date] {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        return walk.compactMap { ($0 as? URL).flatMap { $0.pathExtension.lowercased() == "png" ? modificationDate($0) : nil } }
    }
}
