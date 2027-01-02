import Foundation
import MiniRunKit

/// Builds and tests projects with `xcodebuild` for a simulator or the Mac.
enum XcodeBuild {
    struct Container {
        /// e.g. ["-workspace", "App.xcworkspace"], or [] for a Swift package directory.
        let flags: [String]
        let description: String
        /// Where xcodebuild has to run: a Swift package's own folder. nil means the checkout.
        var workingDirectory: String? = nil

        var isPackage: Bool { flags.isEmpty }
    }

    struct Options {
        var directory: String
        var project: String?
        var scheme: String?
        var configuration: String = "Debug"
        /// The simulator to build for; required to test on .ios.
        var udid: String?
        var platform: BuildPlatform = .ios
        var extraArgs: [String] = []
        var log: URL?
        /// The container and scheme once found, so later steps don't run XcodeGen and
        /// `xcodebuild -list` again.
        var resolved: (container: Container, scheme: String)?
        /// Stop xcodebuild if it writes nothing for this long (nil: only the overall timeout).
        var stallTimeout: TimeInterval?
        /// The overall limit.
        var timeout: TimeInterval = 3600
        /// The workspace root when `sharedBuildCache` is on: checkouts under it share package
        /// checkouts and the compilation cache with the other checkouts of their repository.
        var sharedCacheRoot: String?
    }

    /// Finds the workspace/project to build in a checkout, preferring an explicit `project` path.
    static func container(in dir: String, project: String?) throws -> Container {
        let fm = FileManager.default
        if let project {
            var full = project.hasPrefix("/") ? project : dir + "/" + project
            while full.count > 1, full.hasSuffix("/") { full.removeLast() }
            guard fm.fileExists(atPath: full) else {
                throw ToolError("No \(project) in \(dir). `project` is relative to the checkout, e.g. \"App.xcodeproj\" or, for a Swift package, its folder like \"Packages/Core\".")
            }
            if full.hasSuffix(".xcworkspace") { return Container(flags: ["-workspace", full], description: project) }
            if full.hasSuffix(".xcodeproj") { return Container(flags: ["-project", full], description: project) }
            // A Swift package: xcodebuild has to run in its folder, so accept the folder or its Package.swift.
            let packageDir = full.hasSuffix("/Package.swift") ? (full as NSString).deletingLastPathComponent : full
            if fm.fileExists(atPath: packageDir + "/Package.swift") {
                let name = relative(packageDir, to: dir)
                return Container(flags: [], description: packageDir == dir ? "Swift package" : "Swift package \(name)", workingDirectory: packageDir)
            }
            throw ToolError("`project` must be an .xcworkspace, an .xcodeproj, or a Swift package folder (or its Package.swift), relative to the checkout.")
        }

        // Search the top level, then one level down (monorepos often keep the app in ios/ or App/).
        for depth in 0...1 {
            let candidates = (try? listDirectories(dir, depth: depth)) ?? []
            let workspaces = candidates.filter { $0.hasSuffix(".xcworkspace") && !$0.contains(".xcodeproj/") }.sorted()
            if let ws = workspaces.first { return Container(flags: ["-workspace", ws], description: relative(ws, to: dir)) }
            let projects = candidates.filter { $0.hasSuffix(".xcodeproj") }.sorted()
            if let proj = projects.first { return Container(flags: ["-project", proj], description: relative(proj, to: dir)) }
            if depth == 0, fm.fileExists(atPath: dir + "/Package.swift") { return Container(flags: [], description: "Swift package") }
        }
        throw ToolError("No .xcworkspace, .xcodeproj or Package.swift found in \(dir). Pass `project` to point at one.")
    }

