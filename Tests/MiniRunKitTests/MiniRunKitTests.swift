import XCTest
@testable import MiniRunKit

final class JSONValueTests: XCTestCase {
    func testRoundTrip() throws {
        let value: JSONValue = ["a": 1, "b": [true, "x", 2.5], "c": nil]
        let decoded = try JSONValue.parse(value.encoded())
        XCTAssertEqual(decoded, value)
        XCTAssertEqual(decoded["a"]?.intValue, 1)
        XCTAssertEqual(value.encodedString(), #"{"a":1,"b":[true,"x",2.5],"c":null}"#)
    }

    func testArguments() {
        let args = ToolArguments(["x": 12.5, "s": "  hi ", "flag": "true", "list": ["a", "b"], "one": "c"])
        XCTAssertEqual(args.double("x"), 12.5)
        XCTAssertEqual(args.string("s"), "hi")
        XCTAssertEqual(args.rawString("s"), "  hi ")
        XCTAssertEqual(args.bool("flag"), true)
        XCTAssertEqual(args.strings("list"), ["a", "b"])
        XCTAssertEqual(args.strings("one"), ["c"])
        XCTAssertThrowsError(try args.requireString("missing"))
    }
}

final class RelayProtocolTests: XCTestCase {
    func testFrameEncoding() throws {
        let payload = Data([0xFF, 0xD8, 0x01, 0x02])
        let frame = RelayProtocol.encodeFrame(kind: .jpeg, sequence: 0x01020304, payload: payload)
        XCTAssertEqual([UInt8](frame.prefix(5)), [1, 1, 2, 3, 4])
        let decoded = try XCTUnwrap(RelayProtocol.decodeFrame(frame))
        XCTAssertEqual(decoded.kind, 1)
        XCTAssertEqual(decoded.sequence, 0x01020304)
        XCTAssertEqual(decoded.key, "")
        XCTAssertEqual(Data(decoded.payload), payload)

        let keyed = RelayProtocol.encodeFrame(key: "SIM-A", sequence: 9, payload: payload)
        XCTAssertEqual([UInt8](keyed.prefix(11)), [2, 0, 0, 0, 9, 5] + Array("SIM-A".utf8))
        let decodedKeyed = try XCTUnwrap(RelayProtocol.decodeFrame(keyed))
        XCTAssertEqual(decodedKeyed.key, "SIM-A")
        XCTAssertEqual(decodedKeyed.sequence, 9)
        XCTAssertEqual(Data(decodedKeyed.payload), payload)
        XCTAssertNil(RelayProtocol.decodeFrame(Data([2, 0, 0, 0, 1, 9, 65])), "key longer than the frame")

        let video = RelayProtocol.encodeVideoFrame(key: "SIM-A", sequence: 3, keyframe: true, payload: Data([0, 0, 0, 1, 0x65]))
        XCTAssertEqual([UInt8](video), [3, 0, 0, 0, 3, 5] + Array("SIM-A".utf8) + [1, 0, 0, 0, 1, 0x65])
        let decodedVideo = try XCTUnwrap(RelayProtocol.decodeFrame(video))
        XCTAssertEqual(decodedVideo.key, "SIM-A")
        XCTAssertEqual([UInt8](decodedVideo.payload), [1, 0, 0, 0, 1, 0x65], "flags byte, then Annex B")
        XCTAssertEqual(RelayProtocol.encodeVideoFrame(key: "", sequence: 4, keyframe: false, payload: Data([9]))[6], 0)
    }

    func testAnnexB() throws {
        let sps = Data([0x67, 0x4D, 0x40, 0x1F])
        let pps = Data([0x68, 0xEE])
        let avcc = Data([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 1, 0x06])
        let annexB = try XCTUnwrap(H264.annexB(lengthPrefixed: avcc, parameterSets: [sps, pps]))
        XCTAssertEqual([UInt8](annexB), [0, 0, 0, 1, 0x67, 0x4D, 0x40, 0x1F, 0, 0, 0, 1, 0x68, 0xEE, 0, 0, 0, 1, 0x65, 0xAA, 0, 0, 0, 1, 0x06])
        XCTAssertEqual([UInt8](try XCTUnwrap(H264.annexB(lengthPrefixed: Data([0, 1, 0x41]), lengthSize: 2))), [0, 0, 0, 1, 0x41])
        XCTAssertNil(H264.annexB(lengthPrefixed: Data([0, 0, 0, 5, 0x65])), "length past the end")
        XCTAssertNil(H264.annexB(lengthPrefixed: Data([0, 0])), "truncated length")
        XCTAssertEqual(H264.annexB(lengthPrefixed: Data()), Data())
    }

    func testSPSWithoutReordering() throws {
        // A VideoToolbox Constrained Baseline SPS (698x1016, one reference frame, no VUI).
        let sps = Data([0x27, 0x42, 0xc0, 0x1f, 0xab, 0x40, 0x58, 0x04, 0x0f, 0x24, 0xa8])
        let rewritten = [UInt8](H264.withoutReordering(sps: sps))
        XCTAssertEqual(Array(rewritten.prefix(4)), [0x27, 0x42, 0xc0, 0x1f], "header, profile and level unchanged")

        var r = H264.BitReader(H264.unescape(Array(rewritten.dropFirst(4))))
        // sps id, log2_max_frame_num, poc type, log2_max_poc_lsb, refs, gaps, width, height
        XCTAssertEqual([r.ue(), r.ue(), r.ue(), r.ue(), r.ue(), r.bit(), r.ue(), r.ue()], [0, 1, 0, 2, 1, 0, 43, 63])
        XCTAssertEqual([r.bit(), r.bit(), r.bit()], [1, 1, 1], "frame_mbs_only, direct_8x8, cropping")
        XCTAssertEqual([r.ue(), r.ue(), r.ue(), r.ue()], [0, 3, 0, 4], "crop offsets kept")
        XCTAssertEqual(r.bit(), 1, "now has a VUI")
        XCTAssertEqual(r.bits(8), 0)
        XCTAssertEqual([r.bit(), r.bit()], [1, 1], "bitstream_restriction, mv over boundaries")
        XCTAssertEqual([r.ue(), r.ue(), r.ue(), r.ue(), r.ue(), r.ue()], [0, 0, 15, 15, 0, 1], "no reordering, one frame buffered")
        XCTAssertEqual(r.bit(), 1, "stop bit")

        XCTAssertEqual(H264.withoutReordering(sps: Data(rewritten)), Data(rewritten), "already has a VUI")
        XCTAssertNil(H264.maxNumReorderFrames(sps: sps))
        XCTAssertEqual(H264.maxNumReorderFrames(sps: Data(rewritten)), 0)
        XCTAssertEqual(H264.withoutReordering(sps: Data([0x28, 0xce, 0x3c, 0x80])), Data([0x28, 0xce, 0x3c, 0x80]), "not an SPS")
        XCTAssertEqual(H264.escape([0, 0, 1, 0, 0, 0]), [0, 0, 3, 1, 0, 0, 3, 0])
        XCTAssertEqual(H264.unescape([0, 0, 3, 1, 0, 0, 3, 0]), [0, 0, 1, 0, 0, 0])
    }

    func testLowLatencySPS() throws {
        // VideoToolbox's low-latency mode, Constrained High (602x1310, five reference frames). It
        // writes a VUI (video signal type) that already says frames are never reordered.
        let lowLatency = Data([0x27, 0x64, 0x0c, 0x1f, 0xac, 0x13, 0x14, 0x60, 0x26, 0x02, 0x97, 0x92, 0xa6, 0xa0, 0x40, 0x40, 0x40, 0xf0, 0x80, 0x42, 0x68])
        XCTAssertEqual(H264.maxNumReorderFrames(sps: lowLatency), 0)
        XCTAssertEqual(H264.withoutReordering(sps: lowLatency), lowLatency)

        // The same SPS with bitstream_restriction_flag cleared: the restriction is added to its VUI.
        let unrestricted = Data([0x27, 0x64, 0x0c, 0x1f, 0xac, 0x13, 0x14, 0x60, 0x26, 0x02, 0x97, 0x92, 0xa6, 0xa0, 0x40, 0x40, 0x40, 0x40])
        XCTAssertNil(H264.maxNumReorderFrames(sps: unrestricted))
        XCTAssertEqual(H264.withoutReordering(sps: unrestricted), lowLatency)
    }

