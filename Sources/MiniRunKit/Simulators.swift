import Foundation

/// What a booted simulator is being used for. Several Claude sessions can share one Mac, so
/// minirun remembers which repo and branch each simulator belongs to and never guesses between them.
public struct SimulatorClaim: Codable, Equatable, Sendable {
    /// Who the simulator is for: "owner/app@branch" from a build, or a boot_simulator label.
    public var label: String?
    /// The app minirun last installed or launched there.
    public var bundleID: String?
    public var updatedAt: Date
    /// Who it was reserved for before its reservation ended (see `SimulatorClaimStore.unreserve`),
    /// so the next owner knows whose app and data are still on it.
    public var lastLabel: String?

    public init(label: String? = nil, bundleID: String? = nil, updatedAt: Date = Date(), lastLabel: String? = nil) {
        self.label = label
        self.bundleID = bundleID
        self.updatedAt = updatedAt
        self.lastLabel = lastLabel
    }

    /// True for a `minirun ci` workspace ("owner/app@ci/branch"). CI never comes back to a
    /// simulator after its job, so its reservation ends with the job and it's the first to give way.
    public static func isCI(_ label: String?) -> Bool {
        label?.contains("@ci/") ?? false
    }
}

/// Decides which simulator a tool call acts on. Pure logic so it can be unit tested anywhere.
///
/// The rules, in short: a UDID always wins. Without one, a call only proceeds when exactly one
/// simulator could be meant; otherwise it fails with a list of the booted simulators and who each
/// one is reserved for. Builds know their repo and branch, so they find (or boot) their own.
public enum SimulatorPicker {
    public typealias Device = XcodeParsing.SimDevice

    public enum Choice: Equatable, Sendable {
        /// Use this simulator, booting it first if it isn't running.
        case use(Device, note: String? = nil)
        /// Every simulator of the wanted model is busy: create another one like `like`.
        case create(name: String, like: Device, note: String? = nil)
        case failure(String)
        /// Every running simulator is in use and no more may boot. Worth waiting for: simulator
        /// work is usually quick, and one comes free when a job ends.
        case full(String)
    }

    /// How long a reservation must go unused before another workspace may take its simulator when
    /// no more can boot. Short for CI, which has finished with it; longer for a session, which may
    /// be between a build and its taps.
    public static let reclaimAfter: TimeInterval = 5 * 60
    public static let reclaimCIAfter: TimeInterval = 60

    /// Simulators minirun creates are named like "iPhone 17 Pro (minirun 2)".
    public static let cloneMarker = " (minirun "

    /// A shut-down simulator named like "iPhone 17 Pro (minirun template)" that has booted once.
    /// New copies are cloned from it, which skips the several-minute data migration of a first
    /// boot. Templates are never handed out themselves.
    public static let templateMarker = " (minirun template)"

    public static func isTemplate(_ device: Device) -> Bool { device.name.hasSuffix(templateMarker) }

    /// The template to clone a copy of `like` from: a shut-down template of the same model and runtime.
    public static func template(for like: Device, in devices: [Device]) -> Device? {
        devices.first { isTemplate($0) && $0.isAvailable && !$0.isBooted && $0.deviceType != nil && $0.deviceType == like.deviceType && $0.runtime == like.runtime }
    }

