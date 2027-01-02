import AVFoundation
import Foundation
import ImageIO
import MiniRunKit
import UniformTypeIdentifiers

extension ToolRegistry {
    /// The screen as each failed UI test failed, for run_tests: lines and pictures to add to its
    /// result. Empty when no UI test failed or nothing was kept. The pictures stay on the Mac, next
    /// to the job's log. Simulators only: a macOS test's recording is of the whole desktop.
    func testPictures(resultBundle bundle: String, log: URL) async -> [ToolContent] {
        guard FileManager.default.fileExists(atPath: bundle), let tests = await Self.xcresult(["get", "test-results", "tests", "--path", bundle, "--compact"]) else { return [] }
        let failed = TestPictures.failedUITests(in: tests)
        guard !failed.isEmpty else { return [] }
        Self.deleteOldScreenshots(in: logsDirectory)
        var content: [ToolContent] = []
        for (index, test) in failed.prefix(TestPictures.limit).enumerated() where !Task.isCancelled {
            do {
                guard let picture = try await Self.picture(of: test, bundle: bundle) else {
                    XcodeBuild.appendLog(log, "\nNo screenshot or recording of \(test.name) was kept.\n")
                    continue
                }
                let path = log.deletingPathExtension().path + "-\(index + 1).jpg"
                try picture.write(to: URL(fileURLWithPath: path))
                content += [.text(TestPictures.line(path: path, test: test.name)), .image(data: picture, mimeType: "image/jpeg")]
            } catch {
                // The tests' own result matters more.
                XcodeBuild.appendLog(log, "\nCouldn't get a picture of \(test.name): \(error.localizedDescription)\n")
            }
        }
        if failed.count > TestPictures.limit, !content.isEmpty {
            content.append(.text("Only the first \(TestPictures.limit) of \(failed.count) failed UI tests get a picture. The result bundle has the rest."))
        }
        return content
    }

    private static func picture(of test: TestPictures.Test, bundle: String) async throws -> Data? {
        guard let activities = await xcresult(["get", "test-results", "activities", "--path", bundle, "--test-id", test.id, "--compact"]),
              let source = TestPictures.source(in: activities) else { return nil }
        let attachment: TestPictures.Attachment
        switch source {
        case .image(let image): attachment = image
        case .frame(let recording, _): attachment = recording
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-attachments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        // Only the one file: each repetition has its own recording, of 100 MB or more.
        _ = try await Shell.check(
            "/usr/bin/xcrun",
            ["xcresulttool", "export", "attachments", "--path", bundle, "--test-id", test.id, "--filter", attachment.name, "--output-path", folder.path],
            timeout: 120, what: "xcresulttool export attachments"
        )
        let manifest = try JSONValue.parse(Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        guard let name = TestPictures.exportedFile(in: manifest, for: attachment) else { throw ToolError("xcresulttool didn't export \(attachment.name).") }
        let file = folder.appendingPathComponent(name)
        switch source {
        case .image: return try GIFMaker.halfSize(image: file)
        case .frame(_, let seconds): return try await GIFMaker.frame(video: file, at: seconds)
        }
    }

    private static func xcresult(_ arguments: [String]) async -> JSONValue? {
        guard let result = try? await Shell.run("/usr/bin/xcrun", ["xcresulttool"] + arguments, timeout: 120), result.succeeded else { return nil }
        return try? JSONValue.parse(result.stdout)
    }
}