    /// Runs XcodeGen when the checkout has a project.yml (top level, then one level down), so a
    /// repo that doesn't commit its generated .xcodeproj builds as it is. Runs on every build: a
    /// project generated for an earlier commit is gitignored, so syncing leaves it behind, stale.
    static func generateProject(in dir: String, log: URL?) async throws {
        guard let spec = xcodeGenSpec(in: dir) else { return }
        let specDir = (spec as NSString).deletingLastPathComponent
        appendLog(log, "$ xcodegen generate (in \(specDir))\n")
        let result = try await Shell.run("xcodegen", ["generate", "--quiet"], cwd: specDir, timeout: 300, logURL: log)
        if result.exitCode == 127 {
            // /usr/bin/env couldn't find it. A committed project may still build.
            appendLog(log, "XcodeGen isn't installed; building without regenerating the project.\n")
            guard (try? container(in: dir, project: nil)) != nil else {
                throw ToolError("Found \(relative(spec, to: dir)) but XcodeGen isn't installed on the Mac, so there's no project to build. Install it with `brew install xcodegen`.")
            }
            return
        }
        guard result.succeeded else { throw ToolError(failureReport("xcodegen generate for \(relative(spec, to: dir))", result: result)) }
    }

    /// Changes whenever the files that decide a scheme's platform change: the XcodeGen spec when
    /// there is one (the project it generates is rewritten on every build), else the project or
    /// workspace with the projects next to it, or Package.swift. Modification times, so it costs
    /// no xcodebuild call. Nil when there's nothing to go by.
    static func projectFingerprint(directory: String, project: String?) -> String? {
        var files: [String] = []
        if let spec = xcodeGenSpec(in: directory) {
            files.append(spec)
        } else if let container = try? container(in: directory, project: project) {
            if container.isPackage {
                files.append((container.workingDirectory ?? directory) + "/Package.swift")
            } else if let path = container.flags.last {
                if path.hasSuffix(".xcodeproj") {
                    files.append(path + "/project.pbxproj")
                } else {
                    files.append(path + "/contents.xcworkspacedata")
                    // The workspace's projects hold the build settings.
                    let folder = (path as NSString).deletingLastPathComponent
                    let near = ((try? listDirectories(folder, depth: 0)) ?? []) + ((try? listDirectories(folder, depth: 1)) ?? [])
                    files += near.filter { $0.hasSuffix(".xcodeproj") }.sorted().map { $0 + "/project.pbxproj" }
                }
            }
        }
        guard !files.isEmpty else { return nil }
        return files.map { file in
            let modified = (try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(file)@\(modified)"
        }.joined(separator: "|")
    }

    private static func xcodeGenSpec(in dir: String) -> String? {
        for depth in 0...1 {
            let candidates = (try? listDirectories(dir, depth: depth)) ?? []
            if let spec = candidates.filter({ ($0 as NSString).lastPathComponent == "project.yml" }).sorted().first { return spec }
        }
        return nil
    }

    private static func listDirectories(_ dir: String, depth: Int) throws -> [String] {
        let top = try FileManager.default.contentsOfDirectory(atPath: dir).filter { !$0.hasPrefix(".") }.map { dir + "/" + $0 }
        if depth == 0 { return top }
        return top.flatMap { sub -> [String] in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sub, isDirectory: &isDir), isDir.boolValue,
                  !sub.hasSuffix(".xcodeproj"), !sub.hasSuffix(".xcworkspace"),
                  !["Pods", "node_modules", "build", "DerivedData"].contains((sub as NSString).lastPathComponent) else { return [] }
            return ((try? FileManager.default.contentsOfDirectory(atPath: sub)) ?? []).map { sub + "/" + $0 }
        }
    }

    private static func relative(_ path: String, to dir: String) -> String {
        path.hasPrefix(dir + "/") ? String(path.dropFirst(dir.count + 1)) : path
    }

    static func schemes(directory: String, project: String?, log: URL? = nil, generate: Bool = true) async throws -> (Container, [String]) {
        if generate { try await generateProject(in: directory, log: log) }
        let container = try container(in: directory, project: project)
        let result = try await Shell.check("/usr/bin/xcrun", ["xcodebuild", "-list", "-json"] + container.flags, cwd: container.workingDirectory ?? directory, timeout: 180, what: "xcodebuild -list")
        return (container, XcodeParsing.parseSchemes(Data(result.stdout.utf8)))
    }