    /// Picks the simulator for a tool call.
    ///
    /// - Parameters:
    ///   - query: The `device` argument: a UDID or a simulator name.
    ///   - workspace: For builds, the repo and ref being built ("owner/app@branch"). A build without
    ///     `device` uses the simulator reserved for its workspace, or an unreserved booted one, or
    ///     boots a new one rather than taking a simulator reserved for other work. Only when no more
    ///     may boot does it take one reserved for other work, and only one that isn't `busy` and
    ///     hasn't been used for `reclaimAfter` (`reclaimCIAfter` for CI). If none can be had, `.full`.
    ///   - busy: Simulators with a job, live view, recording or boot in progress.
    ///   - runtime: For builds without `device`, the iOS version it has to run ("26.0", or "26" for any 26).
    public static func target(
        query: String?,
        workspace: String?,
        devices: [Device],
        claims: [String: SimulatorClaim],
        preferredName: String?,
        maxBooted: Int = 4,
        busy: Set<String> = [],
        runtime: String? = nil,
        now: Date = Date()
    ) -> Choice {
        let available = devices.filter(\.isAvailable)
        let booted = available.filter(\.isBooted)

        if let query = normalized(query) {
            if let exact = available.first(where: { $0.udid.caseInsensitiveCompare(query) == .orderedSame }) { return .use(exact) }
            let named = available.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
            guard !named.isEmpty else { return .failure(noMatch(query, booted: booted, claims: claims, now: now)) }
            let namedBooted = named.filter(\.isBooted)
            if namedBooted.count > 1 { return .failure(ambiguous(namedBooted, claims: claims, now: now)) }
            if let device = namedBooted.first {
                if let workspace, let owner = claims[device.udid]?.label, owner != workspace {
                    return .failure(
                        "\(device.name) (\(device.udid)) is reserved for \(owner). If that's your work, pass device: \"\(device.udid)\". " +
                        "Otherwise call boot_simulator with device: \"\(device.name)\" and label: \"\(workspace)\" to get a separate one."
                    )
                }
                return .use(device)
            }
            return .use(named[0])
        }

        if let workspace {
            let fits = { (device: Device) in runtime.map { runs($0, on: device) } ?? true }
            if let runtime, !available.contains(where: fits) { return .failure(noRuntime(runtime, devices: available)) }
            let mine = booted
                .filter { claims[$0.udid]?.label == workspace && fits($0) }
                .sorted { (claims[$0.udid]?.updatedAt ?? .distantPast) > (claims[$1.udid]?.updatedAt ?? .distantPast) }
            if let device = mine.first { return .use(device) }
            // A build reserves what it takes, so any unreserved one will do: the most recently used.
            let free = booted
                .filter { claims[$0.udid]?.label == nil && !busy.contains($0.udid) && fits($0) }
                .sorted { (claims[$0.udid]?.updatedAt ?? .distantPast) > (claims[$1.udid]?.updatedAt ?? .distantPast) }
            if let device = free.first { return .use(device) }
            if booted.count >= maxBooted {
                if let device = reclaimable(booted.filter(fits), workspace: workspace, claims: claims, busy: busy, now: now),
                   let claim = claims[device.udid], let owner = claim.label {
                    return .use(device, note: "Every simulator was reserved, so \(workspace) took \(device.name), reserved for \(owner) but unused since \(ago(claim.updatedAt, now: now)).")
                }
                return .full(
                    "\(booted.count) simulators are already running, all in use by other work:\n\(describe(booted, claims: claims, busy: busy, now: now))\n" +
                    busyHint
                )
            }
            let choice = fresh(query: nil, label: nil, devices: devices.filter(fits), claims: claims, preferredName: preferredName, maxBooted: maxBooted, names: devices.map(\.name), now: now)
            guard !booted.isEmpty else { return choice }
            let note = "The running simulators are reserved for other work, so \(workspace) gets its own."
            switch choice {
            case .use(let device, _): return .use(device, note: note)
            case .create(let name, let like, _): return .create(name: name, like: like, note: note)
            case .failure, .full: return choice
            }
        }

        switch booted.count {
        case 0:
            guard let device = XcodeParsing.pickDevice(available, query: nil, preferredName: preferredName) else { return .failure(noSimulators) }
            return .use(device)
        case 1:
            return .use(booted[0])
        default:
            return .failure(ambiguous(booted, claims: claims, now: now))
        }
    }

