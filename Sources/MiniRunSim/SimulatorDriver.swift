import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import FBControlCore
import FBSimulatorControl
import OSLog

/// In-process simulator control built on FBSimulatorControl, using AXe's vendored helpers for
/// HID input, accessibility and orientation handling (see AXe/LICENSE-AXe).
@MainActor
public final class SimulatorDriver {
    public static let shared = SimulatorDriver()

    public enum Button: String, CaseIterable, Sendable {
        case home, lock, siri
        case sideButton = "side-button"
        case applePay = "apple-pay"

        var hid: FBSimulatorHIDButton {
            switch self {
            case .applePay: return FBSimulatorHIDButton(rawValue: 1)!
            case .home: return FBSimulatorHIDButton(rawValue: 2)!
            case .lock: return FBSimulatorHIDButton(rawValue: 3)!
            case .sideButton: return FBSimulatorHIDButton(rawValue: 4)!
            case .siri: return FBSimulatorHIDButton(rawValue: 5)!
            }
        }
    }

    public enum ElementQuery: Sendable {
        case id(String)
        case label(String)
        case value(String)

        var axe: AccessibilityQuery {
            switch self {
            case .id(let value): return .id(value)
            case .label(let value): return .label(value)
            case .value(let value): return .value(value)
            }
        }
    }

    public struct DriverError: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public enum TouchPhase: String, Sendable {
        case down, move, up
    }

    private let logger = AxeLogger()
    /// Live touch timings, at debug level. To watch them:
    /// `log stream --level debug --predicate 'subsystem == "dev.minirun" AND category == "touch"'`
    private static let touchLog = Logger(subsystem: "dev.minirun", category: "touch")
    private var didSetup = false
    private var simulatorSet: FBSimulatorSet?

    /// How UI points map to the HID's portrait space, per simulator. Working it out reads the
    /// whole accessibility tree (most of a second), so it's kept until the orientation changes,
    /// an app launches (`forgetCoordinateMapping`), or `mappingLifetime` passes. The lifetime is
    /// long because each refresh stalls the touch that triggers it.
    private var mappings: [String: (mapping: CoordinateMapping, orientation: SimulatorOrientation?, at: Date)] = [:]
    private static let mappingLifetime: TimeInterval = 600
    /// Without the orientation probe there's nothing to notice a rotation by, so recheck sooner.
    private static let unprobedMappingLifetime: TimeInterval = 2
    /// Where each simulator's live touch is held down, in HID points, so it can be released.
    private var heldTouches: [String: (x: Double, y: Double)] = [:]
    /// Live touches come many times a second during a drag, so they reuse the simulator lookup
    /// (`liveTargetTrust`) and the orientation probe (`orientationTrust`) from recent events
    /// instead of paying for them on each one. A rotation still takes effect within a second, and
    /// a failed touch drops both so the next one looks again.
    private var liveTargets: [String: (simulator: FBSimulator, at: ContinuousClock.Instant)] = [:]
    private var orientations: [String: (orientation: SimulatorOrientation?, at: ContinuousClock.Instant)] = [:]
    private static let liveTargetTrust: Duration = .seconds(3)
    private static let orientationTrust: Duration = .seconds(1)

    private init() {}

    // MARK: Setup

    /// Loads CoreSimulator / SimulatorKit from the selected Xcode. Safe to call repeatedly.
    public func prepare() async throws {
        guard !didSetup else { return }
        try await performGlobalSetup(logger: logger)
        didSetup = true
    }

    private func simulator(_ udid: String) async throws -> FBSimulator {
        try await prepare()
        if simulatorSet == nil {
            simulatorSet = try await getSimulatorSet(deviceSetPath: nil, logger: logger, reporter: EmptyEventReporter.shared)
        }
        var found = simulatorSet?.allSimulators.first(where: { $0.udid == udid })
        if found == nil {
            // A simulator created after we started: refresh the set once.
            simulatorSet = try await getSimulatorSet(deviceSetPath: nil, logger: logger, reporter: EmptyEventReporter.shared)
            found = simulatorSet?.allSimulators.first(where: { $0.udid == udid })
        }
        guard let simulator = found else {
            throw DriverError(message: "No simulator with UDID \(udid).")
        }
        guard simulator.state == .booted else {
            throw DriverError(message: "Simulator \(simulator.name) (\(udid)) is not booted. Call boot_simulator first.")
        }
        return simulator
    }

