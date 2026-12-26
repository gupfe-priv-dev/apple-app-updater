import Foundation

/// Unmanaged apps that ship a Sparkle appcast (SUFeedURL). Feeds are checked at
/// install time (no cheap dry-run). Native port of sparkle.py: parses the
/// appcast, compares versions, and installs DMG/ZIP/PKG updates.
struct SparkleTool: Tool {
    let id = "sparkle"
    let title = "Sparkle updates (unmanaged apps)"
    func isAvailable() -> Bool { true }

    /// Every tracked Sparkle app with its installed version and feed.
    private func trackedApps() -> [(name: String, display: String, feed: String, installed: String)] {
        Registry.load()
            .sorted(by: { $0.key < $1.key })
            .compactMap { name, entry in
                guard entry.manager == "sparkle",
                      let feed = entry.feed_url, !feed.isEmpty else { return nil }
                let installed = Plist.value("/Applications/\(name)/Contents/Info.plist",
                                            "CFBundleShortVersionString") ?? "?"
                return (name, name.removingSuffix(".app"), feed, installed)
            }
    }

    /// Sparkle feeds are just XML over HTTP, so a scan is a real scan — fetch
    /// each appcast and compare. (This used to report "unknown, checked on
    /// install", which cost the table a row that couldn't say anything.)
    func scan(_ ctx: RunContext) async -> ScanResult {
        AppPaths.ensure()
        let apps = trackedApps()
        guard !apps.isEmpty else { return .upToDate }

        var items: [UpdateItem] = []
        for app in apps {
            guard let (latest, _) = await Appcast.fetch(app.feed) else {
                // Never let an unreachable feed read as "up to date".
                ctx.line("✗ \(app.display): feed unreachable")
                continue
            }
            if Version.sortV(latest, app.installed) == 1 {
                items.append(UpdateItem(app.display, token: app.name,
                                        current: app.installed, latest: latest))
            }
        }
        return .from(items)
    }

    var supportsTargetedInstall: Bool { true }

    func install(_ ctx: RunContext) async -> InstallOutcome {
        await upgrade(ctx, only: nil)
    }

    func install(_ ctx: RunContext, only items: [UpdateItem]) async -> InstallOutcome {
        await upgrade(ctx, only: Set(items.map { $0.token }))
    }

    /// `only` holds app bundle names ("Amphetamine Enhancer.app"); nil = all.
    private func upgrade(_ ctx: RunContext, only: Set<String>?) async -> InstallOutcome {
        AppPaths.ensure()
        var registry = Registry.load()
        var checked = 0
        var failed: [String] = []

        for app in trackedApps() {
            if let only = only, !only.contains(app.name) { continue }
            checked += 1
            let (name, display, feed, installedVer) = (app.name, app.display, app.feed, app.installed)
            ctx.itemStarted(name)
            // Every exit below is either a failure recorded in `failed` or a
            // success; read the verdict once the iteration is over.
            defer { ctx.itemFinished(name, ok: !failed.contains(name)) }

            guard let (latest, url) = await Appcast.fetch(feed) else {
                ctx.line("✗ \(display): feed unreachable")
                failed.append(name)
                continue
            }
            // newer iff latest sorts strictly after installed
            if Version.sortV(latest, installedVer) != 1 {
                ctx.line("✓ \(display) \(installedVer)")
                continue
            }
            ctx.line("↑ \(display): \(installedVer) → \(latest)")
            guard let url = url else {
                ctx.line("  no download URL — skipping")
                failed.append(name)
                continue
            }
            if await install(url: url, newVersion: latest, ctx: ctx) {
                registry[name]?.last_version = latest
                Registry.save(registry)
            } else {
                failed.append(name)
            }
        }
        if checked == 0 { ctx.line("✓ No Sparkle apps tracked") }
        return .partial(failed)
    }

    /// Download + install one Sparkle update. Returns true on success.
    private func install(url: String, newVersion: String, ctx: RunContext) async -> Bool {
        let ext = (url.components(separatedBy: "?").first ?? url)
            .components(separatedBy: ".").last?.lowercased() ?? ""
        let tmp = NSTemporaryDirectory() + "ua-sparkle-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let pkg = "\(tmp)/update.\(ext)"

        ctx.line("  Downloading...")
        if await ctx.run(["curl", "-L", "--progress-bar", "-o", pkg, url]) != 0 {
            ctx.line("  ✗ download failed"); return false
        }

        switch ext {
        case "dmg":
            let r = Shell.capture(["hdiutil", "attach", pkg, "-nobrowse", "-quiet"])
            guard r.status == 0, let vol = r.out.split(separator: "\n").last?
                    .components(separatedBy: "\t").last, !vol.isEmpty else {
                ctx.line("  ✗ mount failed"); return false
            }
            defer { _ = Shell.capture(["hdiutil", "detach", vol, "-quiet"]) }
            guard let app = Self.findApp(in: vol, maxdepth: 2) else { ctx.line("  ✗ no .app in DMG"); return false }
            return replaceApp(from: app, newVersion: newVersion, ctx: ctx)

        case "zip":
            let ex = "\(tmp)/x"
            if Shell.capture(["unzip", "-q", pkg, "-d", ex]).status != 0 { ctx.line("  ✗ unzip failed"); return false }
            guard let app = Self.findApp(in: ex, maxdepth: 3) else { ctx.line("  ✗ no .app in ZIP"); return false }
            return replaceApp(from: app, newVersion: newVersion, ctx: ctx)

        case "pkg":
            if await ctx.run(["sudo", "installer", "-pkg", pkg, "-target", "/"]) == 0 {
                ctx.line("  ✓ updated to \(newVersion) (pkg)"); return true
            }
            return false

        default:
            ctx.line("  ✗ unknown format: .\(ext)"); return false
        }
    }