    func testBitrate() {
        let smooth = H264.bitrate(width: 602, height: 1310, fps: 30, quality: 55)
        XCTAssertGreaterThan(smooth, 1_000_000)
        XCTAssertLessThan(smooth, 2_000_000)
        XCTAssertEqual(H264.bitrate(width: 100, height: 100, fps: 1, quality: 10), 150_000)
        XCTAssertEqual(H264.bitrate(width: 4000, height: 4000, fps: 30, quality: 95), 8_000_000)
    }

    func testDecodeMessages() {
        XCTAssertEqual(
            RelayProtocol.decode(#"{"type":"call","id":"7","tool":"tap","arguments":{"x":1}}"#),
            .call(id: "7", tool: "tap", arguments: ["x": 1])
        )
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"call","tool":"tap"}"#), .call(id: nil, tool: "tap", arguments: [:]))
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"stream","action":"stop"}"#), .streams([]))
        XCTAssertEqual(
            RelayProtocol.decode(#"{"type":"stream","action":"start","fps":100,"quality":5,"scale":0.5}"#),
            .streams([.init(key: "", fps: 30, quality: 10, scale: 0.5)]),
            "version 1 relays"
        )
        XCTAssertEqual(
            RelayProtocol.decode(#"{"type":"stream","action":"set","streams":[{"udid":null,"fps":12,"quality":60,"scale":0.5},{"udid":"SIM-B","fps":6,"quality":45,"scale":0.33}]}"#),
            .streams([.init(key: "", fps: 12, quality: 60, scale: 0.5), .init(key: "SIM-B", fps: 6, quality: 45, scale: 0.33)])
        )
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"ack","seq":42}"#), .ack(sequence: 42, key: ""))
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"ack","seq":42,"key":"SIM-B"}"#), .ack(sequence: 42, key: "SIM-B"))
        XCTAssertEqual(
            RelayProtocol.decode(#"{"type":"stream","action":"set","streams":[{"udid":"SIM-A","fps":30,"quality":55,"scale":0.5,"codec":"h264"},{"udid":"SIM-B","codec":"vp9"}]}"#),
            .streams([.init(key: "SIM-A", fps: 30, quality: 55, scale: 0.5, codec: .h264), .init(key: "SIM-B", fps: 12, quality: 60, scale: 0.5)]),
            "unknown codecs fall back to JPEG"
        )
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"keyframe","key":"SIM-A"}"#), .keyframe(key: "SIM-A"))
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"pending","ids":["a","b"]}"#), .pending(ids: ["a", "b"]))
        XCTAssertEqual(
            RelayProtocol.decode(#"{"type":"touch","device":"SIM-A","phase":"move","x":12.5,"y":40}"#),
            .touch(udid: "SIM-A", phase: "move", x: 12.5, y: 40)
        )
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"touch","phase":"down","x":1,"y":2}"#), .unknown(#"{"type":"touch","phase":"down","x":1,"y":2}"#), "no device")
        if case .unknown = RelayProtocol.decode("garbage") {} else { XCTFail("expected unknown") }
    }

    func testProbeEchoesTimeAndViewer() {
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"probe","t":1234.5,"viewer":"v-1"}"#), .probe(t: 1234.5, viewer: "v-1"))
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"probe","t":1}"#), .unknown(#"{"type":"probe","t":1}"#), "no viewer")
        XCTAssertEqual(RelayProtocol.decode(#"{"type":"probe","viewer":"v-1"}"#), .unknown(#"{"type":"probe","viewer":"v-1"}"#), "no time")
        let echo = RelayProtocol.probe(t: 1234.5, viewer: "v-1")
        XCTAssertEqual(echo, ["type": "probe", "t": 1234.5, "viewer": "v-1"])
        XCTAssertEqual(RelayProtocol.decode(echo.encodedString()), .probe(t: 1234.5, viewer: "v-1"))
    }

    func testStatsMessage() {
        let message = RelayProtocol.stats(key: "SIM-A", codec: .h264, fps: 29.96, pipelineMs: 12.345, pipelineP95Ms: 20.06)
        XCTAssertEqual(message, ["type": "stats", "key": "SIM-A", "codec": "h264", "fps": 30, "pipelineMs": 12.3, "pipelineP95Ms": 20.1])
        let touched = RelayProtocol.stats(key: "", codec: .jpeg, fps: 6, pipelineMs: 40, pipelineP95Ms: 50, touchMs: 80.04, touchP95Ms: 120)
        XCTAssertEqual(touched["touchMs"], 80)
        XCTAssertEqual(touched["touchP95Ms"], 120)
        XCTAssertEqual(touched["codec"], "jpeg")
    }

    func testLatencyStats() throws {
        var stats = LatencyStats()
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        func at(_ ms: Double) -> Date { start.addingTimeInterval(ms / 1000) }
        XCTAssertNil(stats.message(key: "K", codec: .h264, now: start), "no frames yet")

        // Frames 10 ms and 30 ms from capture to socket.
        stats.frameSent(capturedAt: at(0), sentAt: at(10))
        XCTAssertNil(stats.message(key: "K", codec: .h264, now: at(10)), "less than a second")
        stats.frameSent(capturedAt: at(500), sentAt: at(530))
        let first = try XCTUnwrap(stats.message(key: "K", codec: .h264, now: at(1100)))
        XCTAssertEqual(first["pipelineMs"], 20)
        XCTAssertEqual(first["pipelineP95Ms"], 30)
        XCTAssertEqual(first["fps"], 1.8, "2 frames in 1.09 s")
        XCTAssertNil(first["touchMs"], "no touches yet")
        XCTAssertNil(stats.message(key: "K", codec: .h264, now: at(1500)), "at most once a second")

        // A touch at 2000 ms. A frame captured before it doesn't show it, nor does one that
        // repeats the last picture; the next changed frame captured after it does.
        stats.touched(at: at(2000))
        stats.touched(at: at(2010)) // the earlier touch still counts
        stats.frameSent(capturedAt: at(1990), sentAt: at(2020))
        stats.frameSent(capturedAt: at(2030), sentAt: at(2040), changed: false)
        stats.frameSent(capturedAt: at(2050), sentAt: at(2070))
        stats.frameSent(capturedAt: at(2100), sentAt: at(2110)) // no touch pending
        let second = try XCTUnwrap(stats.message(key: "K", codec: .h264, now: at(2110)))
        XCTAssertEqual(second["touchMs"], 70)
        XCTAssertEqual(second["touchP95Ms"], 70)
        XCTAssertEqual(second["key"], "K")

        // A touch that never changes the screen is dropped, not matched with a later change.
        stats.touched(at: at(3000))
        stats.frameSent(capturedAt: at(5500), sentAt: at(5510))
        stats.touched(at: at(6000))
        stats.frameSent(capturedAt: at(6000), sentAt: at(6040))
        let third = try XCTUnwrap(stats.message(key: "K", codec: .h264, now: at(6040)))
        XCTAssertEqual(third["touchMs"], 55, "(70 + 40) / 2")
    }

    func testPercentile() {
        XCTAssertEqual(LatencyStats.percentile([5], 0.95), 5)
        XCTAssertEqual(LatencyStats.percentile(Array(stride(from: 1.0, through: 100, by: 1)).shuffled(), 0.95), 95)
        XCTAssertEqual(LatencyStats.percentile([1, 2, 3, 4], 0.5), 2)
    }

    func testResultShape() {
        let result = ToolResult([.text("hi"), .image(data: Data([1, 2]), mimeType: "image/jpeg")])
        let message = RelayProtocol.result(id: "1", result: result)
        XCTAssertEqual(message["result"]?["content"]?.arrayValue?.count, 2)
        XCTAssertEqual(message["result"]?["content"]?.arrayValue?[1]["data"]?.stringValue, "AQI=")
        XCTAssertEqual(message["result"]?["isError"], false)
        XCTAssertNil(message["job"], "only results of jobs have one")
    }

    func testCallLedger() {
        let ledger = CallLedger(keep: 60)
        let start = Date()
        XCTAssertEqual(ledger.state(of: "a"), .unknown)
        ledger.start("a")
        XCTAssertEqual(ledger.state(of: "a"), .running)
        ledger.finish("a", result: .text("done"), now: start)
        XCTAssertEqual(ledger.state(of: "a", now: start.addingTimeInterval(59)), .finished(.text("done")))
        XCTAssertEqual(ledger.state(of: "a", now: start.addingTimeInterval(61)), .unknown)
        // Finishing another call forgets the old results.
        ledger.finish("b", result: .text("b"), now: start.addingTimeInterval(61))
        XCTAssertEqual(ledger.state(of: "a", now: start), .unknown)
    }
}