    /// Whether the simulator is booted, from FBSimulatorControl's in-process state (no simctl).
    public func isBooted(udid: String) async -> Bool {
        (try? await simulator(udid)) != nil
    }

    // MARK: Screen

    /// Captures the screen as JPEG. The image is resized to `targetWidth` pixels if given,
    /// otherwise by `scale` relative to native pixels.
    public func screenshotJPEG(udid: String, targetWidth: Int? = nil, scale: Double = 1.0, quality: Int = 75) async throws -> (data: Data, width: Int, height: Int) {
        let png = try await screenshotPNG(udid: udid)
        return try Self.encodeJPEG(png, targetWidth: targetWidth, scale: scale, quality: quality)
    }

    /// An H.264 encoder fed straight from the simulator's display. `bitrate` gets the encoded size.
    public func screenEncoder(udid: String, scale: Double, fps: Int, bitrate: @escaping @Sendable (_ width: Int, _ height: Int) -> Int) async throws -> ScreenEncoder {
        ScreenEncoder(capture: try await screenCapture(udid: udid), scale: scale, fps: fps, bitrate: bitrate)
    }

    /// The simulator's screen as it changes, for the H.264 encoder and WebRTC. Close it when done.
    public func screenCapture(udid: String) async throws -> SimulatorScreenCapture {
        let target = try await simulator(udid)
        if let displays = MainDisplays.load(target) { return SimulatorScreenCapture(source: .displays(displays)) }
        return SimulatorScreenCapture(source: .framebuffer(try FBFramebuffer.mainScreenSurface(for: target, logger: logger)))
    }