    /// First real app bundle in an unpacked archive or mounted image.
    ///
    /// Zips made on a Mac can carry a __MACOSX folder that mirrors the archive:
    /// "._Foo.app" (a small metadata file) and even a "Foo.app" folder without an
    /// app in it. find returns entries in no particular order, so either could
    /// come first — "._AppCleaner.app" was copied to /Applications and reported
    /// as a successful update. Found bundles are pruned too, so a helper app
    /// inside one is never mistaken for the app itself.
    static func findApp(in dir: String, maxdepth: Int) -> String? {
        let r = Shell.capture(["find", dir, "-maxdepth", "\(maxdepth)",
                               "(", "-name", "__MACOSX", "-o", "-name", "._*", ")", "-prune",
                               "-o", "-type", "d", "-name", "*.app", "-print", "-prune"])
        return r.out.split(separator: "\n").first.map(String.init)
    }

    private func replaceApp(from app: String, newVersion: String, ctx: RunContext) -> Bool {
        let dest = "/Applications/" + (app as NSString).lastPathComponent
        _ = Shell.capture(["rm", "-rf", dest])
        if Shell.capture(["cp", "-R", app, "/Applications/"]).status != 0 {
            ctx.line("  ✗ copy failed"); return false
        }
        ctx.line("  ✓ updated to \(newVersion)")
        return true
    }
}

/// Minimal Sparkle appcast parser. Namespaces are left unprocessed so we match
/// the qualified "sparkle:…" names directly — covering both the http:// and
/// https:// Sparkle namespace variants (both use the "sparkle" prefix).
final class Appcast: NSObject, XMLParserDelegate {
    /// Returns (best version, download URL) or nil if unreachable/unparseable.
    ///
    /// Async rather than semaphore-blocking: tools run on the main actor, and a
    /// blocking wait here froze the whole UI for up to 12s per tracked app.
    static func fetch(_ feedURL: String) async -> (String, String?)? {
        guard let url = URL(string: feedURL) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Sparkle/2.0", forHTTPHeaderField: "User-Agent")
        let payload: Data? = await withCheckedContinuation { cont in
            URLSession.shared.dataTask(with: req) { d, _, _ in
                cont.resume(returning: d)
            }.resume()
        }
        guard let data = payload else { return nil }

        let p = Appcast()
        let parser = XMLParser(data: data)
        parser.delegate = p
        guard parser.parse(), let v = p.bestVersion else { return nil }
        return (v, p.bestURL)
    }

    private var bestVersion: String?
    private var bestURL: String?
    // current <item> state
    private var inItem = false
    /// Inside <sparkle:deltas>. Its enclosures are binary patches against one
    /// specific older build, not something we can install — and they follow the
    /// full archive, so reading them would overwrite its URL.
    private var inDeltas = false
    private var encURL: String?
    private var encShort: String?, encVersion: String?
    private var childShort: String?, childVersion: String?
    private var capturing: String?      // which child element we're reading chars into

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attrs: [String: String]) {
        let n = qName ?? name
        switch n {
        case "item":
            inItem = true; inDeltas = false; encURL = nil; encShort = nil; encVersion = nil
            childShort = nil; childVersion = nil
        case "sparkle:deltas":
            inDeltas = true
        case "enclosure" where !inDeltas:
            encURL = attrs["url"]
            encShort = attrs["sparkle:shortVersionString"]
            encVersion = attrs["sparkle:version"]
        case "sparkle:shortVersionString": capturing = "short"
        case "sparkle:version":            capturing = "version"
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem, let c = capturing else { return }
        let t = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if c == "short" { childShort = (childShort ?? "") + t } else { childVersion = (childVersion ?? "") + t }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let n = qName ?? name
        if n == "sparkle:shortVersionString" || n == "sparkle:version" { capturing = nil; return }
        if n == "sparkle:deltas" { inDeltas = false; return }
        guard n == "item" else { return }
        inItem = false
        let ver = childShort ?? childVersion ?? encShort ?? encVersion
        guard let v = ver, let u = encURL else { return }
        // keep the highest version seen
        if bestVersion == nil || Version.sortV(v, bestVersion!) == 1 {
            bestVersion = v; bestURL = u
        }
    }
}
