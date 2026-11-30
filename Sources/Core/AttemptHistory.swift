import Foundation

/// Offer memory: what a previous run was asked to change, so an upgrade that
/// changes nothing is only ever attempted once.
///
/// The complement to the identity check in `UpdatesViewController.isNoChange`.
/// That one catches the offers that are visibly pointless — 2.0.90.141 →
/// 2.0.90.141. This one catches the offers that *look* real and turn out not to
/// be: the manager reports two different versions, does the work, says it
/// succeeded, and the installed version hasn't moved. nvidia-geforce-now did
/// that for weeks (cask version ahead of the unversioned download it points
/// at); an App Store entry stuck on a build Apple no longer serves does the
/// same. Nothing about it is specific to one manager, so it is remembered for
/// all of them.
///
/// The rule: record `from → to` for every attempt that wasn't a failure. If a
/// later scan offers the *same* `from → to` again, the earlier attempt
/// demonstrably achieved nothing, and the item is not offered a second time.
/// Either version changing invalidates the record on its own — which is what
/// makes this self-healing rather than a permanent blocklist.
///
/// Why failures are not recorded here: a failed install is remembered by
/// `History`, which brings the row back flagged and unticked. That is the right
/// answer for a download that broke, because retrying may well work. This store
/// is for the opposite case — the attempt worked and was still useless.
enum AttemptHistory {
    struct Attempt: Codable {
        /// Installed version at the time of the attempt.
        var from: String
        /// Version the manager offered.
        var to: String
        /// When this offer was last attempted.
        var when: Date
        /// How often this same offer has now been tried.
        var tries: Int
    }

    /// How long an ineffective offer stays suppressed before one retry is let
    /// through.
    ///
    /// Not a permanent block, because the one thing that makes these offers
    /// ineffective — a declared version that runs ahead of the artifact behind
    /// an unversioned URL — is also fixed without either version changing. The
    /// vendor ships the build the cask has been claiming all along and the
    /// upgrade starts working, with nothing in the offer to signal it. So the
    /// list stays quiet for a fortnight and then tries once more.
    static let retryAfter: TimeInterval = 14 * 24 * 60 * 60

    /// Directory holding the store. A var so a test can point it at a temp dir
    /// instead of the real Application Support folder.
    static var directory: String = AppPaths.state

    private static var path: String { directory + "/attempts.json" }

    /// Key is "<toolID>\u{1}<token>" — \u{1} can't occur in either half.
    private static func key(_ toolID: String, _ token: String) -> String {
        "\(toolID)\u{1}\(token)"
    }

    /// In-memory mirror: a scan asks about every item it found, and that must
    /// not be one file read per row.
    private static var cache: [String: Attempt]?

    private static func load() -> [String: Attempt] {
        if let c = cache { return c }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = FileManager.default.contents(atPath: path) ?? Data()
        let loaded = (try? decoder.decode([String: Attempt].self, from: data)) ?? [:]
        cache = loaded
        return loaded
    }

    /// Entries this old can no longer hold anything back, and most of them
    /// never did — a package that updates cleanly every month leaves one behind
    /// each time. Dropped generously late rather than at `retryAfter`, so an
    /// offer that comes back after its retry still knows it has been tried
    /// before and can say how often.
    private static let forgetAfter: TimeInterval = 4 * retryAfter

    private static func save(_ map: [String: Attempt]) {
        var map = map
        let cutoff = Date().addingTimeInterval(-forgetAfter)
        map = map.filter { $0.value.when > cutoff }
        cache = map
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(map) else { return }
        if directory == AppPaths.state { AppPaths.ensure() }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// Versions arrive from a dozen CLIs with assorted padding; compare them
    /// the way they were printed, minus the whitespace.
    private static func clean(_ s: String?) -> String {
        s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Note that this item was asked to go `from` → `to`. Call it for attempts
    /// that did not fail; a failure belongs in `History` instead.
    ///
    /// An offer with an unknown or unchanged version is not recorded: there is
    /// nothing to compare a later offer against, and an identical pair is
    /// already filtered before any attempt happens.
    static func record(tool: String, token: String, from: String?, to: String?,
                       when: Date = Date()) {
        let f = clean(from), t = clean(to)
        guard !f.isEmpty, !t.isEmpty, f != t else { return }
        var map = load()
        let k = key(tool, token)
        if let prior = map[k], prior.from == f, prior.to == t {
            map[k] = Attempt(from: f, to: t, when: when, tries: prior.tries + 1)
        } else {
            map[k] = Attempt(from: f, to: t, when: when, tries: 1)
        }
        save(map)
    }

    /// The remembered attempt for this item, whatever it was about.
    static func lastAttempt(tool: String, token: String) -> Attempt? {
        load()[key(tool, token)]
    }

    /// The attempt proving this exact offer achieves nothing — or nil if the
    /// offer is new, has changed on either side, or is due for its retry.
    static func ineffective(tool: String, token: String, from: String?, to: String?,
                            now: Date = Date()) -> Attempt? {
        let f = clean(from), t = clean(to)
        guard !f.isEmpty, !t.isEmpty,
              let a = load()[key(tool, token)],
              a.from == f, a.to == t,
              now.timeIntervalSince(a.when) < retryAfter
        else { return nil }
        return a
    }

    /// Forget one item — the user's "try it anyway".
    static func clear(tool: String, token: String) {
        var map = load()
        guard map.removeValue(forKey: key(tool, token)) != nil else { return }
        save(map)
    }

    static func clearAll() { save([:]) }

    /// How many items are currently held back.
    static func suppressedCount(now: Date = Date()) -> Int {
        load().values.filter { now.timeIntervalSince($0.when) < retryAfter }.count
    }

    /// "tried twice, last 3 days ago" — the reason, in the console and the
    /// Status column.
    static func noteText(for attempt: Attempt) -> String {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .full
        let ago = fmt.localizedString(for: attempt.when, relativeTo: Date())
        let count: String
        switch attempt.tries {
        case 1:  count = "tried once"
        case 2:  count = "tried twice"
        default: count = "tried \(attempt.tries) times"
        }
        return "\(count), last \(ago)"
    }
}