    static func resolveScheme(_ options: Options, forTesting: Bool = false) async throws -> (Container, String) {
        if let resolved = options.resolved { return resolved }
        // The shared .xcscheme files answer most builds without `xcodebuild -list`, which leaves a
        // folder in the global DerivedData for every checkout (see `XcodeFiles.sharedSchemes`).
        try await generateProject(in: options.directory, log: options.log)
        let found = try container(in: options.directory, project: options.project)
        if !found.isPackage, let path = found.flags.last {
            let shared = XcodeFiles.sharedSchemes(container: path)
            if let scheme = options.scheme, shared.contains(scheme) { return (found, scheme) }
            if options.scheme == nil, !shared.isEmpty { return (found, defaultScheme(shared, container: found, directory: options.directory, forTesting: forTesting)) }
        }
        let (container, schemes) = try await schemes(directory: options.directory, project: options.project, log: options.log, generate: false)
        if let scheme = options.scheme {
            guard schemes.isEmpty || schemes.contains(scheme) else {
                throw ToolError("No scheme \"\(scheme)\". Available: \(schemes.joined(separator: ", "))")
            }
            return (container, scheme)
        }
        guard !schemes.isEmpty else { throw ToolError("\(container.description) has no shared schemes. Pass `scheme`.") }
        return (container, defaultScheme(schemes, container: container, directory: options.directory, forTesting: forTesting))
    }

    /// The scheme to use when none was named, from a non-empty list.
    static func defaultScheme(_ schemes: [String], container: Container, directory: String, forTesting: Bool) -> String {
        let first = schemes[0]
        if schemes.count > 1 {
            // A package's "<Name>-Package" scheme runs all of its test targets.
            if forTesting, container.isPackage, let all = schemes.first(where: { $0.hasSuffix("-Package") }) { return all }
            // Prefer a scheme named like the folder, else the first non-test scheme.
            let folder = ((container.workingDirectory ?? directory) as NSString).lastPathComponent.lowercased()
            if let match = schemes.first(where: { $0.lowercased() == folder }) { return match }
            if let app = schemes.first(where: { !$0.lowercased().contains("test") && !$0.contains("-Package") }) { return app }
        }
        return first
    }

    /// The flags every build, test and settings call shares. Simulator and Mac products land in
    /// different folders under the same derived data (Debug-iphonesimulator, Debug, Debug-maccatalyst).
    static func baseArgs(_ container: Container, scheme: String, options: Options) -> [String] {
        let cache = sharedCache(container, options: options)
        let packages = cache?.packages.flatMap { FileManager.default.fileExists(atPath: $0 + "/" + BuildCache.resolvedMarker) ? $0 : nil }
        return container.flags + [
            "-scheme", scheme,
            "-configuration", options.configuration,
            "-derivedDataPath", options.directory + "/.minirun/DerivedData",
            "-skipPackagePluginValidation", "-skipMacroValidation",
        ] + BuildCache.arguments(extraArgs: options.extraArgs, packagesDirectory: packages, compilationCacheDirectory: cache?.compilation)
    }

    /// The shared cache folders for a build (see `BuildCache`), or nil when `sharedBuildCache` is
    /// off or the build isn't in a checkout under the workspace root. `packages` is nil when the
    /// project has no Package.resolved to key the folder by.
    static func sharedCache(_ container: Container, options: Options) -> (packages: String?, compilation: String)? {
        guard let root = options.sharedCacheRoot, let slug = BuildCache.slug(checkout: options.directory, root: root) else { return nil }
        let containerPath = container.isPackage ? (container.workingDirectory ?? options.directory) : container.flags.last
        let packages = containerPath
            .flatMap { FileManager.default.contents(atPath: BuildCache.resolvedFile(container: $0)) }
            .map { BuildCache.packagesDirectory(root: root, slug: slug, resolved: $0) }
        return (packages, BuildCache.compilationCacheDirectory(root: root, slug: slug))
    }