    /// Picks a simulator for boot_simulator: one nobody is using, creating one if every
    /// simulator of the wanted model is already running.
    ///
    /// A UDID returns that simulator. A `label` that already has a booted simulator returns it,
    /// so calling boot_simulator twice with the same label is harmless. `names` are those a new
    /// one can't have, when `devices` isn't all there are.
    public static func fresh(
        query: String?,
        label: String?,
        devices: [Device],
        claims: [String: SimulatorClaim],
        preferredName: String?,
        maxBooted: Int = 4,
        names: [String]? = nil,
        now: Date = Date()
    ) -> Choice {
        let available = devices.filter(\.isAvailable)
        let query = normalized(query)
        if let query, let exact = available.first(where: { $0.udid.caseInsensitiveCompare(query) == .orderedSame }) { return .use(exact) }
        if let label, let mine = available.first(where: {
            $0.isBooted && claims[$0.udid]?.label == label && (query == nil || isModel($0.name, query!))
        }) {
            return .use(mine)
        }

        let ios = available.filter { $0.runtime.contains("iOS") }
        let kind: [Device]
        if let query {
            kind = available.filter { isModel($0.name, query) }
            guard !kind.isEmpty else { return .failure("No simulator is named \"\(query)\". Call list_simulators to see the installed ones.") }
        } else {
            let iPhones = XcodeParsing.defaultiPhones(ios)
            let preferred = preferredName.map { name in ios.filter { isModel($0.name, name) } } ?? []
            kind = preferred + (iPhones.isEmpty ? ios : iPhones)
        }
        let booted = available.filter(\.isBooted)
        if booted.count >= maxBooted {
            return .failure(
                "\(booted.count) simulators are already running:\n\(describe(booted, claims: claims, now: now))\n" +
                busyHint
            )
        }
        if let idle = kind.first(where: { !$0.isBooted }) { return .use(idle) }
        guard let model = kind.first(where: { !$0.name.contains(cloneMarker) }) ?? kind.first else { return .failure(noSimulators) }
        let base = baseName(model.name)
        return .create(name: cloneName(base, existing: names ?? available.map(\.name)), like: model)
    }

    /// One more simulator for a job that has `first` and could use others (a test run's shards), or nil
    /// when there's no room. Unlike a build that has none, it never waits for one or takes one that's
    /// reserved for other work, as the job can do without.
    ///
    /// It runs the iOS version of `first`, so that a test can't pass on one shard and fail on another
    /// for that. The same model too, unless `anyModel` and the only ones free are of another.
    public static func spare(
        like first: Device, label: String, anyModel: Bool, devices: [Device], claims: [String: SimulatorClaim], maxBooted: Int, busy: Set<String>
    ) -> Choice? {
        let fits = devices.filter { $0.isAvailable && $0.runtime == first.runtime && $0.udid != first.udid }
        // By name: one that somebody named themselves is for something.
        let same = fits.filter { baseName($0.name) == baseName(first.name) }
        func free(_ devices: [Device]) -> Device? {
            devices.first { $0.isBooted && !busy.contains($0.udid) && [nil, label].contains(claims[$0.udid]?.label) }
        }
        if let device = free(same) { return .use(device) }
        if devices.filter({ $0.isAvailable && $0.isBooted }).count < maxBooted {
            let choice = fresh(query: nil, label: nil, devices: same.isEmpty ? [first] : same.filter { !$0.isBooted } + [first], claims: claims,
                               preferredName: nil, maxBooted: .max, names: devices.map(\.name))
            switch choice {
            case .use, .create: return choice
            case .failure, .full: return nil
            }
        }
        guard anyModel, first.name.hasPrefix("iPhone") else { return nil }
        return free(fits.filter { $0.name.hasPrefix("iPhone") }).map { .use($0) }
    }

    /// A simulator reserved for other work that a workspace may take when no more can boot: not
    /// busy, and unused for long enough. CI's first (it has finished), then the longest unused.
    static func reclaimable(_ booted: [Device], workspace: String, claims: [String: SimulatorClaim], busy: Set<String>, now: Date) -> Device? {
        booted
            .filter { device in
                guard !busy.contains(device.udid), let claim = claims[device.udid], let label = claim.label, label != workspace else { return false }
                return now.timeIntervalSince(claim.updatedAt) >= (SimulatorClaim.isCI(label) ? reclaimCIAfter : reclaimAfter)
            }
            .min { a, b in
                let ciA = SimulatorClaim.isCI(claims[a.udid]?.label), ciB = SimulatorClaim.isCI(claims[b.udid]?.label)
                if ciA != ciB { return ciA }
                return claims[a.udid]!.updatedAt < claims[b.udid]!.updatedAt
            }
    }

