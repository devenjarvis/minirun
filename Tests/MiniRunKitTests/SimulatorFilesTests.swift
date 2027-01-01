import Foundation
import XCTest
@testable import MiniRunKit

final class SimulatorFilesTests: XCTestCase {
    private let udid = "A304BC0A-F309-4CE2-A3BF-54E9B054C770"
    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "simulatorfiles-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func container(_ name: String) -> String { "\(dir!)/\(udid)/data/Containers/Data/Application/\(name)" }

    private func write(_ path: String, _ data: Data = Data("x".utf8)) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
    }

    private func makeApp(_ name: String, bundleID: String?) throws {
        if let bundleID {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["MCMMetadataIdentifier": bundleID], format: .xml, options: 0)
            try write(container(name) + "/.com.apple.mobile_container_manager.metadata.plist", plist)
        }
        for file in ["tmp/rides-1/a.json", "tmp/clip.mov", "Documents/keep", "Library/Preferences/keep",
                     "Library/Caches/app/tiles/keep", "Library/Caches/app/com.apple.e5rt.e5bundlecache/24B/model"] {
            try write(container(name) + "/" + file)
        }
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func testClearsTemporaryFilesAndCompiledModelsOnly() throws {
        try makeApp("app", bundleID: "com.example.app")
        XCTAssertEqual(SimulatorFiles.clear(udid: udid, devicesFolder: dir), 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: container("app") + "/tmp"), [], "tmp itself stays")
        XCTAssertFalse(exists(container("app") + "/Library/Caches/app/com.apple.e5rt.e5bundlecache"))
        for kept in ["Documents/keep", "Library/Preferences/keep", "Library/Caches/app/tiles/keep"] {
            XCTAssertTrue(exists(container("app") + "/" + kept), kept)
        }
        XCTAssertEqual(SimulatorFiles.clear(udid: udid, devicesFolder: dir), 0)
    }

    func testLeavesAppleAppsAndUnknownContainersAlone() throws {
        try makeApp("safari", bundleID: "com.apple.mobilesafari")
        try makeApp("unknown", bundleID: nil)
        XCTAssertEqual(SimulatorFiles.disposable(udid: udid, devicesFolder: dir), [])
    }

    func testListsSimulatorsOnDisk() throws {
        try write("\(dir!)/device_set.plist")
        try write("\(dir!)/\(udid)/device.plist")
        XCTAssertEqual(SimulatorFiles.simulators(devicesFolder: dir), [udid])
        XCTAssertEqual(SimulatorFiles.simulators(devicesFolder: dir + "/missing"), [])
    }

    func testSparesSimulatorsInUse() {
        let now = Date()
        let claims = [
            "old": SimulatorClaim(label: "o/a@main", updatedAt: now.addingTimeInterval(-7200)),
            "recent": SimulatorClaim(updatedAt: now.addingTimeInterval(-60)),
            "busy": SimulatorClaim(updatedAt: now.addingTimeInterval(-7200)),
        ]
        XCTAssertEqual(
            SimulatorFiles.spare(["old", "recent", "busy", "mine", "off"], booted: ["old", "recent", "busy", "mine"], claims: claims, busy: ["busy"], now: now),
            ["old", "off"])
    }
}