    /// Builds share a package folder only once it's resolved, so two builds never fill one at the
    /// same time. The first build to want a folder resolves it here, holding a lock on it, and
    /// marks it done; until then (and if that fails) builds use their own DerivedData's folder.
    private static let packageFolders = KeyedLock()

    static func prepareSharedPackages(_ container: Container, scheme: String, options: Options) async throws {
        guard let folder = sharedCache(container, options: options)?.packages,
              !options.extraArgs.contains(where: { $0.hasPrefix("-clonedSourcePackagesDirPath") }) else { return }
        let marker = folder + "/" + BuildCache.resolvedMarker
        guard !FileManager.default.fileExists(atPath: marker) else { return }
        try await packageFolders.withLock(folder, onWait: {
            appendLog(options.log, "Waiting for another build to resolve the shared packages in \(folder)…\n")
        }) {
            guard !FileManager.default.fileExists(atPath: marker) else { return }
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var args = baseArgs(container, scheme: scheme, options: options) + options.extraArgs
            args += ["-clonedSourcePackagesDirPath", folder, "-resolvePackageDependencies"]
            appendLog(options.log, "$ xcrun xcodebuild " + args.joined(separator: " ") + "\n")
            let result = try await Shell.run("/usr/bin/xcrun", ["xcodebuild"] + args, cwd: container.workingDirectory ?? options.directory,
                                             timeout: 900, stallTimeout: options.stallTimeout, logURL: options.log)
            if result.succeeded {
                FileManager.default.createFile(atPath: marker, contents: Data())
            } else {
                // Not this build's problem: it builds with its own package folder, as before.
                appendLog(options.log, "Couldn't resolve packages into the shared folder; building with this checkout's own.\n")
                try? FileManager.default.removeItem(atPath: folder)
            }
        }
    }

    static func commonArgs(_ container: Container, scheme: String, options: Options) -> [String] {
        baseArgs(container, scheme: scheme, options: options) + ["-destination", options.platform.destination(udid: options.udid)]
    }

    /// Picks ios or macos for the scheme from its build settings, read without a destination:
    /// macos only when the app supports macOS and not iOS. Keeps the scheme it found in `options`.
    /// `forTesting` picks the scheme the way `test` does (a package's "-Package" scheme).
    static func detectPlatform(_ options: inout Options, forTesting: Bool = false) async throws -> BuildPlatform {
        let (container, scheme) = try await resolveScheme(options, forTesting: forTesting)
        options.resolved = (container, scheme)
        let settings = try await Shell.check(
            "/usr/bin/xcrun",
            ["xcodebuild", "-showBuildSettings", "-json"] + baseArgs(container, scheme: scheme, options: options) + options.extraArgs,
            cwd: container.workingDirectory ?? options.directory, timeout: 300, what: "xcodebuild -showBuildSettings"
        )
        let platform = BuildPlatform.detect(fromBuildSettings: Data(settings.stdout.utf8))
        appendLog(options.log, "Platform for \(scheme): \(platform.rawValue)\n")
        return platform
    }

    /// Build settings that sign "to run locally" instead of with a team's identity and profile.
    static let adHocSigningArgs = ["CODE_SIGN_IDENTITY=-", "CODE_SIGN_STYLE=Manual", "DEVELOPMENT_TEAM=", "PROVISIONING_PROFILE_SPECIFIER="]

    static let adHocSigningNote = "Signing with the project's team failed on this Mac, so minirun built it again signed to run locally (ad hoc). Entitlements that need a provisioning profile, like iCloud and push notifications, won't work in this build."