final class XcodeParsingTests: XCTestCase {
    let devicesJSON = """
    {"devices":{
      "com.apple.CoreSimulator.SimRuntime.iOS-18-6":[{"udid":"A","name":"iPhone 16","state":"Shutdown","isAvailable":true}],
      "com.apple.CoreSimulator.SimRuntime.iOS-26-0":[
        {"udid":"B","name":"iPhone 17 Pro","state":"Shutdown","isAvailable":true},
        {"udid":"C","name":"iPhone SE (3rd generation)","state":"Shutdown","isAvailable":true},
        {"udid":"D","name":"iPad Air","state":"Booted","isAvailable":true},
        {"udid":"E","name":"Broken","state":"Shutdown","isAvailable":false}],
      "com.apple.CoreSimulator.SimRuntime.watchOS-26-0":[{"udid":"W","name":"Apple Watch","state":"Shutdown","isAvailable":true}]
    }}
    """

    func testParseAndPickDevices() throws {
        let devices = try XcodeParsing.parseDevices(Data(devicesJSON.utf8))
        XCTAssertEqual(devices.first?.udid, "D", "booted first")
        XCTAssertEqual(devices.first?.runtimeName, "iOS 26.0")
        XCTAssertEqual(XcodeParsing.pickDevice(devices, query: nil)?.udid, "D")
        XCTAssertEqual(XcodeParsing.pickDevice(devices, query: "b")?.udid, "B")
        XCTAssertEqual(XcodeParsing.pickDevice(devices, query: "iphone 16")?.udid, "A")
        XCTAssertNil(XcodeParsing.pickDevice(devices, query: "Broken"))

        let none = devices.map { XcodeParsing.SimDevice(udid: $0.udid, name: $0.name, state: "Shutdown", runtime: $0.runtime, isAvailable: $0.isAvailable) }
        XCTAssertEqual(XcodeParsing.pickDevice(none, query: nil)?.udid, "B", "newest non-SE iPhone")
        XCTAssertEqual(XcodeParsing.pickDevice(none, query: nil, preferredName: "iPhone 16")?.udid, "A")
        XCTAssertNil(XcodeParsing.pickDevice(none, query: "booted"))
    }

    func testDefaultiPhoneSkipsDuoAndPrefersNewestPro() throws {
        // The Duo alone on the newest runtime sorts first, but it's a foldable: never the default.
        let json = """
        {"devices":{
          "com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"udid":"DUO","name":"iPhone Duo","state":"Shutdown","isAvailable":true}],
          "com.apple.CoreSimulator.SimRuntime.iOS-27-0":[
            {"udid":"17","name":"iPhone 17","state":"Shutdown","isAvailable":true},
            {"udid":"17e","name":"iPhone 17e","state":"Shutdown","isAvailable":true},
            {"udid":"AIR","name":"iPhone Air","state":"Shutdown","isAvailable":true},
            {"udid":"18PM","name":"iPhone 18 Pro Max","state":"Shutdown","isAvailable":true},
            {"udid":"18P","name":"iPhone 18 Pro","state":"Shutdown","isAvailable":true}]
        }}
        """
        let devices = try XcodeParsing.parseDevices(Data(json.utf8))
        XCTAssertEqual(devices.first?.udid, "DUO")
        XCTAssertEqual(XcodeParsing.defaultiPhones(devices).map(\.udid), ["18P", "18PM", "17", "17e", "AIR"])
        XCTAssertEqual(XcodeParsing.pickDevice(devices, query: nil)?.udid, "18P")
        XCTAssertEqual(XcodeParsing.defaultiPhones(devices.filter { $0.udid == "DUO" }), [], "asking for the Duo by name still works; it's only never the default")
    }

    func testParseIssues() {
        let log = """
        CompileSwift normal arm64 /src/App/ContentView.swift
        /src/App/ContentView.swift:12:9: error: cannot find 'foo' in scope
        /src/App/ContentView.swift:12:9: error: cannot find 'foo' in scope
        /src/App/Model.swift:3:5: warning: variable 'x' was never used
        ld: error: undefined symbol: _bar
        xcodebuild: error: Unable to find a destination matching the provided destination specifier
        ** BUILD FAILED **
        """
        let errors = XcodeParsing.parseIssues(log)
        XCTAssertEqual(errors.count, 3)
        XCTAssertEqual(errors[0].location, "/src/App/ContentView.swift:12:9")
        XCTAssertEqual(errors[0].message, "cannot find 'foo' in scope")
        XCTAssertEqual(errors[2].message, "Unable to find a destination matching the provided destination specifier")
        XCTAssertEqual(XcodeParsing.parseIssues(log, includeWarnings: true).filter { $0.severity == "warning" }.count, 1)
    }

