import Foundation

/// What the steps act on. A few things differ: which text and keys can be typed, and how to scroll.
public enum StepPlatform: Sendable { case simulator, mac }

/// One step of a `run_steps` call, checked and ready to run.
public struct Step: Equatable, Sendable {
    public enum Direction: String, CaseIterable, Sendable { case up, down, left, right }

    public enum Action: Equatable, Sendable {
        case tap(target: String)
        case tapPoint(x: Double, y: Double)
        case type(text: String, target: String?, submit: Bool)
        case pressKey(String)
        case swipe(Direction)
        case openURL(String)
        /// An element named `target`, one showing `text`, or with both, `target` showing `text`.
        case expect(target: String?, text: String?)
        case expectGone(target: String?, text: String?)
    }

    public var action: Action
    /// How long to wait for an element to appear (or go).
    public var timeout: Double

    public static let maxSteps = 50
    public static let defaultTimeout: Double = 5
    public static let maxTimeout: Double = 120

    /// `tap "Sign In"`. Text to type is only counted: it may be a password.
    public var summary: String {
        switch action {
        case .tap(let target): return "tap \"\(ScreenElement.short(target))\""
        case .tapPoint(let x, let y): return "tap (\(Int(x)), \(Int(y)))"
        case .type(let text, let target, let submit):
            return "type \(Self.count(text))" + (target.map { " into \"\(ScreenElement.short($0))\"" } ?? "") + (submit ? " and press return" : "")
        case .pressKey(let key): return "press_key \(key)"
        case .swipe(let direction): return "swipe \(direction.rawValue)"
        case .openURL: return "open_url"
        case .expect(let target, let text): return "expect " + Self.what(target, text)
        case .expectGone(let target, let text): return "expect_gone " + Self.what(target, text)
        }
    }

    static func count(_ text: String) -> String { text.count == 1 ? "1 character" : "\(text.count) characters" }

    /// `"countLabel" showing "Taps: 1"`.
    static func what(_ target: String?, _ text: String?) -> String {
        let text = text.map { "\"\(ScreenElement.short($0))\"" }
        guard let target else { return text ?? "" }
        return "\"\(ScreenElement.short(target))\"" + (text.map { " showing \($0)" } ?? "")
    }

    // MARK: Reading the call

    /// The fields each action takes, besides `action` and `timeout_seconds`.
    private static let fields: [String: Set<String>] = [
        "tap": ["target", "x", "y"],
        "type": ["text", "target", "submit"],
        "press_key": ["key"],
        "swipe": ["direction"],
        "open_url": ["url"],
        "expect": ["target", "text"],
        "expect_gone": ["target", "text"],
    ]
    public static let actions = ["tap", "type", "press_key", "swipe", "open_url", "expect", "expect_gone"]

    /// The keys SimulatorDriver.pressKey knows.
    static let simulatorKeys = ["return", "enter", "delete", "backspace", "tab", "escape", "space", "up", "down", "left", "right"]

    /// Reads `steps`, checking all of them, so a typo in the last one is found before the first runs.
    public static func parse(_ value: JSONValue?, platform: StepPlatform) throws -> [Step] {
        guard let list = value?.arrayValue else { throw ToolError("`steps` must be a list of steps, e.g. [{\"action\": \"tap\", \"target\": \"Sign In\"}, {\"action\": \"expect\", \"target\": \"Welcome\"}].") }
        guard !list.isEmpty else { throw ToolError("`steps` is empty. Give at least one step.") }
        guard list.count <= maxSteps else { throw ToolError("\(list.count) steps is too many for one call. Send at most \(maxSteps), and the rest in another.") }
        return try list.enumerated().map { index, item in
            do {
                return try parseOne(item, platform: platform)
            } catch {
                throw ToolError("Step \(index + 1): \(error.localizedDescription) Nothing was run.")
            }
        }
    }