    /// Runs an xcodebuild action. If it fails on code signing, and the caller didn't set signing
    /// themselves, runs it once more with ad-hoc signing. Returns the extra args it ended up using.
    /// Runs in `cwd`, with the options' overall and stall timeouts.
    static func runSigningFallback(_ args: (_ extra: [String]) -> [String], options: Options, cwd: String) async throws -> (ShellResult, extra: [String], notes: [String]) {
        var extra = options.extraArgs
        var argv = args(extra)
        appendLog(options.log, "$ xcrun " + argv.joined(separator: " ") + "\n")
        var result = try await Shell.run("/usr/bin/xcrun", argv, cwd: cwd, timeout: options.timeout, stallTimeout: options.stallTimeout, logURL: options.log)
        guard !result.succeeded, !result.timedOut,
              !options.extraArgs.contains(where: { $0.hasPrefix("CODE_SIGN") }),
              XcodeParsing.isSigningFailure(result.stdout + "\n" + result.stderr) else { return (result, extra, []) }
        // Cancelled (cancel_job): don't start a second run.
        try Task.checkCancellation()
        appendLog(options.log, "\nThe build failed on code signing. Building again with ad-hoc signing (\(adHocSigningArgs.joined(separator: " "))).\n")
        extra += adHocSigningArgs
        argv = args(extra)
        appendLog(options.log, "$ xcrun " + argv.joined(separator: " ") + "\n")
        result = try await Shell.run("/usr/bin/xcrun", argv, cwd: cwd, timeout: options.timeout, stallTimeout: options.stallTimeout, logURL: options.log)
        return (result, extra, [adHocSigningNote])
    }

    struct BuildOutput {
        let scheme: String
        let platform: BuildPlatform
        let product: XcodeParsing.AppProduct?
        /// The app and its executable, for .macos and .macCatalyst builds.
        let macProduct: XcodeParsing.MacAppProduct?
        let duration: TimeInterval
        let warnings: [XcodeParsing.BuildIssue]
        /// Things to tell the caller, like a fall back to ad-hoc signing.
        let notes: [String]
    }

    static func build(_ options: Options) async throws -> BuildOutput {
        let (container, scheme) = try await resolveScheme(options)
        try await prepareSharedPackages(container, scheme: scheme, options: options)
        let common = commonArgs(container, scheme: scheme, options: options)
        let cwd = container.workingDirectory ?? options.directory
        let (result, extra, notes) = try await runSigningFallback({ ["xcodebuild"] + common + $0 + ["build"] }, options: options, cwd: cwd)
        guard result.succeeded else {
            throw ToolError(failureReport("Build of \(scheme)", result: result, options: options) + (notes.isEmpty ? "" : "\n(This was the second try, with ad-hoc signing.)"))
        }
        let settings = try await Shell.run(
            "/usr/bin/xcrun",
            ["xcodebuild", "-showBuildSettings", "-json"] + common + extra,
            cwd: cwd, timeout: 300
        )
        let json = Data(settings.stdout.utf8)
        return BuildOutput(
            scheme: scheme,
            platform: options.platform,
            product: XcodeParsing.parseAppProduct(json),
            macProduct: options.platform.isMac ? XcodeParsing.parseMacAppProduct(json, scheme: scheme) : nil,
            duration: result.duration,
            warnings: XcodeParsing.parseIssues(result.stdout, includeWarnings: true, limit: 200).filter { $0.severity == "warning" },
            notes: notes
        )
    }

    struct TestOutput {
        let scheme: String
        let passed: Bool
        let summary: String
        let resultBundle: String
        let notes: [String]
    }