    func testSchemesAndProduct() {
        XCTAssertEqual(XcodeParsing.parseSchemes(Data(#"{"project":{"name":"App","schemes":["App","AppTests"]}}"#.utf8)), ["App", "AppTests"])
        XCTAssertEqual(XcodeParsing.parseSchemes(Data(#"{"workspace":{"name":"W","schemes":["W"]}}"#.utf8)), ["W"])

        let settings = """
        [{"target":"AppKitLib","buildSettings":{"WRAPPER_EXTENSION":"framework","TARGET_BUILD_DIR":"/d","WRAPPER_NAME":"Lib.framework"}},
         {"target":"App","buildSettings":{"WRAPPER_EXTENSION":"app","TARGET_BUILD_DIR":"/dd/Debug-iphonesimulator","WRAPPER_NAME":"App.app","PRODUCT_BUNDLE_IDENTIFIER":"com.x.app"}}]
        """
        let product = XcodeParsing.parseAppProduct(Data(settings.utf8))
        XCTAssertEqual(product?.appPath, "/dd/Debug-iphonesimulator/App.app")
        XCTAssertEqual(product?.bundleIdentifier, "com.x.app")
    }

    func testAccessibilitySummary() {
        let json = """
        [{"type":"Application","AXLabel":"Settings","frame":{"x":0,"y":0,"width":402,"height":874},
          "children":[{"type":"Button","AXLabel":"General","AXUniqueId":"com.apple.settings.general","frame":{"x":16,"y":300.5,"width":370,"height":52}},
                      {"type":"Switch","AXLabel":"Airplane Mode","AXValue":"0","enabled":false,"frame":{"x":16,"y":200,"width":370,"height":52}}]}]
        """
        let text = XcodeParsing.summarizeAccessibility(Data(json.utf8))
        XCTAssertEqual(text, """
        Application "Settings" (0,0 402x874)
          Button "General" id=com.apple.settings.general (16,300 370x52)
          Switch "Airplane Mode" value="0" (16,200 370x52) disabled
        """)
        let size = XcodeParsing.screenPointSize(fromAccessibility: Data(json.utf8))
        XCTAssertEqual(size?.width, 402)
        XCTAssertEqual(size?.height, 874)
    }
}

final class ConfigTests: XCTestCase {
    func testResolveRepo() throws {
        let config = MiniRunConfig()
        XCTAssertEqual(try config.resolveRepo("me/app").url, "https://github.com/me/app.git")
        XCTAssertEqual(try config.resolveRepo("me/app").slug, "me/app")
        XCTAssertEqual(try config.resolveRepo("https://github.com/me/app.git").slug, "me/app")
        XCTAssertEqual(try config.resolveRepo("git@github.com:me/app.git").slug, "me/app")
        XCTAssertThrowsError(try config.resolveRepo("../etc"))
        XCTAssertThrowsError(try config.resolveRepo("a/../b"))
    }

    func testDecodesPartialConfig() throws {
        let config = try JSONDecoder().decode(MiniRunConfig.self, from: Data(#"{"relayURL":"wss://x/agent"}"#.utf8))
        XCTAssertEqual(config.relayURL, "wss://x/agent")
        XCTAssertFalse(config.allowShell)
        XCTAssertTrue(config.preventSleep)
        XCTAssertEqual(config.idleShutdownMinutes, 30)
        XCTAssertEqual(config.maxBootedSimulators, 4)
        XCTAssertEqual(config.workspaceCleanupDays, 3)
        XCTAssertEqual(config.minFreeDiskGB, 30)
    }
}

final class ShellAndJobTests: XCTestCase {
    func testAQuickCommandsOutputIsNeverMissed() async throws {
        // Many at once: the first read then often comes well after the exit.
        let missed = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<200 { group.addTask { try await Shell.run("/bin/echo", ["hello"]).stdout != "hello\n" } }
            return try await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        XCTAssertEqual(missed, 0)
    }

    func testLongOutputArrivesWhole() async throws {
        for _ in 0..<20 {
            let result = try await Shell.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' x; echo; echo end >&2"])
            XCTAssertEqual(result.stdout.utf8.count, 300_001)
            XCTAssertEqual(result.stderr, "end\n")
        }
    }

    #if canImport(Darwin)
    // On Linux, Foundation itself doesn't say a program ended while its children run.
    func testAChildHoldingThePipeDoesNotHoldTheResult() async throws {
        let started = Date()
        let result = try await Shell.run("/bin/sh", ["-c", "sleep 20 & echo out"])
        XCTAssertEqual(result.stdout, "out\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
    #endif

    func testShellCapturesOutput() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        XCTAssertEqual(result.exitCode, 3)
        XCTAssertEqual(result.stdout, "out\n")
        XCTAssertEqual(result.stderr, "err\n")
        XCTAssertFalse(result.succeeded)
    }

    func testShellTimeout() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "exec sleep 10"], timeout: 0.5)
        XCTAssertTrue(result.timedOut)
        // SIGTERM, then SIGKILL 5s later if needed (corelibs Foundation on Linux can need the latter).
        XCTAssertLessThan(result.duration, 8)
    }

    func testShellStdin() async throws {
        let result = try await Shell.run("/bin/cat", [], stdin: Data("hello".utf8))
        XCTAssertEqual(result.stdout, "hello")
    }

    func testJobWaitsAndTimesOut() async throws {
        let jobs = JobStore()
        let quick = await jobs.start(title: "quick", logPath: nil) { .text("done") }
        let quickReport = await jobs.report(quick, waited: 5)
        XCTAssertTrue(quickReport.content.description.contains("done"))
        XCTAssertFalse(quickReport.isError)

        let slow = await jobs.start(title: "slow", logPath: nil) {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return .error("boom")
        }
        let started = Date()
        let pending = await jobs.report(slow, waited: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(pending.content.description.contains("still running"))
        let final = await jobs.report(slow, waited: 5)
        XCTAssertTrue(final.isError)
        XCTAssertTrue(final.content.description.contains("boom"))
    }

    func testJobTravelsBesideTheResult() async throws {
        let jobs = JobStore()
        let id = await jobs.start(title: "slow", logPath: nil) {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .text("never")
        }
        let running = RelayProtocol.result(id: "1", result: await jobs.report(id, waited: 0))
        XCTAssertEqual(running["job"]?["id"]?.stringValue, id)
        XCTAssertEqual(running["job"]?["title"]?.stringValue, "slow")
        XCTAssertEqual(running["job"]?["status"]?.stringValue, "running")
        let startedAt = try XCTUnwrap(running["job"]?["startedAt"]?.stringValue)
        XCTAssertNotNil(ISO8601DateFormatter().date(from: startedAt))
        XCTAssertNil(running["job"]?["finishedAt"])
        XCTAssertNil(running["result"]?["job"], "clients never see it")

        try await jobs.cancel(id)
        let cancelled = RelayProtocol.result(id: "2", result: await jobs.report(id, waited: 0))
        XCTAssertEqual(cancelled["job"]?["status"]?.stringValue, "cancelled")
        XCTAssertNotNil(cancelled["job"]?["finishedAt"]?.stringValue)
        XCTAssertEqual(cancelled["result"]?["isError"], true)

        let failing = await jobs.start(title: "tests", logPath: nil) { .error("boom") }
        let failed = RelayProtocol.result(id: "3", result: await jobs.report(failing, waited: 5))
        XCTAssertEqual(failed["job"]?["status"]?.stringValue, "failed")

        let unknown = RelayProtocol.result(id: "4", result: await jobs.report("job_none", waited: 0))
        XCTAssertNil(unknown["job"])
    }

    func testShellStopsAProgramThatGoesQuiet() async throws {
        // Talks, then hangs: the stall timeout stops it long before the overall timeout.
        let result = try await Shell.run("/bin/sh", ["-c", "echo started; exec sleep 30"], timeout: 60, stallTimeout: 1)
        XCTAssertTrue(result.stalled)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.stdout, "started\n")
        XCTAssertLessThan(result.duration, 10)
    }

    func testShellKeepsAProgramThatKeepsTalking() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "for i in 1 2 3 4; do echo $i; sleep 0.5; done"], timeout: 30, stallTimeout: 1.5)
        XCTAssertFalse(result.stalled)
        XCTAssertTrue(result.succeeded)
    }

    func testCancellingAJobStopsItsCommand() async throws {
        let jobs = JobStore()
        let id = await jobs.start(title: "hang", logPath: nil) {
            let result = try await Shell.run("/bin/sh", ["-c", "exec sleep 30"], timeout: 60)
            return .text("exit \(result.exitCode)")
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let job = try await jobs.cancel(id)
        XCTAssertEqual(job.status, .cancelled)
        let report = await jobs.report(id, waited: 1)
        XCTAssertTrue(report.isError)
        XCTAssertTrue(report.content.description.contains("Cancelled"))
        // Cancelling twice says it's already done.
        do {
            try await jobs.cancel(id)
            XCTFail("expected an error")
        } catch {}
    }

    func testJobsOutliveARestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-jobs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("jobs.json")

        let first = JobStore(recordURL: url)
        let done = await first.start(title: "quick", logPath: nil) { .text("all good") }
        _ = await first.report(done, waited: 5)
        let hung = await first.start(title: "hung tests", logPath: "/tmp/test.log") {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .text("never")
        }

        // A new run of minirun reads what the old one left.
        let second = JobStore(recordURL: url)
        let finished = await second.report(done, waited: 0)
        XCTAssertFalse(finished.isError)
        XCTAssertTrue(finished.content.description.contains("all good"))
        let cutOff = await second.report(hung, waited: 0)
        XCTAssertTrue(cutOff.isError)
        XCTAssertTrue(cutOff.content.description.contains("restarted"))
        XCTAssertTrue(cutOff.content.description.contains("/tmp/test.log"))
        let status = await second.job(hung)?.status
        XCTAssertEqual(status, .failed)
        _ = try? await first.cancel(hung)
    }

    func testChildProcessNames() {
        XCTAssertEqual(ChildProcessLedger.names(executable: "/usr/bin/xcrun", arguments: ["xcodebuild", "test"]), ["xcrun", "xcodebuild"])
        XCTAssertEqual(ChildProcessLedger.names(executable: "/usr/bin/env", arguments: ["xcodegen", "generate"]), ["env", "xcodegen"])
        XCTAssertEqual(ChildProcessLedger.names(executable: "/bin/zsh", arguments: ["-lc", "swift test"]), ["zsh"])
        XCTAssertEqual(ChildProcessLedger.names(executable: "/usr/bin/xcrun", arguments: ["swift", "test", "--package-path", "/x"]), ["xcrun", "swift", "swift-test"])
    }

    func testReapOrphansLeavesOtherProcessesAlone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-procs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("processes.json")
        // This test process: alive, but not orphaned and not named like that, so it must survive.
        let me = ProcessInfo.processInfo.processIdentifier
        let entries = [ChildProcessLedger.Entry(pid: me, names: ["xcodebuild"], startedAt: Date())]
        try JSONEncoder().encode(entries).write(to: url)
        XCTAssertEqual(ChildProcessLedger.reapOrphans(at: url), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the ledger is cleared once read")
    }

    func testJobWaitStaysUnderClientTimeout() {
        XCTAssertEqual(JobStore.waitSeconds(nil), 45)
        XCTAssertEqual(JobStore.waitSeconds(600), JobStore.maxWait)
        XCTAssertEqual(JobStore.waitSeconds(-1), 0)
        XCTAssertLessThan(JobStore.maxWait, 60, "Claude's MCP client gives up on a call after 60 seconds")
    }
}

final class SwiftTestReportTests: XCTestCase {
    func testXCTestFailures() {
        let out = """
        Building for debugging...
        /src/Packages/Core/Tests/CoreTests/ParserTests.swift:14: error: -[CoreTests.ParserTests testEmpty] : XCTAssertEqual failed: ("1") is not equal to ("0")
        Test Suite 'ParserTests' failed at 2026-10-31 10:00:00.000.
        \t Executed 3 tests, with 1 failure (0 unexpected) in 0.010 (0.011) seconds
        Test Suite 'All tests' failed at 2026-10-31 10:00:00.000.
        \t Executed 5 tests, with 1 failure (0 unexpected) in 0.020 (0.021) seconds
        """
        let summary = SwiftTestReport.summarize(ShellResult(exitCode: 1, stdout: out), stallTimeout: 300, timeout: 1200)
        XCTAssertTrue(summary.hasPrefix("Executed 5 tests, with 1 failure"), summary)
        XCTAssertTrue(summary.contains("✗ /src/Packages/Core/Tests/CoreTests/ParserTests.swift:14 error: -[CoreTests.ParserTests testEmpty]"), summary)
    }

    func testSwiftTestingFailures() {
        let out = """
        ✘ Test parsesEmpty() recorded an issue at ParserTests.swift:9:5: Expectation failed: (count → 1) == 0
        ✘ Test parsesEmpty() failed after 0.001 seconds with 1 issue.
        ✘ Test run with 4 tests failed after 0.002 seconds with 1 issue.
        """
        let summary = SwiftTestReport.summarize(ShellResult(exitCode: 1, stdout: out), stallTimeout: 300, timeout: 1200)
        XCTAssertTrue(summary.contains("Test run with 4 tests failed"), summary)
        XCTAssertTrue(summary.contains("✗ Test parsesEmpty() recorded an issue at ParserTests.swift:9:5"), summary)
    }

    func testCompileErrorsAndStalls() {
        let compile = SwiftTestReport.summarize(
            ShellResult(exitCode: 1, stdout: "/src/Sources/Core/Parser.swift:3:9: error: cannot find 'foo' in scope"), stallTimeout: 300, timeout: 1200
        )
        XCTAssertTrue(compile.contains("✗ /src/Sources/Core/Parser.swift:3:9 error: cannot find 'foo' in scope"), compile)

        let stalled = SwiftTestReport.summarize(ShellResult(exitCode: 15, stdout: "Fetching https://github.com/x/y", stalled: true), stallTimeout: 300, timeout: 1200)
        XCTAssertTrue(stalled.contains("printed nothing for 5 min"), stalled)
        XCTAssertTrue(stalled.contains("Fetching https://github.com/x/y"), stalled)
    }
}

final class SimulatorPickerTests: XCTestCase {
    typealias Device = XcodeParsing.SimDevice
    let now = Date(timeIntervalSince1970: 1_000_000)
    let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
    let proType = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"

    func device(_ udid: String, _ name: String, booted: Bool = false) -> Device {
        Device(udid: udid, name: name, state: booted ? "Booted" : "Shutdown", runtime: runtime, isAvailable: true, deviceType: proType)
    }

    func claim(_ label: String?, minutesAgo: Double = 1) -> SimulatorClaim {
        SimulatorClaim(label: label, updatedAt: now.addingTimeInterval(-minutesAgo * 60))
    }

    func testFreshSkipsTheDuo() {
        let duo = Device(udid: "DUO", name: "iPhone Duo", state: "Shutdown", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-1", isAvailable: true)
        let devices = [duo, device("17", "iPhone 17"), device("18P", "iPhone 18 Pro")]
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: nil, label: "you/app@x", devices: devices, claims: [:], preferredName: nil)), "18P")
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: "iPhone Duo", label: "you/app@x", devices: devices, claims: [:], preferredName: nil)), "DUO", "still there by name")
    }

    func udid(_ choice: SimulatorPicker.Choice) -> String? {
        if case .use(let device, _) = choice { return device.udid }
        return nil
    }

    func message(_ choice: SimulatorPicker.Choice) -> String {
        if case .failure(let text) = choice { return text }
        if case .full(let text) = choice { return text }
        return ""
    }

    func testPlainToolsNeverGuessBetweenBootedSimulators() {
        let devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17", booted: true), device("C", "iPhone 17 Pro Max")]
        let claims = ["A": claim("you/app@feature-a"), "B": claim("you/other")]

        let ambiguous = SimulatorPicker.target(query: nil, workspace: nil, devices: devices, claims: claims, preferredName: nil, now: now)
        XCTAssertTrue(message(ambiguous).contains("2 simulators are booted"))
        XCTAssertTrue(message(ambiguous).contains("- A  iPhone 17 Pro (iOS 26.0) — reserved for you/app@feature-a, used 1 min ago"))
        XCTAssertTrue(message(ambiguous).contains("boot_simulator"))

        XCTAssertEqual(udid(SimulatorPicker.target(query: "B", workspace: nil, devices: devices, claims: claims, preferredName: nil)), "B", "UDID wins")
        XCTAssertEqual(udid(SimulatorPicker.target(query: "iphone 17", workspace: nil, devices: devices, claims: claims, preferredName: nil)), "B", "unique name")
        XCTAssertEqual(udid(SimulatorPicker.target(query: "iPhone 17 Pro Max", workspace: nil, devices: devices, claims: claims, preferredName: nil)), "C", "boots by name")
        XCTAssertTrue(message(SimulatorPicker.target(query: "Pixel", workspace: nil, devices: devices, claims: claims, preferredName: nil)).contains("No available simulator matches"))

        let one = [device("A", "iPhone 17 Pro", booted: true), device("C", "iPhone 17 Pro Max")]
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: nil, devices: one, claims: [:], preferredName: nil)), "A", "the only booted one")
        let none = [device("A", "iPhone 17 Pro"), device("C", "iPhone 17 Pro Max")]
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: nil, devices: none, claims: [:], preferredName: "iPhone 17 Pro Max")), "C", "boots the default")
    }

    func testBuildsFindTheirOwnSimulator() {
        let devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17 Pro"), device("C", "iPhone 17", booted: true)]
        let claims = ["A": claim("you/app@feature-a"), "C": claim("you/app@feature-c")]

        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: "you/app@feature-c", devices: devices, claims: claims, preferredName: nil)), "C")

        // Another branch of the same app gets a separate simulator instead of taking one.
        let other = SimulatorPicker.target(query: nil, workspace: "you/app@feature-b", devices: devices, claims: claims, preferredName: "iPhone 17 Pro")
        guard case .use(let fresh, let note) = other else { return XCTFail("expected a fresh simulator, got \(other)") }
        XCTAssertEqual(fresh.udid, "B")
        XCTAssertNotNil(note)

        // An unreserved booted simulator is adopted.
        let adopted = SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: ["A": claim("you/app@feature-a")], preferredName: nil)
        XCTAssertEqual(udid(adopted), "C")

        // Naming a simulator reserved for other work is refused unless it's by UDID.
        let named = SimulatorPicker.target(query: "iPhone 17", workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil)
        XCTAssertTrue(message(named).contains("reserved for you/app@feature-c"))
        XCTAssertEqual(udid(SimulatorPicker.target(query: "C", workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil)), "C")

        // Too many running, all used just now: full, so the build waits.
        let busy = SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil, maxBooted: 2, now: now)
        guard case .full = busy else { return XCTFail("expected full, got \(busy)") }
        XCTAssertTrue(message(busy).contains("already running"))
    }

    func testASpareSimulatorForAnotherShard() {
        let first = device("A", "iPhone 17 Pro", booted: true)
        let other = Device(udid: "MAX", name: "iPhone 17 Pro Max", state: "Booted", runtime: runtime, isAvailable: true, deviceType: "max")
        let newer = Device(udid: "NEW", name: "iPhone 17 Pro", state: "Booted", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", isAvailable: true, deviceType: proType)
        func spare(_ more: [Device], _ claims: [String: SimulatorClaim] = [:], max: Int = 5, busy: Set<String> = [], anyModel: Bool = true) -> SimulatorPicker.Choice? {
            SimulatorPicker.spare(like: first, label: "w shard 2", anyModel: anyModel, devices: [first] + more, claims: claims, maxBooted: max, busy: busy)
        }
        let copy = device("B", "iPhone 17 Pro (minirun 2)", booted: true), off = device("C", "iPhone 17 Pro (minirun 3)")

        XCTAssertEqual(spare([other, newer, copy, off]).flatMap(udid), "B", "one that's free, of the same model and iOS")
        XCTAssertEqual(spare([other, copy, off], busy: ["B"]).flatMap(udid), "C", "room to start one")
        // However long it's been idle, one reserved for other work isn't taken.
        XCTAssertEqual(spare([copy, off], ["B": claim("you/other@ci/main", minutesAgo: 600)]).flatMap(udid), "C")
        XCTAssertNil(spare([copy, off], ["B": claim("you/other@ci/main", minutesAgo: 600)], max: 2))
        XCTAssertEqual(spare([copy], ["B": claim("w shard 2")], max: 2).flatMap(udid), "B", "its own")
        // A new one when all of them run.
        guard case .create(let name, let like, _) = spare([copy], busy: ["B"]) else { return XCTFail("expected a new simulator") }
        XCTAssertEqual(name, "iPhone 17 Pro (minirun 3)")
        XCTAssertEqual(like.udid, "A")
        // Another model only when it's that or nothing, and never another iOS version.
        XCTAssertEqual(spare([other, newer], max: 3).flatMap(udid), "MAX")
        XCTAssertNil(spare([other, newer], max: 3, anyModel: false))
        XCTAssertNil(spare([newer], max: 2))
    }

    func testBuildsTakeAnyFreeSimulator() {
        let devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17 Pro", booted: true), device("C", "iPhone 17 Pro", booted: true)]
        let claims = ["A": claim(nil, minutesAgo: 9), "B": claim(nil, minutesAgo: 2), "C": claim("you/app@c")]
        // Several unreserved: the most recently used one, not an "ambiguous" failure.
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil, now: now)), "B")
        // A busy one (say, a live view) is left alone.
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil, busy: ["B"], now: now)), "A")
    }

    func testFullBuildsReclaimIdleReservations() {
        let devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17 Pro", booted: true), device("C", "iPhone 17 Pro", booted: true), device("D", "iPhone 17 Pro")]
        // The logs that led here: every simulator reserved, none running anything.
        let claims = ["A": claim("you/app@step-1", minutesAgo: 20), "B": claim("you/app@ci/step-2", minutesAgo: 2), "C": claim("you/app@main", minutesAgo: 11)]

        // CI's reservation goes first, once it's a minute old.
        let ci = SimulatorPicker.target(query: nil, workspace: "you/app@ci/step-3", devices: devices, claims: claims, preferredName: nil, maxBooted: 3, now: now)
        guard case .use(let taken, let note) = ci else { return XCTFail("expected a reclaimed simulator, got \(ci)") }
        XCTAssertEqual(taken.udid, "B")
        XCTAssertTrue(note?.contains("reserved for you/app@ci/step-2") ?? false)

        // Then the longest unused session reservation.
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil, maxBooted: 3, busy: ["B"], now: now)), "A")

        // Busy ones and ones used within the grace period are never taken.
        let recent = ["A": claim("you/app@step-1", minutesAgo: 4), "B": claim("you/app@ci/step-2", minutesAgo: 0.5), "C": claim("you/app@main", minutesAgo: 30)]
        let full = SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: recent, preferredName: nil, maxBooted: 3, busy: ["C"], now: now)
        guard case .full(let text) = full else { return XCTFail("expected full, got \(full)") }
        XCTAssertTrue(text.contains("reserved for you/app@main, busy"))

        // With room to boot, a fresh one beats taking someone's.
        XCTAssertEqual(udid(SimulatorPicker.target(query: nil, workspace: "you/app@x", devices: devices, claims: claims, preferredName: nil, maxBooted: 4, now: now)), "D")
    }

    func testCIWorkspaces() {
        XCTAssertTrue(SimulatorClaim.isCI("you/app@ci/main"))
        XCTAssertFalse(SimulatorClaim.isCI("you/app@main"))
        XCTAssertFalse(SimulatorClaim.isCI(nil))
        XCTAssertEqual(WorkspaceNaming.label(slug: "you/app", ref: CIRun.defaultRef(["GITHUB_HEAD_REF": "step/1"])), "you/app@ci/step/1")
    }

    func testBootGivesEachSessionItsOwnSimulator() {
        var devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17")]
        let claims = ["A": claim("you/app@a")]

        XCTAssertEqual(udid(SimulatorPicker.fresh(query: nil, label: "you/app@a", devices: devices, claims: claims, preferredName: nil)), "A", "same label, same simulator")
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: nil, label: "you/app@b", devices: devices, claims: claims, preferredName: "iPhone 17 Pro")), "B", "an idle iPhone")

        // Every iPhone 17 Pro is busy: make another.
        let copy = SimulatorPicker.fresh(query: "iPhone 17 Pro", label: "you/app@b", devices: devices, claims: claims, preferredName: nil)
        XCTAssertEqual(copy, .create(name: "iPhone 17 Pro (minirun 2)", like: devices[0]))

        // A copy that's idle is reused for that model, and numbering skips taken names.
        devices.append(device("P2", "iPhone 17 Pro (minirun 2)", booted: true))
        devices.append(device("P3", "iPhone 17 Pro (minirun 3)"))
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: "iPhone 17 Pro", label: nil, devices: devices, claims: claims, preferredName: nil)), "P3")
        devices[3] = device("P3", "iPhone 17 Pro (minirun 3)", booted: true)
        XCTAssertEqual(
            SimulatorPicker.fresh(query: "iPhone 17 Pro", label: nil, devices: devices, claims: claims, preferredName: nil),
            .create(name: "iPhone 17 Pro (minirun 4)", like: devices[0])
        )
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: "A", label: nil, devices: devices, claims: claims, preferredName: nil)), "A", "UDID wins")
    }

    func testTemplateForCopies() {
        let like = device("A", "iPhone 17 Pro", booted: true)
        let template = device("T", "iPhone 17 Pro (minirun template)")
        let otherRuntime = Device(udid: "R", name: "iPhone 17 Pro (minirun template)", state: "Shutdown", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", isAvailable: true, deviceType: proType)
        let otherModel = Device(udid: "M", name: "iPhone 17 (minirun template)", state: "Shutdown", runtime: runtime, isAvailable: true, deviceType: "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
        XCTAssertTrue(SimulatorPicker.isTemplate(template))
        XCTAssertFalse(SimulatorPicker.isTemplate(device("P2", "iPhone 17 Pro (minirun 2)")))
        XCTAssertEqual(SimulatorPicker.template(for: like, in: [like, otherRuntime, otherModel, template])?.udid, "T")
        XCTAssertNil(SimulatorPicker.template(for: like, in: [like, otherRuntime, otherModel]), "same model and runtime only")
        XCTAssertNil(SimulatorPicker.template(for: like, in: [device("T", "iPhone 17 Pro (minirun template)", booted: true)]), "a booted template can't be cloned")
        XCTAssertNil(SimulatorPicker.template(for: like, in: [device("B", "iPhone 17 Pro")]), "plain simulators aren't templates")
    }

    func testBootRespectsTheLimit() {
        let devices = [device("A", "iPhone 17 Pro", booted: true), device("B", "iPhone 17 Pro", booted: true), device("C", "iPhone 17 Pro")]
        let claims = ["A": claim("you/app@a"), "B": claim("you/app@b")]
        let full = SimulatorPicker.fresh(query: nil, label: "you/app@c", devices: devices, claims: claims, preferredName: nil, maxBooted: 2, now: now)
        XCTAssertTrue(message(full).contains("2 simulators are already running"))
        XCTAssertTrue(message(full).contains("cancel_job"))
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: nil, label: "you/app@a", devices: devices, claims: claims, preferredName: nil, maxBooted: 2)), "A", "your own is still yours")
        XCTAssertEqual(udid(SimulatorPicker.fresh(query: nil, label: "you/app@c", devices: devices, claims: claims, preferredName: nil, maxBooted: 3)), "C")
    }

    func testIdleSimulatorsShutDownButOneStaysWarm() {
        let a = device("A", "iPhone 17 Pro", booted: true), b = device("B", "iPhone 17", booted: true), c = device("C", "iPhone 17 Pro Max", booted: true)
        let hour: TimeInterval = 3600

        // Both idle: the more recent one stays up, freed for other work.
        var claims = ["A": claim("you/app@a", minutesAgo: 90), "B": claim("you/app@b", minutesAgo: 70)]
        XCTAssertEqual(IdleSimulators.plan(booted: [a, b], claims: claims, busy: [], idleAfter: hour, now: now), [.unreserve("B"), .shutdown("A")])

        // A spare that's already free is left as it is.
        claims["B"] = claim(nil, minutesAgo: 70)
        XCTAssertEqual(IdleSimulators.plan(booted: [b], claims: claims, busy: [], idleAfter: hour, now: now), [])

        // Something else is still running, so every idle one goes.
        claims["C"] = claim("you/app@c", minutesAgo: 5)
        XCTAssertEqual(IdleSimulators.plan(booted: [a, b, c], claims: claims, busy: [], idleAfter: hour, now: now), [.shutdown("B"), .shutdown("A")])

        // A job or a viewer keeps a simulator up however long ago a tool touched it.
        XCTAssertEqual(IdleSimulators.plan(booted: [a, b], claims: claims, busy: ["A"], idleAfter: hour, now: now), [.shutdown("B")])

        // Simulators minirun never used are left alone, and so is everything when turned off.
        XCTAssertEqual(IdleSimulators.plan(booted: [a, c], claims: ["C": claim(nil, minutesAgo: 5)], busy: [], idleAfter: hour, now: now), [])
        XCTAssertEqual(IdleSimulators.plan(booted: [a, b], claims: claims, busy: [], idleAfter: 0, now: now), [])
    }

    func testBootsRunOnceAndReportFailures() async throws {
        let boots = SimulatorBoots()
        let log = EventLog()
        let first = await boots.start("A") {
            await log.add("boot A")
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let second = await boots.start("A") { await log.add("boot A again") }
        let booting = await boots.booting
        XCTAssertEqual(booting, ["A"])
        let joined = await boots.task("A")
        XCTAssertNotNil(joined)
        try await first.value
        try await second.value
        let events = await log.events
        XCTAssertEqual(events, ["boot A"], "a second start joins the running boot")
        var stillBooting = true
        for _ in 0..<50 {
            stillBooting = await boots.isBooting("A")
            if !stillBooting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(stillBooting, "a finished boot is no longer listed")

        let failing = await boots.start("B") { throw ToolError("no runtime") }
        do {
            try await failing.value
            XCTFail("expected the boot to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no runtime"))
        }
    }

    func testActivityCountsOverlappingWork() async {
        let activity = SimulatorActivity()
        await activity.begin("A")
        await activity.begin("A")
        await activity.end("A")
        var busy = await activity.busy
        XCTAssertEqual(busy, ["A"], "a viewer and a job overlap")
        await activity.end("A")
        await activity.end("A")
        busy = await activity.busy
        XCTAssertEqual(busy, [])
    }

    func testClaimStoreSavesUseTimesAndUnreserves() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-claims-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SimulatorClaimStore(url: url)
        await store.reserve("A", for: "you/app@a", now: now)
        await store.touch("A", now: now.addingTimeInterval(30))
        var reloaded = await SimulatorClaimStore(url: url).snapshot(booted: ["A"])
        XCTAssertEqual(reloaded["A"]?.updatedAt, now, "touches within a minute aren't written")
        await store.touch("A", now: now.addingTimeInterval(120))
        reloaded = await SimulatorClaimStore(url: url).snapshot(booted: ["A"])
        XCTAssertEqual(reloaded["A"]?.updatedAt, now.addingTimeInterval(120))

        await store.unreserve("A")
        reloaded = await SimulatorClaimStore(url: url).snapshot(booted: ["A"])
        XCTAssertNil(reloaded["A"]?.label)
        XCTAssertEqual(reloaded["A"]?.updatedAt, now.addingTimeInterval(120), "freeing it doesn't count as using it")
    }

    func testClaimStorePersistsAndPrunes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-claims-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SimulatorClaimStore(url: url)
        let none = await store.reserve("A", for: "you/app@a")
        XCTAssertNil(none)
        await store.noteApp("A", bundleID: "com.you.app")
        let previous = await store.reserve("A", for: "you/app@b")
        XCTAssertEqual(previous, "you/app@a")
        await store.reserve("B", for: "you/other")

        let reloaded = SimulatorClaimStore(url: url)
        let claims = await reloaded.snapshot(booted: ["A"])
        XCTAssertEqual(claims["A"]?.label, "you/app@b")
        XCTAssertNil(claims["A"]?.bundleID, "a new reservation starts clean")
        XCTAssertNil(claims["B"], "simulators that aren't booted lose their reservation")
    }
}