    private static func parseOne(_ item: JSONValue, platform: StepPlatform) throws -> Step {
        guard let object = item.objectValue else { throw ToolError("it must be an object with an `action`.") }
        // A null field is one left out.
        let args = ToolArguments(.object(object.filter { $0.value != .null }))
        guard let action = args.string("action") else { throw ToolError("it has no `action`. Use one of: \(actions.joined(separator: ", ")).") }
        guard let allowed = fields[action] else { throw ToolError("unknown action \"\(action)\". Use one of: \(actions.joined(separator: ", ")).") }
        for field in args.raw.keys.sorted() where !allowed.contains(field) && field != "action" && field != "timeout_seconds" {
            let instead = ["id", "label", "value"].contains(field) && allowed.contains("target") ? " Put an id, label or value in `target`." : ""
            throw ToolError("\(action) doesn't take `\(field)`; it takes \(allowed.sorted().map { "`\($0)`" }.joined(separator: ", ")).\(instead)")
        }
        var timeout = defaultTimeout
        if args.raw["timeout_seconds"] != nil {
            guard let asked = args.double("timeout_seconds"), (0...maxTimeout).contains(asked) else {
                throw ToolError("`timeout_seconds` must be a number from 0 to \(Int(maxTimeout)).")
            }
            timeout = asked
        }
        func need(_ field: String) throws -> String {
            guard let value = args.string(field) else { throw ToolError("\(action) needs `\(field)`.") }
            return value
        }

        switch action {
        case "tap":
            let target = args.string("target")
            if args.raw["x"] != nil || args.raw["y"] != nil {
                guard target == nil else { throw ToolError("tap takes `target`, or `x` and `y`, not both.") }
                return Step(action: .tapPoint(x: try args.requireDouble("x"), y: try args.requireDouble("y")), timeout: timeout)
            }
            guard let target else { throw ToolError("tap needs `target` (an id, label or value), or `x` and `y`.") }
            return Step(action: .tap(target: target), timeout: timeout)
        case "type":
            guard let text = args.rawString("text"), !text.isEmpty else { throw ToolError("type needs `text`.") }
            if platform == .simulator, let position = untypeable(text) {
                throw ToolError("character \(position) of `text` isn't on a US keyboard, so it can't be typed on a simulator. Put the text on the pasteboard with set_pasteboard and paste it instead.")
            }
            return Step(action: .type(text: text, target: args.string("target"), submit: args.bool("submit") ?? false), timeout: timeout)
        case "press_key":
            // Not `string`, which would trim the key " " away.
            guard let key = args.rawString("key"), !key.isEmpty else { throw ToolError("press_key needs `key`.") }
            switch platform {
            case .simulator:
                guard simulatorKeys.contains(key.lowercased()) else {
                    throw ToolError("unknown key \"\(key)\". On a simulator, use one of: \(simulatorKeys.joined(separator: ", ")).")
                }
            case .mac:
                _ = try MacToolSupport.keyAndModifiers(key: key, modifiers: [])
            }
            return Step(action: .pressKey(key), timeout: timeout)
        case "swipe":
            let name = try need("direction")
            guard let direction = Direction(rawValue: name.lowercased()) else { throw ToolError("unknown direction \"\(name)\". Use up, down, left or right.") }
            return Step(action: .swipe(direction), timeout: timeout)
        case "open_url":
            let url = try need("url")
            guard URL(string: url)?.scheme != nil else { throw ToolError("`url` needs a scheme, like https:// or myapp://.") }
            return Step(action: .openURL(url), timeout: timeout)
        default:
            let target = args.string("target"), text = args.string("text")
            guard target != nil || text != nil else { throw ToolError("\(action) needs `target` (an id, label or value) or `text`.") }
            return Step(action: action == "expect" ? .expect(target: target, text: text) : .expectGone(target: target, text: text), timeout: timeout)
        }
    }

    /// Where the first character a simulator can't be sent is, counting from 1: those AXe's
    /// KeyCode.swift has a key for are printable ASCII and newline.
    static func untypeable(_ text: String) -> Int? {
        text.enumerated().first { _, character in
            guard character != "\n" else { return false }
            guard let ascii = character.asciiValue, character.unicodeScalars.count == 1 else { return true }
            return !(0x20...0x7E).contains(ascii)
        }.map { $0.offset + 1 }
    }

    /// A swipe across the middle of a screen or window, for the swipe tool and the swipe step.
    /// Anything but up, down or left is right.
    public static func swipePath(_ direction: String, width: Double, height: Double) -> (from: (x: Double, y: Double), to: (x: Double, y: Double)) {
        let cx = width / 2, cy = height / 2, dx = width * 0.3, dy = height * 0.3
        switch direction {
        case "up": return ((cx, cy + dy), (cx, cy - dy))
        case "down": return ((cx, cy - dy), (cx, cy + dy))
        case "left": return ((cx + dx, cy), (cx - dx, cy))
        default: return ((cx - dx, cy), (cx + dx, cy))
        }
    }
}