    /// Whether `device` runs the iOS version asked for: "26.0", "iOS 26.0", or "26" for any 26.
    public static func runs(_ runtime: String, on device: Device) -> Bool {
        var wanted = runtime.trimmingCharacters(in: .whitespaces)
        if !wanted.lowercased().hasPrefix("ios") { wanted = "iOS " + wanted }
        let has = device.runtimeName
        return has.caseInsensitiveCompare(wanted) == .orderedSame || has.lowercased().hasPrefix(wanted.lowercased() + ".")
    }

    static func noRuntime(_ runtime: String, devices: [Device]) -> String {
        let installed = Set(devices.map(\.runtimeName)).sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        return "No simulator runs iOS \(runtime). This Mac has \(installed.isEmpty ? "none" : installed.joined(separator: ", "))."
    }

    /// What to do when every simulator is taken.
    static let busyHint =
        "If one of these is yours, pass its UDID as device. A job of yours may be holding one: list_jobs shows what's running " +
        "and cancel_job stops it. Don't shut down a simulator reserved for other work; minirun releases simulators nobody " +
        "has used for a while on its own, so try again in a few minutes."

    /// One line per simulator: UDID, name, and who it's reserved for.
    public static func describe(_ devices: [Device], claims: [String: SimulatorClaim], busy: Set<String> = [], now: Date = Date()) -> String {
        devices.map { device in
            var parts = [claims[device.udid]?.label.map { "reserved for \($0)" } ?? "not reserved"]
            if busy.contains(device.udid) { parts.append("busy") }
            if let claim = claims[device.udid] {
                if let bundle = claim.bundleID { parts.append("last app \(bundle)") }
                parts.append("used \(ago(claim.updatedAt, now: now))")
            }
            return "- \(device.udid)  \(device.name) (\(device.runtimeName)) — " + parts.joined(separator: ", ")
        }.joined(separator: "\n")
    }

    // MARK: Helpers

    static func normalized(_ query: String?) -> String? {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              trimmed.lowercased() != "booted" else { return nil }
        return trimmed
    }

    /// True for the model itself and for minirun's copies of it.
    static func isModel(_ name: String, _ model: String) -> Bool {
        name.caseInsensitiveCompare(model) == .orderedSame || name.lowercased().hasPrefix(model.lowercased() + cloneMarker)
    }

    public static func baseName(_ name: String) -> String {
        guard let range = name.range(of: cloneMarker) else { return name }
        return String(name[..<range.lowerBound])
    }

    static func cloneName(_ base: String, existing: [String]) -> String {
        var number = 2
        while existing.contains(base + cloneMarker + "\(number))") { number += 1 }
        return base + cloneMarker + "\(number))"
    }

    public static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 86400 { return "\(seconds / 3600) h ago" }
        return "\(seconds / 86400) d ago"
    }

    static func ambiguous(_ booted: [Device], claims: [String: SimulatorClaim], now: Date) -> String {
        "\(booted.count) simulators are booted, so this call needs `device`. Pass the UDID of the one you're working on:\n" +
            describe(booted, claims: claims, now: now) +
            "\nIf none of them is yours, call boot_simulator with label set to your repo and branch (e.g. \"owner/app@my-branch\") to get your own."
    }

    static func noMatch(_ query: String, booted: [Device], claims: [String: SimulatorClaim], now: Date) -> String {
        var text = "No available simulator matches \"\(query)\"."
        if !booted.isEmpty { text += " Booted simulators:\n" + describe(booted, claims: claims, now: now) }
        return text + "\nCall list_simulators to see all of them."
    }

    static let noSimulators = "No iOS simulators are installed. Install an iOS runtime in Xcode > Settings > Components."
}