private actor EventLog {
    var events: [String] = []
    func add(_ event: String) { events.append(event) }

    /// Waits up to `seconds` for `event` to be logged; false if it never was.
    func waitFor(_ event: String, seconds: Double = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !events.contains(event) {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }
}

final class WorkspaceTests: XCTestCase {
    func testDirectoriesPerRef() {
        XCTAssertEqual(WorkspaceNaming.directory(slug: "you/app", ref: nil), "you/app")
        XCTAssertEqual(WorkspaceNaming.directory(slug: "you/app", ref: " "), "you/app")
        XCTAssertEqual(WorkspaceNaming.directory(slug: "you/app", ref: "feature-x_1.2"), "you/app@feature-x_1.2")
        let slashed = WorkspaceNaming.directory(slug: "you/app", ref: "feature/x")
        XCTAssertTrue(slashed.hasPrefix("you/app@feature-x-"))
        XCTAssertEqual(slashed.count, "you/app@feature-x-".count + 8)
        XCTAssertNotEqual(slashed, WorkspaceNaming.directory(slug: "you/app", ref: "feature-x"), "no collisions")
        XCTAssertFalse(WorkspaceNaming.directory(slug: "you/app", ref: "../../etc").contains("/.."))
        XCTAssertEqual(WorkspaceNaming.label(slug: "you/app", ref: "feature/x"), "you/app@feature/x")
        XCTAssertEqual(WorkspaceNaming.label(slug: "you/app", ref: nil), "you/app")
    }

    func testViewerURL() {
        var config = MiniRunConfig(relayURL: "wss://minirun.you.workers.dev/agent")
        XCTAssertEqual(config.viewerURL(device: "ABC-1"), "https://minirun.you.workers.dev/?device=ABC-1")
        XCTAssertEqual(config.viewerURL(device: nil), "https://minirun.you.workers.dev/")
        config.relayURL = "ws://127.0.0.1:8787/agent"
        XCTAssertEqual(config.viewerURL(device: nil), "http://127.0.0.1:8787/")
        config.relayURL = nil
        XCTAssertNil(config.viewerURL(device: "x"))
    }

    func testKeyedLockSerializesPerKey() async throws {
        let lock = KeyedLock()
        let log = EventLog()
        // "a" stays held until "other" has run, so if other keys waited this would time out
        // instead of depending on how quickly a busy CI runner schedules tasks.
        async let first: Void = lock.withLock("a") {
            await log.add("first start")
            _ = await log.waitFor("other")
            await log.add("first end")
        }
        let firstHoldsTheLock = await log.waitFor("first start")
        XCTAssertTrue(firstHoldsTheLock)
        async let second: Void = lock.withLock("a") { await log.add("second") }
        async let other: Void = lock.withLock("b") { await log.add("other") }
        _ = try await (first, second, other)
        let events = await log.events
        XCTAssertEqual(events.filter { $0 != "other" }, ["first start", "first end", "second"])
        XCTAssertLessThan(events.firstIndex(of: "other")!, events.firstIndex(of: "first end")!, "other keys don't wait")
    }
}

final class ControlSocketTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    var directory: String!

    override func setUp() {
        // Short: socket paths are limited to ~104 bytes, and macOS temp folders are long.
        directory = "/tmp/mr-" + UUID().uuidString.prefix(8)
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
    }

    func sample() -> ServeStatus {
        ServeStatus(
            version: "0.1.0", pid: 42, startedAt: now.addingTimeInterval(-7200),
            relay: .init(state: .connected, host: "minirun.you.workers.dev", since: now.addingTimeInterval(-600), viewerURL: "https://minirun.you.workers.dev/"),
            simulators: [
                .init(udid: "SIM-A", name: "iPhone 17 Pro", runtime: "iOS 26.0", reservedFor: "you/app@main", bundleID: "com.you.app",
                      lastUsed: now.addingTimeInterval(-120), busy: true, viewerURL: "https://minirun.you.workers.dev/?device=SIM-A"),
                .init(udid: "SIM-B", name: "iPhone 17 Pro (minirun 2)", runtime: "iOS 26.0", booting: true, reservedFor: "you/app@feature"),
            ],
            jobs: [
                .init(id: "job_2", title: "build_and_run you/app@feature", status: "running", startedAt: now.addingTimeInterval(-30)),
                .init(id: "job_1", title: "run_tests you/app@main", status: "failed", startedAt: now.addingTimeInterval(-400), finishedAt: now.addingTimeInterval(-300)),
            ]
        )
    }

    func testStatusRoundTripsOverTheSocket() async throws {
        let path = directory + "/control.sock"
        let status = sample()
        let commands = FakeControlCommands(status: status)
        let server = ControlServer(path: path) { line in
            await ControlProtocol.respond(to: line, commands: commands)
        }
        try server.start()
        defer { server.stop() }

        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, "only this user may ask")

        let line = try await Task.detached {
            try ControlSocket.request(path, ControlProtocol.encode(ControlProtocol.Request(command: "status")))
        }.value
        let response = try ControlProtocol.decode(ControlProtocol.Response.self, from: line)
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.status, status)

        let unknown = try await Task.detached { try ControlSocket.request(path, #"{"command":"dance"}"#) }.value
        XCTAssertEqual(try ControlProtocol.decode(ControlProtocol.Response.self, from: unknown).error, "Unknown command dance.")
        let garbage = try await Task.detached { try ControlSocket.request(path, "hello") }.value
        XCTAssertFalse(try ControlProtocol.decode(ControlProtocol.Response.self, from: garbage).ok)
    }

    func testOneServerPerPathAndLeftoverSocketsAreReplaced() async throws {
        let path = directory + "/control.sock"
        // A regular file where the socket goes, as if a crashed daemon left something behind.
        FileManager.default.createFile(atPath: path, contents: Data())
        let first = ControlServer(path: path) { _ in "first" }
        try first.start()

        let second = ControlServer(path: path) { _ in "second" }
        XCTAssertThrowsError(try second.start(), "a running server keeps its socket")
        let answer = try await Task.detached { try ControlSocket.request(path, "hi") }.value
        XCTAssertEqual(answer, "first")

        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "stop removes the socket")
        XCTAssertThrowsError(try ControlSocket.request(path, "hi"))
        try second.start()
        defer { second.stop() }
        let after = try await Task.detached { try ControlSocket.request(path, "hi") }.value
        XCTAssertEqual(after, "second")
    }

    func testConcurrentRequests() async throws {
        let path = directory + "/control.sock"
        let server = ControlServer(path: path) { line in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return "echo " + line
        }
        try server.start()
        defer { server.stop() }
        let answers = try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<8 { group.addTask { try ControlSocket.request(path, "\(i)") } }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        XCTAssertEqual(Set(answers), Set((0..<8).map { "echo \($0)" }))
    }

    func testSocketPathLimit() {
        XCTAssertThrowsError(try ControlServer(path: "/tmp/" + String(repeating: "x", count: 200)) { _ in "" }.start())
    }

    func testSummary() {
        XCTAssertEqual(sample().summary(now: now), """
        minirun 0.1.0 serving (pid 42, up 2h 0m)
        Relay: connected to minirun.you.workers.dev for 10m
        Live view: https://minirun.you.workers.dev/

        Simulators:
          iPhone 17 Pro (iOS 26.0) SIM-A — reserved for you/app@main, busy, last app com.you.app, used 2 min ago
          iPhone 17 Pro (minirun 2) (iOS 26.0) SIM-B — booting, reserved for you/app@feature

        Jobs (1 running):
          job_2 build_and_run you/app@feature: running for 30s
          job_1 run_tests you/app@main: failed in 1m
        """)

        var down = sample()
        down.relay = .init(state: .disconnected, host: "minirun.you.workers.dev", since: now.addingTimeInterval(-45), problem: "The relay rejected the agent token.")
        down.simulators = []
        down.jobs = []
        XCTAssertEqual(down.summary(now: now), """
        minirun 0.1.0 serving (pid 42, up 2h 0m)
        Relay: disconnected from minirun.you.workers.dev for 45s
          The relay rejected the agent token.

        Simulators: none booted

        Jobs: none yet
        """)
    }
}