    public func screenshotPNG(udid: String) async throws -> Data {
        let target = try await simulator(udid)
        // Read the lit main screen's surface directly. FBSimulatorControl's takeScreenshot always
        // captures the first main screen (black on a folded foldable), and it attaches a framebuffer
        // consumer that it keeps for good: CoreSimulator calls that consumer with nil when the
        // simulator shuts down, which crashed minirun with frameworks built before
        // scripts/build-frameworks.sh patched the header (see there). This registers nothing.
        guard let displays = MainDisplays.load(target, single: true) else { return try await target.takeScreenshot(format: .png) }
        guard let image = displays.image() else { throw DriverError(message: "Could not read the simulator's screen.") }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw DriverError(message: "Could not create a PNG encoder.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw DriverError(message: "Could not encode the screenshot.") }
        return output as Data
    }

    nonisolated static func encodeJPEG(_ imageData: Data, targetWidth: Int? = nil, scale: Double, quality: Int) throws -> (data: Data, width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            throw DriverError(message: "Could not decode the simulator screenshot.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int
        let height = properties?[kCGImagePropertyPixelHeight] as? Int
        var factor = scale
        if let targetWidth, let width, width > 0 { factor = Double(targetWidth) / Double(width) }
        let image: CGImage?
        if factor < 0.999, let width, let height {
            let maxSide = max(16, Int((Double(max(width, height)) * factor).rounded()))
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        guard let image else { throw DriverError(message: "Could not decode the simulator screenshot.") }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DriverError(message: "Could not create a JPEG encoder.")
        }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: Double(min(100, max(1, quality))) / 100.0,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw DriverError(message: "JPEG encoding failed.") }
        return (output as Data, image.width, image.height)
    }

    // MARK: Accessibility

    /// The accessibility tree of the frontmost app as AXe-format JSON, or the element at a point.
    public func describeUI(udid: String, x: Double? = nil, y: Double? = nil) async throws -> Data {
        _ = try await simulator(udid)
        let point = (x != nil && y != nil) ? AccessibilityPoint(x: x!, y: y!) : nil
        return try await AccessibilityFetcher.fetchAccessibilityInfoJSONData(for: udid, point: point, logger: logger)
    }

    // MARK: Input (coordinates are in points, in the current UI orientation)

    /// Translates points in the current UI orientation to the HID's portrait space. The
    /// orientation is probed again unless the last probe is younger than `orientationMaxAge`.
    private func physicalPoints(_ points: [(x: Double, y: Double)], udid: String, simulator: FBSimulator, orientationMaxAge: Duration = .zero) async throws -> [(x: Double, y: Double)] {
        let orientation: SimulatorOrientation?
        if let probed = orientations[udid], ContinuousClock.now - probed.at < orientationMaxAge {
            orientation = probed.orientation
        } else {
            orientation = SimulatorOrientationReader.currentOrientation(simulator: simulator, logger: logger)
            orientations[udid] = (orientation, .now)
        }
        let lifetime = orientation == nil ? Self.unprobedMappingLifetime : Self.mappingLifetime
        let mapping: CoordinateMapping
        if let cached = mappings[udid], cached.orientation == orientation, Date().timeIntervalSince(cached.at) < lifetime {
            mapping = cached.mapping
        } else {
            mapping = try await OrientationAwareCoordinates.detectMapping(for: udid, logger: logger)
            mappings[udid] = (mapping, orientation, Date())
        }
        return points.map { OrientationAwareCoordinates.applyMapping(mapping, to: $0, logger: logger) }
    }

    /// Drops the cached coordinate mapping, e.g. after launching an app that may be landscape-only.
    public func forgetCoordinateMapping(udid: String) {
        mappings[udid] = nil
    }

    /// One step of a live touch from the viewer: down, then any moves, then up. Each is sent as
    /// it arrives, so a drag tracks the finger instead of being replayed after it lifts.
    public func touch(udid: String, phase: TouchPhase, x: Double, y: Double) async throws {
        // A move or up with nothing held is left over from a touch that already failed.
        if phase != .down && heldTouches[udid] == nil { return }
        let clock = ContinuousClock()
        let start = clock.now
        let target: FBSimulator
        if let cached = liveTargets[udid], clock.now - cached.at < Self.liveTargetTrust {
            target = cached.simulator
        } else {
            target = try await simulator(udid)
            liveTargets[udid] = (target, clock.now)
        }
        let found = clock.now
        let point: (x: Double, y: Double)
        do {
            point = try await physicalPoints([(x, y)], udid: udid, simulator: target, orientationMaxAge: Self.orientationTrust)[0]
        } catch {
            forgetLiveState(udid: udid)
            throw error
        }
        let mapped = clock.now
        heldTouches[udid] = phase == .up ? nil : point
        do {
            // The HID treats another touch-down at a new point as the finger moving there.
            try await HIDInteractor.sendImmediately(.touch(direction: phase == .up ? .up : .down, x: point.x, y: point.y), for: udid, logger: logger)
        } catch {
            heldTouches[udid] = nil
            forgetLiveState(udid: udid)
            throw error
        }
        let sent = clock.now
        let total = Self.milliseconds(sent - start), lookup = Self.milliseconds(found - start)
        let map = Self.milliseconds(mapped - found), send = Self.milliseconds(sent - mapped)
        Self.touchLog.debug("live touch \(phase.rawValue, privacy: .public): \(total, privacy: .public) ms (simulator \(lookup, privacy: .public), map \(map, privacy: .public), send \(send, privacy: .public))")
    }

    private func forgetLiveState(udid: String) {
        liveTargets[udid] = nil
        orientations[udid] = nil
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.2f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }

    /// Lifts any live touch still held, e.g. when the viewer that started it goes away.
    public func releaseTouches() async {
        for (udid, point) in heldTouches {
            try? await HIDInteractor.sendImmediately(.touch(direction: .up, x: point.x, y: point.y), for: udid, logger: logger)
        }
        heldTouches.removeAll()
    }

    /// Taps a point, or an element found by accessibility id/label/value. Returns the point tapped.
    /// `isSwitch` is for a caller that already found the element at the point, and that it's a
    /// switch: those need the touch held a moment.
    @discardableResult
    public func tap(udid: String, x: Double? = nil, y: Double? = nil, query: ElementQuery? = nil, wait: TimeInterval = 0, isSwitch: Bool = false) async throws -> (x: Double, y: Double) {
        let target = try await simulator(udid)
        let resolution: TapResolution
        if let query {
            resolution = try await AccessibilityPoller.resolveWithPolling(
                query: query.axe,
                simulatorUDID: udid,
                waitTimeout: wait,
                pollInterval: 0.25,
                logger: logger
            )
        } else if let x, let y {
            resolution = TapResolution(point: (x: x, y: y), isSwitchLikeControl: isSwitch)
        } else {
            throw DriverError(message: "Give either x and y, or an element id/label/value to tap.")
        }

        let physical = try await physicalPoints([resolution.point], udid: udid, simulator: target)[0]
        if resolution.isSwitchLikeControl {
            try await HIDInteractor.performPhysicalTap(at: physical, preDelay: nil, postDelay: nil, for: udid, logger: logger)
        } else {
            try await HIDInteractor.performHIDEvent(.tapAt(x: physical.x, y: physical.y), for: udid, logger: logger)
        }
        return resolution.point
    }

    public func swipe(udid: String, from start: (x: Double, y: Double), to end: (x: Double, y: Double), duration: TimeInterval = 0.4) async throws {
        let target = try await simulator(udid)
        let points = try await physicalPoints([start, end], udid: udid, simulator: target)
        let delta = max(5.0, hypot(points[1].x - points[0].x, points[1].y - points[0].y) / 20.0)
        let event = FBSimulatorHIDEvent.swipe(
            points[0].x,
            yStart: points[0].y,
            xEnd: points[1].x,
            yEnd: points[1].y,
            delta: delta,
            duration: max(0.05, duration)
        )
        try await HIDInteractor.performHIDEvent(event, for: udid, logger: logger)
    }

    /// Long press / drag primitive: touch down at `start`, move to `end` over `duration`, release.
    public func drag(udid: String, from start: (x: Double, y: Double), to end: (x: Double, y: Double), duration: TimeInterval, hold: TimeInterval) async throws {
        let target = try await simulator(udid)
        let points = try await physicalPoints([start, end], udid: udid, simulator: target)
        let event = try HIDInteractor.makeCompositeDragEvent(
            from: points[0],
            to: points[1],
            duration: duration,
            steps: max(1, Int(duration * 30)),
            initialHold: hold,
            finalHold: 0.05
        )
        try await HIDInteractor.performHIDEvent(event, for: udid, logger: logger)
    }

    public func typeText(udid: String, text: String) async throws {
        _ = try await simulator(udid)
        guard TextToHIDEvents.validateText(text) else {
            throw DriverError(message: "type_text only supports characters on a US keyboard. For other text, paste it with set_pasteboard and long-press to paste.")
        }
        let events = try TextToHIDEvents.convertTextToHIDEvents(text)
        guard !events.isEmpty else { return }
        try await HIDInteractor.performHIDEvent(.composite(events), for: udid, logger: logger)
    }

    /// Presses a named key: return, delete, tab, escape, space, arrows.
    public func pressKey(udid: String, name: String) async throws {
        _ = try await simulator(udid)
        let codes: [String: UInt32] = [
            "return": 40, "enter": 40, "escape": 41, "delete": 42, "backspace": 42, "tab": 43, "space": 44,
            "right": 79, "left": 80, "down": 81, "up": 82,
        ]
        guard let code = codes[name.lowercased()] else {
            throw DriverError(message: "Unknown key \(name). Use one of: \(codes.keys.sorted().joined(separator: ", ")).")
        }
        try await HIDInteractor.performHIDEvent(.shortKeyPress(code), for: udid, logger: logger)
    }

    public func pressButton(udid: String, button: Button, duration: TimeInterval? = nil) async throws {
        _ = try await simulator(udid)
        let event: FBSimulatorHIDEvent
        if let duration, duration > 0 {
            event = .composite([
                .button(direction: .down, button: button.hid),
                .delay(duration),
                .button(direction: .up, button: button.hid),
            ])
        } else {
            event = .shortButtonPress(button.hid)
        }
        try await HIDInteractor.performHIDEvent(event, for: udid, logger: logger)
    }

    /// Drops cached HID connections, e.g. after a simulator reboots. Pass `udid` to leave other
    /// simulators' connections alone.
    public func reset(udid: String? = nil) {
        HIDInteractor.clearHIDConnections(for: udid)
        if let udid {
            mappings[udid] = nil
            heldTouches[udid] = nil
            forgetLiveState(udid: udid)
        } else {
            mappings.removeAll()
            heldTouches.removeAll()
            liveTargets.removeAll()
            orientations.removeAll()
        }
        simulatorSet = nil
    }
}