/// Remembers simulator reservations across restarts of `minirun serve`.
public actor SimulatorClaimStore {
    private let url: URL?
    private var claims: [String: SimulatorClaim] = [:]
    /// Each simulator's last-used time as last written to disk.
    private var saved: [String: Date] = [:]

    public init(url: URL?) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            claims = (try? decoder.decode([String: SimulatorClaim].self, from: data)) ?? [:]
        }
        saved = claims.mapValues(\.updatedAt)
    }

    public static var defaultURL: URL {
        MiniRunConfig.configURL.deletingLastPathComponent().appendingPathComponent("simulators.json")
    }

    /// Current claims, dropping any for simulators that are no longer booted.
    public func snapshot(booted: Set<String>) -> [String: SimulatorClaim] {
        let stale = claims.keys.filter { !booted.contains($0) }
        if !stale.isEmpty {
            for udid in stale { claims[udid] = nil }
            save()
        }
        return claims
    }

    /// The simulator's claim as it stands, without dropping stale ones.
    public func claim(_ udid: String) -> SimulatorClaim? { claims[udid] }

    /// The simulators reserved for `label`.
    public func reserved(for label: String) -> [String] {
        claims.filter { $0.value.label == label }.map(\.key)
    }

    /// Reserves a simulator for `label`. Returns the label it was reserved for before, if different.
    @discardableResult
    public func reserve(_ udid: String, for label: String?, now: Date = Date()) -> String? {
        let previous = claims[udid]
        if previous?.label == label, var claim = previous {
            claim.updatedAt = now
            claims[udid] = claim
        } else {
            claims[udid] = SimulatorClaim(label: label, updatedAt: now)
        }
        save()
        guard let old = previous?.label, old != label else { return nil }
        return old
    }

    /// Records the app minirun put on a simulator.
    public func noteApp(_ udid: String, bundleID: String, now: Date = Date()) {
        var claim = claims[udid] ?? SimulatorClaim()
        claim.bundleID = bundleID
        claim.updatedAt = now
        claims[udid] = claim
        save()
    }

    /// Forgets the app minirun put on a simulator, after it was uninstalled.
    public func forgetApp(_ udid: String) {
        guard claims[udid]?.bundleID != nil else { return }
        claims[udid]?.bundleID = nil
        save()
    }

    /// Marks a simulator as just used. Idle shutdown goes by this time, so it's saved, at most
    /// once a minute per simulator.
    public func touch(_ udid: String, now: Date = Date()) {
        if claims[udid] == nil { claims[udid] = SimulatorClaim(updatedAt: now) } else { claims[udid]?.updatedAt = now }
        if saved[udid].map({ now.timeIntervalSince($0) >= 60 }) ?? true { save() }
    }

    /// Ends a simulator's reservation but keeps when it was last used, so a free simulator
    /// doesn't look busy.
    public func unreserve(_ udid: String) {
        guard let label = claims[udid]?.label else { return }
        claims[udid]?.lastLabel = label
        claims[udid]?.label = nil
        save()
    }

    public func release(_ udid: String) {
        guard claims.removeValue(forKey: udid) != nil else { return }
        save()
    }

    private func save() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(claims) else { return }
        saved = claims.mapValues(\.updatedAt)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// Simulators being booted right now. A pick starts the boot while holding the allocation lock and
