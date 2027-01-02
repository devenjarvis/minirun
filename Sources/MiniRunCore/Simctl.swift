import Foundation
import MiniRunKit

/// Thin wrapper over `xcrun simctl` for lifecycle and app management (stable, documented commands).
enum Simctl {
    typealias Device = XcodeParsing.SimDevice

    static func run(_ args: [String], timeout: TimeInterval = 120, what: String? = nil) async throws -> ShellResult {
        try await Shell.check("/usr/bin/xcrun", ["simctl"] + args, timeout: timeout, what: what ?? "simctl \(args.first ?? "")")
    }

    static func devices() async throws -> [Device] {
        let result = try await run(["list", "devices", "--json"], timeout: 60)
        return try XcodeParsing.parseDevices(Data(result.stdout.utf8))
    }

    /// Creates a new simulator of the same model and runtime as `like`. Returns its UDID.
    static func create(name: String, like: Device) async throws -> String {
        guard let type = like.deviceType else { throw ToolError("Can't tell what kind of device \(like.name) is, so a copy can't be created. Pass device with a simulator that isn't in use.") }
        let result = try await run(["create", name, type, like.runtime], timeout: 120, what: "Creating \(name)")
        let udid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !udid.isEmpty else { throw ToolError("simctl create didn't return a UDID.") }
        return udid
    }

    /// Clones a shut-down simulator, data and all, under a new name. Returns the copy's UDID.
    static func clone(_ source: Device, name: String) async throws -> String {
        let result = try await run(["clone", source.udid, name], timeout: 120, what: "Cloning \(source.name) as \(name)")
        let udid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !udid.isEmpty else { throw ToolError("simctl clone didn't return a UDID.") }
        return udid
    }

    static func boot(_ udid: String) async throws {
        let result = try await Shell.run("/usr/bin/xcrun", ["simctl", "boot", udid], timeout: 120)
        // "Unable to boot device in current state: Booted" is fine.
        if !result.succeeded && !result.stderr.contains("current state: Booted") {
            throw ToolError("Booting \(udid) failed:\n\(result.tail(2000))")
        }
        // A new simulator's first boot runs a data migration that can take several minutes.
        _ = try await run(["bootstatus", udid, "-b"], timeout: 900, what: "Waiting for the simulator to finish booting")
        // Simulator.app isn't required for automation, but opening it makes demos visible on the Mac.
        _ = try? await Shell.run("/usr/bin/open", ["-g", "-a", "Simulator", "--args", "-CurrentDeviceUDID", udid], timeout: 20)
    }

    static func shutdown(_ udid: String) async throws {
        let result = try await Shell.run("/usr/bin/xcrun", ["simctl", "shutdown", udid], timeout: 120)
        if !result.succeeded && !result.stderr.contains("current state: Shutdown") {
            throw ToolError("Shutting down \(udid) failed:\n\(result.tail(2000))")
        }
    }

    static func install(_ udid: String, appPath: String) async throws {
        _ = try await run(["install", udid, appPath], timeout: 300, what: "Installing \(URL(fileURLWithPath: appPath).lastPathComponent)")
    }

    static func uninstall(_ udid: String, bundleID: String) async throws {
        _ = try await run(["uninstall", udid, bundleID], timeout: 120)
    }