    /// Flags added to `xcodebuild test` unless `extra_args` already set them. Parallel testing runs
    /// on clones of the simulator, outside minirun's reservations, and is a common reason
    /// xcodebuild hangs after building; a time allowance turns a hung test into a failure.
    static func testDefaults(extraArgs: [String]) -> [String] {
        var flags: [String] = []
        if !extraArgs.contains(where: { $0.hasPrefix("-parallel-testing") }) { flags += ["-parallel-testing-enabled", "NO"] }
        if !extraArgs.contains(where: { $0.hasPrefix("-test-timeouts-enabled") || $0.hasPrefix("-default-test-execution-time-allowance") }) {
            flags += ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "300"]
        }
        return flags
    }

    /// Without a testmanagerd that will take it, xcodebuild builds, then hangs until the stall timeout.
    private static func checkConsole() async throws {
        if let console = await ConsoleSession.state(), let problem = console.problem {
            throw ToolError(problem + " To fix: " + console.fix)
        }
    }

    /// A scheme built for testing, which any number of simulators can then test.
    struct TestBuild: Sendable {
        let scheme: String
        /// The .xctestrun file, next to the products it names.
        let xctestrun: String
        let targets: Set<String>
    }

    /// Builds the scheme and then `alsoSchemes` for testing, one after the other in the same derived
    /// data: what they share is built once.
    static func buildForTesting(_ options: Options, alsoSchemes: [String]) async throws -> (builds: [TestBuild], notes: [String]) {
        try await checkConsole()
        let (container, first) = try await resolveScheme(options, forTesting: true)
        try await prepareSharedPackages(container, scheme: first, options: options)
        let products = options.directory + "/.minirun/DerivedData/Build/Products"
        func files() -> Set<String> {
            Set(((try? FileManager.default.contentsOfDirectory(atPath: products)) ?? []).filter { $0.hasSuffix(".xctestrun") })
        }
        // Left from before, they'd be taken for this build's. xcodebuild writes them anew each time.
        for old in files() { try FileManager.default.removeItem(atPath: products + "/" + old) }

        var options = options, builds: [TestBuild] = [], notes: [String] = []
        var seen: Set<String> = []
        for scheme in [first] + alsoSchemes where !builds.contains(where: { $0.scheme == scheme }) {
            try Task.checkCancellation()
            let common = commonArgs(container, scheme: scheme, options: options)
            let (result, extra, said) = try await runSigningFallback({ ["xcodebuild"] + common + $0 + ["build-for-testing"] }, options: options, cwd: container.workingDirectory ?? options.directory)
            try Task.checkCancellation()
            guard result.succeeded else { throw ToolError(failureReport("Build of \(scheme) for testing", result: result, options: options)) }
            // The same signing for the next, or it would build everything again.
            options.extraArgs = extra
            notes += said
            let new = files().subtracting(seen)
            seen.formUnion(new)
            guard let file = new.first else { throw ToolError("\(scheme) has no tests: building it for testing left no .xctestrun file.") }
            guard new.count == 1 else {
                throw ToolError("\(scheme) has \(new.count) test plans (\(new.sorted().joined(separator: ", "))). Name the one to run with extra_args: [\"-testPlan\", \"…\"].")
            }
            var path = products + "/" + file
            if !alsoSchemes.isEmpty {
                // Building the next scheme takes this one's unit tests out of the app they're in
                // (SundayLoop.app/PlugIns). So each tests its own copy, which APFS makes at once and
                // without using any space.
                let copy = options.directory + "/.minirun/shards/" + scheme
                try? FileManager.default.removeItem(atPath: copy)
                try FileManager.default.createDirectory(atPath: (copy as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try FileManager.default.copyItem(atPath: products, toPath: copy)
                path = copy + "/" + file
            }
            builds.append(TestBuild(scheme: scheme, xctestrun: path, targets: TestShards.targets(xctestrun: FileManager.default.contents(atPath: path) ?? Data())))
        }
        return (builds, notes)
    }

    static func test(_ options: Options, onlyTesting: [String], skipTesting: [String]) async throws -> TestOutput {
        if options.platform == .ios, options.udid == nil { throw ToolError("Tests on iOS need a simulator.") }
        try await checkConsole()
        let (container, scheme) = try await resolveScheme(options, forTesting: true)
        try await prepareSharedPackages(container, scheme: scheme, options: options)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let bundle = options.directory + "/.minirun/results/\(scheme)-\(stamp).xcresult"
        try FileManager.default.createDirectory(atPath: (bundle as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let common = commonArgs(container, scheme: scheme, options: options)
        let filters = onlyTesting.map { "-only-testing:\($0)" } + skipTesting.map { "-skip-testing:\($0)" }
        // Applies to Mac tests too: parallel testing there runs extra test-runner processes.
        let defaults = testDefaults(extraArgs: options.extraArgs)
        let (result, _, notes) = try await runSigningFallback({ extra in
            // A retry writes to the same bundle path, which xcodebuild refuses if it exists.
            try? FileManager.default.removeItem(atPath: bundle)
            return ["xcodebuild"] + common + ["-resultBundlePath", bundle] + filters + defaults + extra + ["test"]
        }, options: options, cwd: container.workingDirectory ?? options.directory)

        var summary = ""
        if FileManager.default.fileExists(atPath: bundle) {
            // One after the other: the first to read a new bundle makes a database in it, and a second
            // one at the same time fails.
            let totals = await xcresult(["get", "test-results", "summary", "--path", bundle, "--compact"])
            let tests = await xcresult(["get", "test-results", "tests", "--path", bundle, "--compact"])
            summary = TestReport.text(summary: totals, tests: tests)
        }
        if result.timedOut {
            // Say so first: a partial result bundle can look like a plain failure.
            summary = [failureReport("Tests for \(scheme)", result: result, options: options), summary].filter { !$0.isEmpty }.joined(separator: "\n\n")
        } else if summary.isEmpty {
            summary = result.succeeded ? "Tests passed." : failureReport("Tests for \(scheme)", result: result, options: options)
        } else if !result.succeeded, !XcodeParsing.parseIssues(result.stdout).isEmpty {
            // Compile errors in test targets don't always show up in the result bundle.
            summary += "\n\nBuild issues:\n" + XcodeParsing.parseIssues(result.stdout).map(\.line).joined(separator: "\n")
        }
        return TestOutput(scheme: scheme, passed: result.succeeded, summary: summary, resultBundle: bundle, notes: notes)
    }

    /// What `xcresulttool` says about a result bundle, or nil if it can't read it.
    static func xcresult(_ arguments: [String]) async -> JSONValue? {
        guard let result = try? await Shell.run("/usr/bin/xcrun", ["xcresulttool"] + arguments, timeout: 120), result.succeeded else { return nil }
        return try? JSONValue.parse(result.stdout)
    }

    static func failureReport(_ what: String, result: ShellResult, options: Options? = nil) -> String {
        if result.stalled {
            let quiet = options?.stallTimeout.map { " for \(Int($0 / 60)) min" } ?? ""
            let freed = (options?.platform.isMac ?? false) ? "" : ", and the simulator is no longer busy"
            return "\(what) stopped: xcodebuild printed nothing\(quiet), so it was treated as hung and stopped\(freed). " +
                "This is usually the Mac, not your code (a stuck simulator, test runner or package resolution, " +
                "or no test daemon while you're switched away from the Mac: host_info checks that). " +
                "Pass a larger stall_seconds if the work really is that quiet. Last output:\n" + result.tail(1500)
        }
        if result.timedOut {
            let limit = options.map { " after \(Int($0.timeout / 60)) min" } ?? ""
            return "\(what) timed out\(limit) and was stopped. Last output:\n" + result.tail(1500)
        }
        let issues = XcodeParsing.parseIssues(result.stdout + "\n" + result.stderr)
        if issues.isEmpty {
            return "\(what) failed (exit \(result.exitCode)). Last output:\n" + result.tail(4000)
        }
        return "\(what) failed with \(issues.count) error(s):\n" + issues.map(\.line).joined(separator: "\n")
    }

    static func appendLog(_ url: URL?, _ text: String) {
        guard let url else { return }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
    }
}
