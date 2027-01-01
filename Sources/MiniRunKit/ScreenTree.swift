import Foundation

/// One element of the accessibility tree, as `describe_ui` shows it.
public struct ScreenElement: Equatable, Sendable {
    public var type: String
    public var id: String?
    public var label: String?
    public var value: String?
    /// Points; window points for a Mac app.
    public var frame: MacRect?
    public var enabled = true
    public var selected = false
    public var checked = false
    /// Only Mac apps say which element has focus.
    public var focused = false
    /// A switch, by its type or by its role (see AXe/AccessibilityElement.swift).
    var isSwitch = false
    /// Something a tap does something to, as opposed to text or a container.
    var isActionable = false
    /// Where its parent is in the tree's `elements`.
    var parent: Int?

    /// `Button "Sign In" id=signInButton`, the way the compact tree writes it.
    public var summary: String {
        var parts = [type]
        if let label { parts.append("\"\(Self.short(label))\"") }
        if let value { parts.append("value=\"\(Self.short(value))\"") }
        if let id { parts.append("id=\(id)") }
        return parts.joined(separator: " ")
    }

    /// The summary with the frame, to tell apart elements that read the same.
    public var summaryWithFrame: String {
        guard let frame else { return summary }
        return summary + " (\(Int(frame.x)),\(Int(frame.y)) \(Int(frame.width))x\(Int(frame.height)))"
    }

    /// What it shows: its label and value.
    var texts: [String] { [label, value].compactMap { $0 } }
    var isNamed: Bool { id != nil || label != nil || value != nil }

    static func short(_ text: String, limit: Int = 80) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > limit ? line.prefix(limit) + "…" : line
    }
}

/// The accessibility tree of a screen (or a Mac app's window), read from AXe-shaped JSON, with the
/// questions `run_steps` asks of it: what matches a target, where to tap it, and what changed.
public struct ScreenTree: Equatable, Sendable {
    /// The app a simulator has in front. Mac app trees start at a window, so they have none.
    public struct App: Equatable, Sendable {
        public var name: String?
        public var pid: Int?

        /// The pid settles it: an app that crashed and came back has the same name.
        func isSame(as other: App) -> Bool {
            if let pid, let otherPid = other.pid { return pid == otherPid }
            return name == other.name
        }

        var description: String {
            let named = name.map { "\"\($0)\"" } ?? "an app with no name (maybe the home screen)"
            return pid.map { "\(named) (pid \($0))" } ?? named
        }
    }

    /// Every element, parents before children.
    public private(set) var elements: [ScreenElement] = []
    public private(set) var app: App?

    /// From an array of root elements, or one. Nil if it's neither.
    public init?(json: Data) {
        guard let parsed = try? JSONValue.parse(json) else { return nil }
        let roots = parsed.arrayValue ?? [parsed]
        guard roots.allSatisfy({ $0.objectValue != nil }) else { return nil }
        if let root = roots.first, root["type"]?.stringValue == "Application" {
            app = App(name: Self.text(root["AXLabel"]), pid: root["pid"]?.intValue)
        }
        for root in roots { add(root, parent: nil) }
    }

