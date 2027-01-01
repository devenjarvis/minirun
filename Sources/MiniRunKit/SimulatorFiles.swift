import Foundation

/// Clears what apps leave behind in a simulator and nobody needs again. iOS purges an app's `tmp`
/// by itself; a simulator never does, and an app keeps its data container when it's reinstalled.
/// So a test suite that leaves temporary files adds to them on every run, tens of GB within days.
public enum SimulatorFiles {
    /// Where CoreSimulator keeps simulators, one folder per UDID.
    public static var devicesFolder: String {
        MiniRunConfig.home + "/Library/Developer/CoreSimulator/Devices"
    }

    /// Core ML's compiled models, in `Library/Caches/<bundle id>/`. Each install of an app adds its
    /// own copies (often 100 MB or more) and the old ones stay. Core ML remakes them when needed.
    static let modelCache = "com.apple.e5rt.e5bundlecache"

    /// The UDIDs of every simulator on disk.
    public static func simulators(devicesFolder: String = devicesFolder) -> [String] {
        contents(devicesFolder).filter { UUID(uuidString: $0) != nil }
    }

    /// The disposable files and folders in the simulator's app containers: everything in each
    /// app's `tmp`, and its compiled models. Apple's own apps are left alone, and so is all other
    /// app data (Documents, preferences, other caches).
    public static func disposable(udid: String, devicesFolder: String = devicesFolder) -> [String] {
        let containers = devicesFolder + "/" + udid + "/data/Containers/Data/Application"
        return contents(containers).flatMap { name -> [String] in
            let container = containers + "/" + name
            guard let bundleID = bundleID(container: container), !bundleID.hasPrefix("com.apple.") else { return [] }
            let caches = container + "/Library/Caches"
            let models = contents(caches).map { caches + "/" + $0 + "/" + modelCache }
                .filter { FileManager.default.fileExists(atPath: $0) }
            return contents(container + "/tmp").map { container + "/tmp/" + $0 } + models
        }
    }

    /// Deletes the simulator's `disposable` files. Returns how many were deleted; one that can't be
    /// is skipped.
    @discardableResult
    public static func clear(udid: String, devicesFolder: String = devicesFolder) -> Int {
        disposable(udid: udid, devicesFolder: devicesFolder)
            .filter { (try? FileManager.default.removeItem(atPath: $0)) != nil }.count
    }

    /// The simulators to clear while the disk is low: not `busy`, not used by a session in the last
    /// `WorkspaceCleanup.recentUse`, and not booted by someone other than minirun (a booted
    /// simulator without a claim), whose app may be running.
    public static func spare(_ udids: [String], booted: Set<String>, claims: [String: SimulatorClaim], busy: Set<String>, now: Date = Date()) -> [String] {
        let cutoff = now.addingTimeInterval(-WorkspaceCleanup.recentUse)
        return udids.filter { udid in
            guard !busy.contains(udid) else { return false }
            guard let claim = claims[udid] else { return !booted.contains(udid) }
            return claim.updatedAt < cutoff
        }
    }

    /// The app a data container belongs to, from the metadata CoreSimulator keeps in it.
    private static func bundleID(container: String) -> String? {
        guard let data = FileManager.default.contents(atPath: container + "/.com.apple.mobile_container_manager.metadata.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }

    private static func contents(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }
}