/// waits for it after letting go, so one simulator's first boot (which can take minutes) doesn't
/// hold up other sessions. Picks treat a booting simulator as booted, and as reserved for whoever
/// is booting it, so nobody else takes it.
public actor SimulatorBoots {
    private var running: [String: Task<Void, Error>] = [:]

    public init() {}

    public var booting: Set<String> { Set(running.keys) }

    public func isBooting(_ udid: String) -> Bool { running[udid] != nil }

    /// Starts `work` for `udid` unless a boot of it is already running, and returns the boot to wait on.
    public func start(_ udid: String, _ work: @escaping @Sendable () async throws -> Void) -> Task<Void, Error> {
        if let task = running[udid] { return task }
        let task = Task {
            do {
                try await work()
            } catch {
                await self.finished(udid)
                throw error
            }
            await self.finished(udid)
        }
        running[udid] = task
        return task
    }

    /// The running boot of `udid`, if there is one.
    public func task(_ udid: String) -> Task<Void, Error>? { running[udid] }

    private func finished(_ udid: String) {
        running[udid] = nil
    }
}

/// Simulators with work in progress (a build or test job, or a live view someone is watching).
/// Idle shutdown leaves these alone however long ago a tool last touched them.
public actor SimulatorActivity {
    private var holds: [String: Int] = [:]

    public init() {}

    public var busy: Set<String> { Set(holds.keys) }

    public func begin(_ udid: String) { holds[udid, default: 0] += 1 }

    public func end(_ udid: String) {
        guard let count = holds[udid] else { return }
        holds[udid] = count > 1 ? count - 1 : nil
    }
}

/// Decides which idle simulators to shut down. Pure logic so it can be unit tested anywhere.
public enum IdleSimulators {
    public enum Action: Equatable, Sendable {
        /// Shut it down (which also ends its reservation).
        case shutdown(String)
        /// Keep it booted as a spare, but free it for other work.
        case unreserve(String)
    }

    /// Booted simulators minirun has used (they have a claim), that aren't busy, and that haven't
    /// been used for `idleAfter` are shut down. If that would leave nothing booted, the most recently
    /// used one stays up with its reservation released, so the next session doesn't wait for a boot.
    /// Simulators minirun never touched (booted by hand, say) are left alone.
    public static func plan(
        booted: [XcodeParsing.SimDevice],
        claims: [String: SimulatorClaim],
        busy: Set<String>,
        idleAfter: TimeInterval,
        now: Date = Date()
    ) -> [Action] {
        guard idleAfter > 0 else { return [] }
        let idle = booted
            .filter { device in
                guard !busy.contains(device.udid), let claim = claims[device.udid] else { return false }
                return now.timeIntervalSince(claim.updatedAt) >= idleAfter
            }
            .sorted { claims[$0.udid]!.updatedAt > claims[$1.udid]!.updatedAt }
        guard let newest = idle.first else { return [] }
        var actions: [Action] = []
        var shut = idle
        if idle.count == booted.count {
            shut.removeFirst()
            if claims[newest.udid]?.label != nil { actions.append(.unreserve(newest.udid)) }
        }
        return actions + shut.map { .shutdown($0.udid) }
    }
}

/// What's left of the last session when a simulator passes to another repo. Its app, the
/// permissions granted to it and the keychain would otherwise carry over into the next one.
/// Clearing them takes about a second, against a shutdown and boot for `simctl erase`.
public enum SimulatorHandOver {
    public struct Cleanup: Equatable, Sendable {
        /// The app to uninstall, if minirun knows which one was put there.
        public let bundleID: String?
        /// Who the simulator was for.
        public let from: String?
    }

    /// The repository part of a workspace label: "owner/app@branch" → "owner/app".
    public static func repo(_ label: String) -> String {
        label.split(separator: "@", maxSplits: 1).first.map(String.init) ?? label
    }

    /// What to clear when `workspace` takes a simulator whose claim was `previous`. Nothing when
    /// it stays with the same repository, so switching branches keeps the app's data, and nothing
    /// for a simulator minirun knows no session on.
    public static func cleanup(previous: SimulatorClaim?, to workspace: String) -> Cleanup? {
        guard let previous else { return nil }
        let owner = previous.label ?? previous.lastLabel
        if let owner, repo(owner) == repo(workspace) { return nil }
        if owner == nil && previous.bundleID == nil { return nil }
        return Cleanup(bundleID: previous.bundleID, from: owner)
    }
}