    private mutating func add(_ node: JSONValue, parent: Int?) {
        let type = node["type"]?.stringValue, role = node["role"]?.stringValue, subrole = node["subrole"]?.stringValue
        var element = ScreenElement(type: type ?? role ?? "Element")
        element.id = Self.text(node["AXUniqueId"]) ?? Self.text(node["AXIdentifier"])
        element.label = Self.text(node["AXLabel"])
        element.value = Self.text(node["AXValue"])
        if let frame = node["frame"], let x = frame["x"]?.doubleValue, let y = frame["y"]?.doubleValue,
           let width = frame["width"]?.doubleValue, let height = frame["height"]?.doubleValue {
            element.frame = MacRect(x: x, y: y, width: width, height: height)
        }
        element.enabled = node["enabled"]?.boolValue ?? true
        element.selected = node["selected"]?.boolValue ?? false
        element.checked = node["checked"]?.boolValue ?? false
        element.focused = node["focused"]?.boolValue ?? false
        let described = node["role_description"]?.stringValue?.lowercased() ?? ""
        element.isSwitch = type == "Switch" || type == "Toggle" || role == "AXSwitch" || subrole == "AXSwitch"
            || described.contains("switch") || described.contains("toggle")
        element.isActionable = element.isSwitch || Self.actionableTypes.contains(element.type)
            || role == "AXSlider" || subrole == "AXSlider" || described.contains("slider")
        element.parent = parent
        elements.append(element)
        let index = elements.count - 1
        for child in node["children"]?.arrayValue ?? [] where child.objectValue != nil { add(child, parent: index) }
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// AXe's list, which the `tap` tool goes by, plus the controls only Mac apps have.
    private static let actionableTypes: Set<String> = [
        "Button", "Cell", "CheckBox", "Link", "MenuItem", "PopUpButton", "RadioButton", "SecureTextField",
        "SegmentedControl", "Slider", "Switch", "Tab", "TabBarButton", "TextField", "Toggle",
        "ComboBox", "DisclosureTriangle", "MenuButton", "SearchField", "TextArea",
    ]

    /// The screen or window the tree is of.
    var bounds: MacRect? { elements.first?.frame.flatMap { $0.isEmpty ? nil : $0 } }

    /// The title of a prompt iOS itself shows over an app, such as "Allow “Maps” to use your
    /// location?". The home screen's process, which has no name, is the one in front then, and what
    /// tells this from a crash back to the home screen is the prompt.
    var systemPrompt: String? {
        guard let app, app.name == nil else { return nil }
        return elements.indices.first { ["Sheet", "Alert"].contains(elements[$0].type) && isVisible($0) }
            .map { elements[$0].label ?? "untitled" }
    }

    // MARK: Finding

    /// How well a target fits: the whole text, the whole text ignoring case, or part of it.
    enum Fit { case exact, ignoringCase, part }

    /// The elements `target` names: by id, then label, then value, exact before ignoring case. With
    /// `partly`, text that only contains it will do when nothing else does.
    func matches(_ target: String, partly: Bool = false) -> (fit: Fit, indices: [Int])? {
        let wanted = target.trimmingCharacters(in: .whitespacesAndNewlines)
        // Not the app itself: "Settings" isn't on screen because that's the name of the app.
        let named = elements.indices.filter { elements[$0].isNamed && elements[$0].type != "Application" }
        let keys: [(ScreenElement) -> String?] = [{ $0.id }, { $0.label }, { $0.value }]
        for key in keys {
            let found = named.filter { key(elements[$0]) == wanted }
            if !found.isEmpty { return (.exact, found) }
        }
        let folded = Self.fold(wanted)
        for key in keys {
            let found = named.filter { key(elements[$0]).map(Self.fold) == folded }
            if !found.isEmpty { return (.ignoringCase, found) }
        }
        guard partly else { return nil }
        // Not ids: "Home" isn't on screen because something has the id homeScrollView.
        let found = named.filter { elements[$0].texts.contains { Self.fold($0).contains(folded) } }
        return found.isEmpty ? nil : (.part, found)
    }

    /// Lowercase, with the typographic quotes, dots and spaces iOS likes as their plain versions:
    /// an agent asks for "Don't Allow" where the button says "Don’t Allow".
    static func fold(_ text: String) -> String {
        var folded = text.lowercased()
        for (fancy, plain) in [("’", "'"), ("‘", "'"), ("“", "\""), ("”", "\""), ("…", "..."), ("\u{a0}", " "), ("\u{202f}", " ")] {
            folded = folded.replacingOccurrences(of: fancy, with: plain)
        }
        return folded
    }

    /// Whether any of it is on the screen. Without a frame to tell by, it counts.
    func isVisible(_ index: Int) -> Bool {
        guard let bounds, let frame = elements[index].frame else { return true }
        return frame.x < bounds.x + bounds.width && frame.x + frame.width > bounds.x
            && frame.y < bounds.y + bounds.height && frame.y + frame.height > bounds.y
    }

    /// The elements on the screen, without their places in the tree, which shift when something off
    /// the screen comes or goes.
    private var visible: [ScreenElement] {
        elements.indices.filter(isVisible).map { index in
            var element = elements[index]
            element.parent = nil
            return element
        }
    }

    /// Whether `ancestor` contains `index` in the tree.
    private func isInside(_ index: Int, _ ancestor: Int) -> Bool {
        var current = elements[index].parent
        while let parent = current {
            if parent == ancestor { return true }
            current = elements[parent].parent
        }
        return false
    }

    /// An element to tap and where.
    struct TapTarget: Equatable {
        var index: Int
        var x: Double
        var y: Double
    }

    enum TapChoice: Equatable {
        case found(TapTarget)
        case missing
        case ambiguous([Int])
        case disabled(Int)
        case noSize(Int)
        /// The middle of it is off the screen; `direction` is the swipe that brings it in.
        case offScreen(Int, direction: String)
    }

    /// What tapping `target` means on this screen. Choosing among several matches follows AXe's
    /// AccessibilityTargetResolver, as the `tap` tool does: the only switch, else the only thing
    /// that can be tapped, and a label next to a switch stands for the switch.
    func tapChoice(_ target: String) -> TapChoice {
        // A window's title is worth expecting, but its middle is no place to tap.
        let all = (matches(target)?.indices ?? []).filter { elements[$0].type != "Window" }
        guard !all.isEmpty else { return .missing }
        var candidates = all
        let switches = all.filter { elements[$0].isSwitch }, actionable = all.filter { elements[$0].isActionable }
        if !switches.isEmpty { candidates = switches } else if !actionable.isEmpty { candidates = actionable }
        else {
            // Text inside a container of the same name is the same thing twice.
            candidates = all.filter { index in !all.contains { isInside(index, $0) } }
        }
        // One control can be listed twice, as a cell and the button that fills it. A tap lands in
        // the same place either way, so there's nothing to choose.
        if candidates.count > 1, let first = candidates.first, let point = tapPoint(first),
           candidates.dropFirst().allSatisfy({ index in
               guard isInside(index, first), let other = tapPoint(index) else { return false }
               return abs(other.x - point.x) < 2 && abs(other.y - point.y) < 2
           }) { candidates = [first] }
        guard candidates.count == 1, var index = candidates.first else { return .ambiguous(candidates) }

        if !elements[index].isSwitch {
            let inner = elements.indices.filter { elements[$0].isSwitch && isInside($0, index) }
            if inner.count > 1 { return .ambiguous(inner) }
            if let only = inner.first {
                index = only
            } else if !elements[index].isActionable, elements[index].id.map(Self.fold) != Self.fold(target), let parent = elements[index].parent {
                // Only for a label: an id says exactly which element is meant.
                let beside = elements.indices.filter { elements[$0].parent == parent && elements[$0].isSwitch }
                if beside.count == 1 { index = beside[0] }
            }
        }
        guard let point = tapPoint(index) else { return .noSize(index) }
        if let bounds {
            if point.y >= bounds.y + bounds.height { return .offScreen(index, direction: "up") }
            if point.y < bounds.y { return .offScreen(index, direction: "down") }
            if point.x >= bounds.x + bounds.width { return .offScreen(index, direction: "left") }
            if point.x < bounds.x { return .offScreen(index, direction: "right") }
        }
        // Last: a disabled button that's also off screen needs the swipe first.
        guard elements[index].enabled else { return .disabled(index) }
        return .found(TapTarget(index: index, x: point.x, y: point.y))
    }

    /// The middle, or for a switch that spans its row the end where the switch itself is.
    private func tapPoint(_ index: Int) -> (x: Double, y: Double)? {
        guard let frame = elements[index].frame, !frame.isEmpty else { return nil }
        if elements[index].isSwitch, frame.width > 100 { return (frame.x + frame.width - 31, frame.midY) }
        return (frame.midX, frame.midY)
    }

    /// The elements named most like a target that isn't there.
    func closest(to target: String, limit: Int = 4) -> [Int] {
        let wanted = Self.fold(ScreenElement.short(target))
        guard !wanted.isEmpty else { return [] }
        var scored: [(index: Int, score: Double)] = []
        var seen: Set<String> = []
        for index in elements.indices where elements[index].isNamed && !["Application", "Window"].contains(elements[index].type) {
            let element = elements[index]
            let score = ([element.id] + element.texts).compactMap { $0 }.map { name -> Double in
                let name = Self.fold(ScreenElement.short(name))
                // Part of a longer name is a better guess than any misspelling. One letter isn't.
                if min(name.count, wanted.count) > 2, name.contains(wanted) || wanted.contains(name) { return 0.1 }
                return Double(Self.editDistance(name, wanted)) / Double(max(name.count, wanted.count))
            }.min() ?? 1
            // The text inside a button reads like the button: once is enough.
            if score <= 0.5, seen.insert(element.label ?? element.id ?? element.value ?? "").inserted { scored.append((index, score)) }
        }
        return scored.sorted { ($0.score, $0.index) < ($1.score, $1.index) }.prefix(limit).map(\.index)
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? diagonal : min(diagonal, row[j], row[j - 1]) + 1
                diagonal = row[j]
                row[j] = cost
            }
        }
        return row[b.count]
    }

    // MARK: What changed

    /// What's different from `before`, in at most a handful of short lines. Empty if nothing is.
    func changes(since before: ScreenTree) -> [String] {
        // Only what can be seen: the keyboard, for one, is in the tree below the screen's edge while
        // a hardware keyboard is used, key by key.
        let was = before.visible, now = visible
        guard was != now else { return [] }
        var gone = was.filter(\.isNamed), appeared = now.filter(\.isNamed)
        var changed: [String] = []
        func note(_ old: ScreenElement, _ new: ScreenElement) {
            // Only the id is different, as with the same button on the next prompt.
            if old.label == new.label, old.value == new.value, Self.state(old) == Self.state(new) { return }
            changed.append(Self.change(old, new))
        }

        /// Takes the pairs that are the same element by `key` out of both lists.
        func pair(_ key: (ScreenElement) -> [String?]?, _ found: (ScreenElement, ScreenElement) -> Void) {
            var byKey: [[String?]: [Int]] = [:]
            for index in gone.indices { if let key = key(gone[index]) { byKey[key, default: []].append(index) } }
            var used: Set<Int> = []
            appeared.removeAll { element in
                guard let key = key(element), let index = byKey[key]?.first else { return false }
                byKey[key]?.removeFirst()
                used.insert(index)
                found(gone[index], element)
                return true
            }
            gone = gone.indices.filter { !used.contains($0) }.map { gone[$0] }
        }
        pair({ [$0.type, $0.id, $0.label, $0.value, Self.state($0)] }) { _, _ in }
        pair({ $0.id == nil ? nil : [$0.type, $0.id] }) { note($0, $1) }
        pair({ $0.label == nil ? nil : [$0.type, $0.label] }) { note($0, $1) }
        // Text with no id that now reads differently is known only by its place. On a new screen
        // that would pair up strangers, so it's only for a few leftovers.
        if gone.count <= 4, appeared.count <= 4 {
            pair({ element in
                element.frame.map { [element.type, "\(Int($0.x)) \(Int($0.y))"] }
            }) { note($0, $1) }
        }

        var lines = changed.prefix(4).map { "changed: " + $0 }
        if changed.count > 4 { lines.append("changed: \(changed.count - 4) more") }
        if !appeared.isEmpty { lines.append("appeared: " + Self.list(appeared)) }
        if !gone.isEmpty { lines.append("gone: " + Self.list(gone)) }
        // Nothing reads differently, so it's only where things are (a scroll) or unnamed elements.
        return lines.isEmpty ? ["moved: the same elements are in other places"] : lines
    }

    private static func list(_ elements: [ScreenElement]) -> String {
        // A cell, its button and its text often share a name.
        var seen: Set<String> = []
        let distinct = elements.filter { seen.insert($0.label ?? $0.value ?? $0.id ?? "").inserted }
        let more = distinct.count - 5
        return distinct.prefix(5).map(\.summary).joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
    }

    private static func state(_ element: ScreenElement) -> String {
        "\(element.enabled) \(element.selected) \(element.checked) \(element.focused)"
    }

    /// `StaticText id=countLabel "Taps: 0" → "Taps: 1"`.
    private static func change(_ old: ScreenElement, _ new: ScreenElement) -> String {
        func quoted(_ text: String?) -> String { "\"\(ScreenElement.short(text ?? ""))\"" }
        var parts: [String] = []
        if old.label != new.label { parts.append("\(quoted(old.label)) → \(quoted(new.label))") }
        if old.value != new.value { parts.append("value \(quoted(old.value)) → \(quoted(new.value))") }
        if old.enabled != new.enabled { parts.append(new.enabled ? "now enabled" : "now disabled") }
        if old.selected != new.selected { parts.append(new.selected ? "now selected" : "no longer selected") }
        if old.checked != new.checked { parts.append(new.checked ? "now checked" : "no longer checked") }
        if old.focused != new.focused { parts.append(new.focused ? "now has focus" : "lost focus") }
        var name = new.type
        if let id = new.id { name += " id=\(id)" } else if old.label == new.label, let label = new.label { name += " \(quoted(label))" }
        return name + " " + parts.joined(separator: ", ")
    }
}