    /// Launches an app and returns its pid.
    static func launch(_ udid: String, bundleID: String, arguments: [String] = [], environment: [String: String] = [:], terminateExisting: Bool = true, printingTo output: AppOutput? = nil) async throws -> String {
        var args = ["launch"]
        if let output { args += ["--stdout=\(output.stdout)", "--stderr=\(output.stderr)"] }
        if terminateExisting { args.append("--terminate-running-process") }
        args += [udid, bundleID] + arguments
        // simctl forwards SIMCTL_CHILD_* variables into the launched app's environment.
        let env = Dictionary(uniqueKeysWithValues: environment.map { ("SIMCTL_CHILD_" + $0.key, $0.value) })
        let result = try await Shell.run("/usr/bin/xcrun", ["simctl"] + args, environment: env, timeout: 120)
        guard result.succeeded else { throw ToolError("Launching \(bundleID) failed:\n\(result.tail(2000))") }
        // Output: "com.example.app: 12345"
        return result.stdout.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    /// Files an app's stdout and stderr go to. simctl takes the paths as the simulator sees them,
    /// so they're in its own tmp.
    struct AppOutput {
        private let name = "/tmp/minirun-launch-" + UUID().uuidString
        private let data: String
        var stdout: String { name + ".out" }
        var stderr: String { name + ".err" }

        init(udid: String) { data = SimulatorFiles.devicesFolder + "/\(udid)/data" }

        /// What it printed so far, and nothing if that can't be read.
        func read() -> (stdout: String, stderr: String) {
            func text(_ path: String) -> String { FileManager.default.contents(atPath: data + path).map { String(decoding: $0, as: UTF8.self) } ?? "" }
            return (text(stdout), text(stderr))
        }

        func delete() { for path in [stdout, stderr] { try? FileManager.default.removeItem(atPath: data + path) } }
    }

    static func terminate(_ udid: String, bundleID: String) async throws {
        let result = try await Shell.run("/usr/bin/xcrun", ["simctl", "terminate", udid, bundleID], timeout: 60)
        if !result.succeeded && !result.stderr.contains("found nothing to terminate") {
            throw ToolError("Terminating \(bundleID) failed:\n\(result.tail(2000))")
        }
    }

    static func openURL(_ udid: String, url: String) async throws {
        _ = try await run(["openurl", udid, url], timeout: 60)
    }

    static func setPasteboard(_ udid: String, text: String) async throws {
        let result = try await Shell.run("/usr/bin/xcrun", ["simctl", "pbcopy", udid], timeout: 30, stdin: Data(text.utf8))
        guard result.succeeded else { throw ToolError("Setting the pasteboard failed:\n\(result.tail(1000))") }
    }

    static func setAppearance(_ udid: String, dark: Bool) async throws {
        _ = try await run(["ui", udid, "appearance", dark ? "dark" : "light"], timeout: 30)
    }

    /// The Dynamic Type sizes `simctl ui content_size` takes, smallest first.
    static let contentSizes = [
        "extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large",
        "accessibility-medium", "accessibility-large", "accessibility-extra-large",
        "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large",
    ]

    static func setContentSize(_ udid: String, size: String) async throws {
        _ = try await run(["ui", udid, "content_size", size], timeout: 30)
    }

    static func setIncreaseContrast(_ udid: String, enabled: Bool) async throws {
        _ = try await run(["ui", udid, "increase_contrast", enabled ? "enabled" : "disabled"], timeout: 30)
    }

    static func setLocation(_ udid: String, latitude: Double, longitude: Double) async throws {
        _ = try await run(["location", udid, "set", "\(latitude),\(longitude)"], timeout: 30)
    }

    /// Takes back every permission granted to any app.
    static func resetPrivacy(_ udid: String) async throws {
        _ = try await run(["privacy", udid, "reset", "all"], timeout: 30)
    }

    /// Lets apps show their accessibility tree again. On iOS 26 a UI test turns that off for the whole
    /// simulator as it ends, and describe_ui then finds apps empty. Counts for apps launched after it.
    static func allowAccessibility(_ udid: String) async {
        let domain = "com.apple.Accessibility", key = "ApplicationAccessibilityEnabled"
        _ = try? await Shell.run("/usr/bin/xcrun", ["simctl", "spawn", udid, "defaults", "write", domain, key, "-bool", "true"], timeout: 30)
        _ = try? await Shell.run("/usr/bin/xcrun", ["simctl", "spawn", udid, "notifyutil", "-p", "com.apple.accessibility.cache.app.ax"], timeout: 30)
    }

    /// Deletes every keychain item and added certificate.
    static func resetKeychain(_ udid: String) async throws {
        _ = try await run(["keychain", udid, "reset"], timeout: 30)
    }

    static func privacy(_ udid: String, action: String, service: String, bundleID: String) async throws {
        _ = try await run(["privacy", udid, action, service, bundleID], timeout: 30)
    }

    static func addMedia(_ udid: String, paths: [String]) async throws {
        _ = try await run(["addmedia", udid] + paths, timeout: 120)
    }

    /// Clean status bar (9:41, full battery) for demos and screenshots.
    static func overrideStatusBar(_ udid: String, clear: Bool) async throws {
        if clear {
            _ = try await run(["status_bar", udid, "clear"], timeout: 30)
        } else {
            _ = try await run([
                "status_bar", udid, "override", "--time", "9:41", "--dataNetwork", "wifi", "--wifiMode", "active",
                "--wifiBars", "3", "--cellularMode", "active", "--cellularBars", "4", "--batteryState", "charged", "--batteryLevel", "100",
            ], timeout: 30)
        }
    }

    /// Recent unified log lines from the simulator, optionally filtered to one process.
    static func logs(_ udid: String, process: String?, seconds: Int, filter: String?) async throws -> String {
        var predicate: [String] = []
        if let process, !process.isEmpty { predicate.append("process == \"\(process.replacingOccurrences(of: "\"", with: ""))\"") }
        if let filter, !filter.isEmpty { predicate.append("eventMessage CONTAINS[c] \"\(filter.replacingOccurrences(of: "\"", with: ""))\"") }
        var args = ["spawn", udid, "log", "show", "--style", "compact", "--last", "\(max(1, seconds))s"]
        if !predicate.isEmpty { args += ["--predicate", predicate.joined(separator: " AND ")] }
        let result = try await run(args, timeout: 90, what: "Reading simulator logs")
        let lines = result.stdout.split(separator: "\n").filter { !$0.hasPrefix("Timestamp") && !$0.hasPrefix("Filtering the log data") }
        return lines.suffix(300).joined(separator: "\n")
    }

    /// Where an installed app's .app ("app") or its data ("data") is on the Mac.
    static func container(_ udid: String, bundleID: String, _ kind: String) async throws -> String {
        let path = try await run(["get_app_container", udid, bundleID, kind], timeout: 30, what: "Finding \(bundleID)'s files").stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { throw ToolError("simctl didn't say where \(bundleID)'s files are.") }
        return path
    }

    /// The executable name of an installed app (used to filter logs).
    static func executableName(_ udid: String, bundleID: String) async -> String? {
        guard let result = try? await Shell.run("/usr/bin/xcrun", ["simctl", "get_app_container", udid, bundleID, "app"], timeout: 30),
              result.succeeded else { return nil }
        let appPath = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = NSDictionary(contentsOfFile: appPath + "/Info.plist")
        return info?["CFBundleExecutable"] as? String
    }
}
