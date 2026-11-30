import Foundation
import AppKit

/// Homebrew casks — full path: drift recovery for interrupted installs, the
/// greedy upgrade (with download-spinner frames filtered out), stuck-cask
/// detection, quarantine stripping, and cleanup with stuck-keg recovery.
/// Native port of update-all.sh's cask section.
struct BrewCasksTool: Tool {
    let id = "brew-casks"
    let title = "Homebrew — casks"
    func isAvailable() -> Bool { commandExists("brew") }

    func scan(_ ctx: RunContext) async -> ScanResult {
        await BrewTapTrust.ensure(ctx)
        // --verbose adds the version delta: "token (cur) != latest".
        let r = await ctx.capture(["brew", "outdated", "--cask", "--greedy", "--verbose"])
        let lines = r.output.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let (tokenLines, noise) = lines.reduce(into: ([String](), [String]())) { acc, line in
            let first = line.split(separator: " ").first.map(String.init) ?? line
            if Self.isCaskToken(first) { acc.0.append(line) } else { acc.1.append(line) }
        }
        // Don't swallow it: brew is reporting a real problem with a tap, it just
        // isn't a package.
        if !noise.isEmpty {
            ctx.line("")
            ctx.line("ℹ brew printed a message that isn't a package (ignored here):")
            for n in noise.prefix(4) { ctx.line("   \(n)") }
        }
        let parsed = tokenLines.compactMap(parseOutdatedLine)
        // Drop "installer manual" casks (e.g. battle-net): brew lists them as
        // outdated under --greedy but refuses to upgrade them, so they'd show
        // a perpetual "update available" that Apply Updates can never clear.
        let manual = await manualInstallerCasks(parsed.map { $0.token }, ctx)
        let items = parsed.filter { !manual.contains($0.token) }
            .map { UpdateItem($0.token, current: $0.cur, latest: $0.latest) }
        return .from(items)
    }

    /// A cask token: lowercase, optionally tap-qualified. Anything else on a
    /// line of `brew outdated` output is not a package.
    ///
    /// ProcessRunner merges stderr into stdout, and a cask calling a deprecated
    /// API makes brew print a multi-line warning there. Taking the first word of
    /// every line turned "Warning:", "Please" and a tap path into three
    /// packages — which the table showed with no version, and which the upgrade
    /// path would have handed straight to `brew upgrade --cask`.
    private static let caskTokenPattern = try! NSRegularExpression(
        pattern: "^[a-z0-9][a-z0-9@._+-]*(/[a-z0-9][a-z0-9@._+-]*){0,2}$")

    static func isCaskToken(_ s: String) -> Bool {
        caskTokenPattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Parse a `brew outdated --verbose` line: "token (cur) != latest".
    /// Cask versions can carry a ",<hash>" metadata suffix — trimmed for display.
    private func parseOutdatedLine(_ line: String) -> (token: String, cur: String?, latest: String?)? {
        let fields = line.split(separator: " ").map(String.init)
        guard let token = fields.first else { return nil }
        func display(_ v: String) -> String { String(v.split(separator: ",").first ?? Substring(v)) }
        var cur: String?
        if fields.count >= 2, fields[1].hasPrefix("("), fields[1].hasSuffix(")") {
            cur = display(String(fields[1].dropFirst().dropLast()))
        }
        var latest: String?
        if let op = fields.firstIndex(where: { $0 == "!=" || $0 == "<" || $0 == ">" }),
           op + 1 < fields.count {
            latest = display(fields[op + 1])
        }
        return (token, cur, latest)
    }

    /// Of the given cask tokens, which are `installer manual` (brew can't
    /// auto-upgrade them — they're user-driven installs)?
    private func manualInstallerCasks(_ tokens: [String], _ ctx: RunContext) async -> Set<String> {
        guard !tokens.isEmpty else { return [] }
        let r = await ctx.capture(["brew", "info", "--cask", "--json=v2"] + tokens)
        guard let data = r.output.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = obj["casks"] as? [[String: Any]] else { return [] }
        var manual = Set<String>()
        for c in casks {
            guard let token = c["token"] as? String else { continue }
            for art in (c["artifacts"] as? [[String: Any]]) ?? [] {
                for inst in (art["installer"] as? [Any]) ?? [] {
                    if let d = inst as? [String: Any], d["manual"] != nil { manual.insert(token) }
                }
            }
        }
        return manual
    }

    var supportsTargetedInstall: Bool { true }

    func install(_ ctx: RunContext) async -> InstallOutcome {
        await upgrade(ctx, only: nil)
    }

    func install(_ ctx: RunContext, only items: [UpdateItem]) async -> InstallOutcome {
        await upgrade(ctx, only: Set(items.map { $0.token }))
    }

    /// `only` nil → every outdated cask; otherwise the intersection with it.
    private func upgrade(_ ctx: RunContext, only: Set<String>?) async -> InstallOutcome {
        await restoreDriftedCasks(ctx, only: only)
        // Quit apps that are about to be replaced while open (updating a running
        // app can leave it glitchy until restart). Relaunched after the upgrade.
        let running = await quitRunningApps(ctx, only: only)
        let relaunch = running.relaunch

        // Which casks are actually outdated (greedy), minus manual-installer
        // casks brew won't auto-upgrade anyway.
        let outdated = await ctx.capture(["brew", "outdated", "--cask", "--greedy", "--quiet"])
        var tokens = outdated.output.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && Self.isCaskToken($0) }
        if let only = only { tokens = tokens.filter { only.contains($0) } }
        let manual = await manualInstallerCasks(tokens, ctx)
        tokens = tokens.filter { !manual.contains($0) }
        let skipped = Array(running.skip).sorted()
        tokens = tokens.filter { !running.skip.contains($0) }

        // Disabled casks are never "outdated", so we won't try to upgrade them —
        // but still offer to remove the dead ones. A --dry-run surfaces the
        // "disabled" warnings without downloading anything. Skipped on a
        // targeted run: the user picked specific rows and shouldn't be asked
        // about unrelated casks they didn't select.
        if only == nil {
            let dry = await ctx.capture(["/bin/sh", "-c",
                                         "brew upgrade --cask --greedy --dry-run 2>&1"])
            await handleDisabledCasks(in: dry.output, ctx)
        }

        if tokens.isEmpty {
            // "up to date" would be a lie when the only reason there's nothing
            // left is that the user skipped it.
            ctx.line(skipped.isEmpty
                     ? "✓ All casks up to date"
                     : "✓ Nothing left to update — \(skipped.count) skipped this run")
            await stripQuarantine(ctx)
            await cleanup(ctx)
            await relaunchApps(relaunch, ctx)
            return InstallOutcome(.ok, nil, skippedItems: skipped)
        }

        // Upgrade each cask on its OWN command. brew's batch upgrade prefetches
        // every download first and aborts the whole run if any single one fails
        // (e.g. makemkv's host was unreachable) — so one bad cask took down all
        // the others. Per-cask isolates failures. Sequential downloads
        // (concurrency=1) keep a single \r-updated progress line. tee -a to one
        // log so the stuck-cask detector still sees everything.
        let log = NSTemporaryDirectory() + "ua-cask-\(UUID().uuidString).log"
        var failed: [String] = []
        for token in tokens {
            ctx.line("")
            ctx.line("==> Upgrading \(token)")
            ctx.itemStarted(token)
            // pipefail, and bash rather than sh to guarantee it: without it the
            // pipeline's status is tee's, which is always 0, so a cask whose
            // download failed was reported as upgraded. That's how a LibreOffice
            // download returning HTTP 500 still ended the run as "✓ done".
            let cmd = "set -o pipefail; brew upgrade --cask --greedy '\(token)' 2>&1 | tee -a '\(log)'"
            let status = await ctx.run(["/bin/bash", "-c", cmd],
                                       env: BrewEnv.download())
            if status != 0 { failed.append(token) }
            ctx.itemFinished(token, ok: status == 0)
        }
        let logText = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(atPath: log)

        // Second opinion, independent of exit codes: brew names the cask it
        // couldn't fetch. Belt and braces, because a tool reporting success for
        // work it didn't do is the worst failure this app can have.
        for token in tokens where !failed.contains(token) {
            if logText.contains("Download failed on Cask '\(token)'")
                || logText.contains("Error: \(token): ") {
                failed.append(token)
            }
        }

        await handleStuckCasks(in: logText, ctx)
        await stripQuarantine(ctx)
        await cleanup(ctx)
        await relaunchApps(relaunch, ctx)

        // Third opinion, and the one that decides: is it still outdated?
        //
        // Asked here, after handleStuckCasks, on purpose. That step can repair a
        // cask that failed above — 'Stale install detected → Reinstall now?' —
        // and asking before it meant a successful recovery was still printed
        // under 'failed to upgrade' and flagged for next time.
        //
        // When the *previous* bundle brew wants to remove is already gone, it
        // prints "Error: gimp: It seems the App source … is not there", exits
        // non-zero — and installs the new version regardless. Its exit code
        // reports the complaint, not the outcome, and the pattern above matches
        // that very line. GIMP 3.2.6 was on disk and up to date while this app
        // recorded it as failed and flagged it for next time. A cask brew no
        // longer lists as outdated was upgraded, whatever it said on the way.
        var unsettled: [String] = []
        var statuses: [String: String] = [:]
        if !ctx.isCancelled {
            let after = await ctx.capture(["brew", "outdated", "--cask", "--greedy", "--quiet"]).output
            let stillOutdated = Set(after.split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { Self.isCaskToken($0) })

            // The mirror image of the rescue below: brew said the upgrade
            // worked, and the cask is outdated anyway. That happens when a cask
            // points at an unversioned URL and its declared version runs ahead
            // of the binary actually served — nvidia-geforce-now claimed
            // 2.0.90.141 while GeForceNOW-release.dmg held 2.0.90.138. brew
            // compares the installed bundle against the cask version, so each
            // run reinstalls the same build and finds it outdated again. The
            // loop cannot converge, and reporting "✓ done" every time taught
            // the user to distrust the whole list.
            for token in tokens where !failed.contains(token) && stillOutdated.contains(token) {
                unsettled.append(token)
                let detail = await Self.versionMismatch(token, ctx)
                ctx.line("")
                if let d = detail {
                    ctx.line("⚠ \(token): installed \(d.actual), but the cask says \(d.latest).")
                    ctx.line("  The download it points at ships \(d.actual), so brew will keep")
                    ctx.line("  offering this upgrade and keep reinstalling the same build.")
                    statuses[token] = "◷ cask ships \(d.actual)"
                } else {
                    ctx.line("⚠ \(token): upgraded, yet brew still lists it as outdated.")
                    ctx.line("  It will be offered again on every run.")
                    statuses[token] = "◷ won't settle"
                }
                ctx.line("  This is the cask's problem, not yours — nothing here can fix it.")
                // No question to answer. Asking the user to hide it put the
                // decision on them every single run, and hiding is the wrong
                // instrument anyway: a hidden cask stays hidden after the cask
                // is fixed. The attempt is recorded instead, which holds this
                // one offer back and lets any changed offer straight through.
                ctx.line("  Recorded — this exact upgrade won't be offered again for a week,")
                ctx.line("  and longer each time a retry changes nothing either.")
            }
        }

        if !failed.isEmpty, !ctx.isCancelled {
            let after = await ctx.capture(["brew", "outdated", "--cask", "--greedy", "--quiet"]).output
            let stillOutdated = Set(after.split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { Self.isCaskToken($0) })
            let finished = failed.filter { !stillOutdated.contains($0) }
            if !finished.isEmpty {
                failed.removeAll { finished.contains($0) }
                ctx.line("")
                ctx.line("ℹ brew complained but the upgrade went through: \(finished.joined(separator: ", "))")
                ctx.line("  Usually the previous copy was already gone. It's current now.")
            }
        }

        // Stopped, not failed. brew dies on SIGINT with a failure status like
        // any other error, so without this the run ends by claiming the cask
        // failed and will come back flagged — neither of which is true.
        if ctx.isCancelled {
            ctx.line("")
            ctx.line("■ Stopped before finishing. Nothing was flagged — the next scan")
            ctx.line("  works out what is still outdated.")
            return failed.isEmpty ? .ok : .failed("stopped")
        }

        if !failed.isEmpty {
            let succeeded = tokens.count - failed.count
            ctx.line("")
            // Only claim others went fine when some actually did — this said
            // "the rest upgraded fine" even when the failure was the only cask
            // attempted.
            ctx.line(succeeded > 0
                ? "⚠ \(failed.count) of \(tokens.count) casks failed; the other \(succeeded) upgraded fine:"
                : "⚠ \(failed.count == 1 ? "This cask" : "Every cask") failed to upgrade:")
            for t in failed { ctx.line("   • \(t)") }
            // And don't promise an automatic retry: a failure is remembered, so
            // the row comes back flagged and unticked rather than running again
            // on its own.
            ctx.line("  Often transient (a download that didn't complete) or a deprecated cask.")
            ctx.line("  It'll be listed again next scan, flagged and unticked — tick it to retry.")

            // A cask has one URL and no mirror list, so a slow host can't be
            // routed around — only waited for or given up on. When the failure
            // was specifically a download, say which knob decides that. The
            // wording stays honest: we know the download failed, not that the
            // stall guard is what stopped it, since brew reports both the same
            // way.
            let downloadFailed = failed.contains { logText.contains("Download failed on Cask '\($0)'") }
            if downloadFailed, let tip = downloadTip(for: failed, log: logText) {
                Tips.postAsync(tip)
            }
        }
        // Only a hard failure if EVERY cask failed; a partial failure still
        // applied the others, so don't flag the whole section red.
        if failed.count == tokens.count {
            return InstallOutcome(.failed,
                tokens.count == 1
                    ? "\(failed[0]) failed to upgrade"
                    : "all \(tokens.count) cask upgrades failed: \(failed.joined(separator: ", "))",
                failedItems: failed, skippedItems: skipped,
                ineffectiveItems: unsettled, itemStatuses: statuses)
        }
        // A cask that can't settle is neither updated nor failed: brew did what
        // it was asked, the result just isn't what the cask promised. Reported
        // as ineffective rather than skipped — it keeps the row honest, keeps it
        // out of the success history, which would otherwise record a win on
        // every single run, and is what the offer memory keys on.
        return InstallOutcome(.ok, nil, failedItems: failed, skippedItems: skipped,
                              ineffectiveItems: unsettled, itemStatuses: statuses)
    }

    // MARK: running apps ──────────────────────────────────────────────────

    /// Apps a pending cask upgrade would replace while they're open. Updating a
    /// running app — especially a Chromium browser, which loads resources lazily
    /// from its bundle — can break the live instance until it's relaunched. So
    /// we offer to quit them cleanly first; the returned names are relaunched
    /// once the upgrade finishes.
    private func quitRunningApps(_ ctx: RunContext, only: Set<String>?) async -> RunningApps {
        let outdated = await ctx.capture(["brew", "outdated", "--cask", "--greedy", "--quiet"])
        var tokens = outdated.output.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && Self.isCaskToken($0) }
        if let only = only { tokens = tokens.filter { only.contains($0) } }
        // manual-installer casks (e.g. battle-net) won't actually be upgraded,
        // so don't bother asking the user to quit them.
        let manual = await manualInstallerCasks(tokens, ctx)
        tokens = tokens.filter { !manual.contains($0) }
        guard !tokens.isEmpty else { return RunningApps() }

        let appsByToken = await caskAppArtifacts(tokens, ctx)
        let running = runningAppBundleNames()
        var openApps = Set<String>()                          // "Brave Browser.app"
        for (_, apps) in appsByToken {
            for app in apps where running.contains(app) { openApps.insert(app) }
        }
        let display = openApps.map { $0.removingSuffix(".app") }.sorted()
        guard !display.isEmpty else { return RunningApps() }

        ctx.line("")
        ctx.line("⚠ These apps are open and about to be updated:")
        for d in display { ctx.line("   • \(d)") }
        ctx.line("  Updating an app while it's running can leave it glitchy until you")
        ctx.line("  restart it. Best to quit them first — they'll reopen after updating.")

        // Three answers, not two. "Update anyway" leaves a live app running on a
        // replaced bundle, and quitting is not always acceptable either — the
        // app being updated may be the one you are working in. Leaving it for
        // the next run is the honest third option, and costs nothing: the cask
        // stays listed.
        let choice = await ctx.choose(
            "\(display.count) app(s) about to be updated are open: "
            + "\(display.joined(separator: ", "))",
            ["Quit and Relaunch", "Skip These This Run", "Update Anyway"])

        // Tokens whose app is one of the open ones — what "skip" applies to.
        let openTokens = Set(appsByToken
            .filter { _, apps in apps.contains { openApps.contains($0) } }
            .map { $0.key })

        switch choice {
        case 1:
            ctx.line("⊘ Skipped this run: \(openTokens.sorted().joined(separator: ", "))")
            ctx.line("  Still listed — they'll be offered again next scan.")
            return RunningApps(skip: openTokens)
        case 2:
            ctx.line("⊘ Left open — restart any that misbehave after the update.")
            return RunningApps()
        default:
            var quit: [String] = []
            for app in display {
                ctx.line("⏻ Quitting \(app)…")
                _ = await ctx.capture(["osascript", "-e", "tell application \"\(app)\" to quit"])
                if await waitForQuit(app) { quit.append(app) }
                else { ctx.line("   (\(app) didn't quit — updating in place; restart it if needed)") }
            }
            return RunningApps(relaunch: quit)
        }
    }

    /// What to do about casks whose app is currently open.
    private struct RunningApps {
        var relaunch: [String] = []     // quit, and reopen when the upgrade ends
        var skip: Set<String> = []      // leave for the next run
    }

    /// token → app-bundle names it installs, from the cask's `app` artifacts.
    private func caskAppArtifacts(_ tokens: [String], _ ctx: RunContext) async -> [String: [String]] {
        guard !tokens.isEmpty else { return [:] }
        let r = await ctx.capture(["brew", "info", "--cask", "--json=v2"] + tokens)
        guard let data = r.output.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let casks = obj["casks"] as? [[String: Any]] else { return [:] }
        var map: [String: [String]] = [:]
        for c in casks {
            guard let token = c["token"] as? String else { continue }
            var apps: [String] = []
            for art in (c["artifacts"] as? [[String: Any]]) ?? [] {
                // an "app" artifact is a list whose first element is the bundle
                // name (later elements may carry a {target:…} rename dict).
                for entry in (art["app"] as? [Any]) ?? [] {
                    if let name = entry as? String, name.hasSuffix(".app") { apps.append(name) }
                }
            }
            if !apps.isEmpty { map[token] = apps }
        }
        return map
    }

    /// Bundle names ("Brave Browser.app") of every currently-running app.
    private func runningAppBundleNames() -> Set<String> {
        var names = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let comp = app.bundleURL?.lastPathComponent { names.insert(comp) }
        }
        return names
    }

    /// Poll until the named app has terminated (or timeout). `name` is the
    /// display name without ".app".
    private func waitForQuit(_ name: String, timeout: Double = 6) async -> Bool {
        let bundle = name + ".app"
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if !runningAppBundleNames().contains(bundle) { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return !runningAppBundleNames().contains(bundle)
    }

    /// What the cask promises versus what is actually on disk afterwards.
    /// Returns nil when either can't be read, so the caller falls back to a
    /// plainer message rather than inventing numbers.
    private static func versionMismatch(_ token: String, _ ctx: RunContext)
        async -> (latest: String, actual: String)? {
        let json = await ctx.capture(["brew", "info", "--cask", "--json=v2", token]).output
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cask = (root["casks"] as? [[String: Any]])?.first,
              let latest = cask["version"] as? String else { return nil }

        // The App artifact names the bundle; without it we don't know what to
        // read on disk.
        var appName: String?
        for artifact in (cask["artifacts"] as? [[String: Any]] ?? []) {
            if let apps = artifact["app"] as? [Any], let first = apps.first as? String {
                appName = first
                break
            }
        }
        guard let appName,
              let actual = Plist.value("/Applications/\(appName)/Contents/Info.plist",
                                       "CFBundleShortVersionString"),
              actual != latest else { return nil }
        return (latest, actual)
    }

    /// Reopen the apps we quit before upgrading.
    private func relaunchApps(_ names: [String], _ ctx: RunContext) async {
        guard !names.isEmpty else { return }
        ctx.line("")
        for name in names {
            ctx.line("↻ Relaunching \(name)…")
            _ = await ctx.capture(["open", "-a", name])
        }
    }

    // MARK: disabled casks ────────────────────────────────────────────────

    /// A cask brew has *disabled* (its upstream source is gone) can never be
    /// upgraded — brew just prints a "Deprecated or disabled package" warning
    /// on every run. The local app still works but is frozen; often a
    /// replacement now lives elsewhere (e.g. the Mac App Store). Detect these
    /// from the upgrade log and offer to remove the dead brew cask.
    private func handleDisabledCasks(in log: String, _ ctx: RunContext) async {
        var disabled = Set<String>()
        for raw in log.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // trailer rows: "send-to-kindle (disabled)"
            if line.hasSuffix("(disabled)") {
                let token = String(line.dropLast("(disabled)".count)).trimmingCharacters(in: .whitespaces)
                if !token.isEmpty && !token.contains(" ") { disabled.insert(token) }
            }
            // warning rows: "Warning: Not upgrading <token>, it is disabled because…"
            else if line.hasPrefix("Warning: Not upgrading "),
                    let cut = line.range(of: ", it is disabled") {
                let start = line.index(line.startIndex, offsetBy: "Warning: Not upgrading ".count)
                disabled.insert(String(line[start..<cut.lowerBound]))
            }
        }
        let tokens = disabled.sorted()
        guard !tokens.isEmpty else { return }
        ctx.line("")
        ctx.line("⚠ Disabled upstream — brew can't upgrade these (the source is gone):")
        for t in tokens { ctx.line("   • \(t)") }
        ctx.line("  The installed copy still works but is frozen. If a replacement exists")
        ctx.line("  elsewhere (e.g. the Mac App Store), you can drop the stale brew cask.")
        if await ctx.ask("Uninstall \(tokens.count) disabled cask(s)? (\(tokens.joined(separator: ", ")))") {
            for t in tokens {
                ctx.line("✗ brew uninstall --cask \(t)")
                _ = await ctx.run(["brew", "uninstall", "--cask", t])
            }
        } else {
            ctx.line("⊘ Kept — brew will keep showing the disabled warning until removed.")
        }
    }

    // MARK: drift recovery ────────────────────────────────────────────────

    /// A cask whose /Applications target(s) vanished (interrupted install /
    /// crash) leaves brew's metadata thinking it's installed but no real
    /// backup to restore. Offer to reinstall those whose apps are ALL missing;
    /// just inform about partials (user likely removed one app from a bundle).
    private func restoreDriftedCasks(_ ctx: RunContext, only: Set<String>? = nil) async {
        var byToken: [String: [String]] = [:]
        for (app, tok) in Registry.brewManagedApps() { byToken[tok, default: []].append(app) }
        // A targeted run asks only about what the user ticked. Offering to
        // reinstall two casks when one row was selected is the kind of thing
        // that makes a prompt feel like it came from somewhere else.
        if let only { byToken = byToken.filter { only.contains($0.key) } }
        guard !byToken.isEmpty else { return }

        var missingTotal: [(token: String, apps: [String])] = []
        var partial: [(token: String, missing: [String], present: [String])] = []
        for (token, apps) in byToken {
            var missing: [String] = [], present: [String] = []
            for app in apps {
                if FileManager.default.fileExists(atPath: "/Applications/\(app)/Contents/MacOS") { present.append(app) }
                else { missing.append(app) }
            }
            if !missing.isEmpty && present.isEmpty { missingTotal.append((token, apps.sorted())) }
            else if !missing.isEmpty { partial.append((token, missing.sorted(), present.sorted())) }
        }

        // Don't re-prompt for casks the user already declined to reinstall —
        // they removed the app on purpose. (If they later `brew uninstall` it,
        // it stops being brew-managed and drops out of this list anyway.)
        let declined = Registry.declinedReinstalls()
        missingTotal = missingTotal.filter { !declined.contains($0.token) }

        if !partial.isEmpty {
            ctx.line("ℹ Cask bundles with SOME apps removed (treating as deliberate, not reinstalling):")
            for p in partial {
                ctx.line("   • \(p.token)")
                ctx.line("     missing: \(p.missing.joined(separator: ", "))")
                ctx.line("     present: \(p.present.joined(separator: ", "))")
                ctx.line("     to drop brew's tracking:        brew uninstall --cask \(p.token)")
                ctx.line("     to bring all missing apps back: brew reinstall --cask --force \(p.token)")
            }
        }
        guard !missingTotal.isEmpty else { return }

        ctx.line("")
        ctx.line("⚠ Cask bundles with ALL apps missing from /Applications:")
        for m in missingTotal { ctx.line("   • \(m.token)  (\(m.apps.joined(separator: ",")))") }
        ctx.line("")
        ctx.line("  Likely an interrupted install. Reinstall re-fetches the bundle from upstream.")
        ctx.line("  If removal was deliberate: `brew uninstall --cask <token>`")
        let names = missingTotal.map { $0.token }.joined(separator: ", ")
        if await ctx.ask("Reinstall \(missingTotal.count) cask(s)? (\(names))") {
            for m in missingTotal {
                ctx.line("↻ brew reinstall --cask \(m.token)")
                _ = await ctx.run(["brew", "reinstall", "--cask", "--force", "--quiet", m.token])
            }
        } else {
            // Remember the decline so these aren't re-offered every run.
            Registry.addDeclinedReinstalls(missingTotal.map { $0.token })
            ctx.line("⊘ Skipped — won't ask again (manage via Declined casks). "
                     + "brew metadata still references the missing bundle(s).")
        }
    }

    // MARK: stuck casks ───────────────────────────────────────────────────

    private func handleStuckCasks(in log: String, _ ctx: RunContext) async {
        var stuck: [String] = []
        for line in log.split(separator: "\n") {
            // "Error: <token>: It seems there is already an App at ..." or
            // "Error: <token>: It seems the App source ... is not there"
            guard line.hasPrefix("Error: "),
                  let range = line.range(of: ": It seems "),
                  line[range.upperBound...].hasPrefix("there is already an App")
                    || line[range.upperBound...].hasPrefix("the App source") else { continue }
            let token = String(line[line.index(line.startIndex, offsetBy: 7)..<range.lowerBound])
            stuck.append(token)
        }
        guard !stuck.isEmpty else { return }
        ctx.line("")
        ctx.line("⚠ Stale install detected: \(stuck.joined(separator: " "))")
        if await ctx.ask("Reinstall now? (\(stuck.joined(separator: ", ")))") {
            for cask in stuck { _ = await ctx.run(["brew", "reinstall", "--cask", cask]) }
        }
    }

    // MARK: quarantine + cleanup ──────────────────────────────────────────

    private func stripQuarantine(_ ctx: RunContext) async {
        _ = await ctx.capture(["/bin/sh", "-c",
            "find /Applications -maxdepth 2 -name '*.app' -print0 2>/dev/null | " +
            "xargs -0 -P 8 -I{} sh -c 'xattr -p com.apple.quarantine \"$1\" >/dev/null 2>&1 && " +
            "xattr -dr com.apple.quarantine \"$1\" 2>/dev/null; true' _ {}"])
    }

    private func cleanup(_ ctx: RunContext) async {
        let r = await ctx.capture(["brew", "cleanup"])
        // detect "Could not cleanup old kegs! Fix your permissions on:" + paths
        var stuckKegs: [String] = []
        var capturing = false
        for raw in r.output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line == "Error: Could not cleanup old kegs! Fix your permissions on:" { capturing = true; continue }
            if capturing {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("/") { stuckKegs.append(t) } else { capturing = false }
            }
        }
        guard !stuckKegs.isEmpty else { return }
        ctx.line("")
        ctx.line("⚠ Cleanup blocked by permission errors:")
        for k in stuckKegs { ctx.line("  \(k)") }
        if await ctx.ask("Remove these with sudo?") {
            for k in stuckKegs { _ = await ctx.run(["sudo", "rm", "-rf", k]) }
            _ = await ctx.capture(["brew", "cleanup"])
        }
    }

    // MARK: ─ download failure diagnosis ─────────────────────────────────────

    /// The exit code curl printed, e.g. "curl: (35) LibreSSL SSL_connect: …".
    /// brew passes curl's stderr straight through, so this is the one piece of
    /// evidence that says *why* a download failed rather than just that it did.
    /// The last one wins: with retries, the final attempt is the verdict.
    private func curlExitCode(in log: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: #"curl: \((\d+)\)"#) else { return nil }
        let range = NSRange(log.startIndex..., in: log)
        guard let match = re.matches(in: log, range: range).last,
              let r = Range(match.range(at: 1), in: log) else { return nil }
        return Int(log[r])
    }

    /// Turn a download failure into a tip that says something true.
    ///
    /// The distinction that matters: curl 28 is a timeout, so the download was
    /// alive and we stopped it — more time might genuinely have finished it.
    /// A connection error means the host refused or dropped us, and no amount
    /// of extra time would have helped; offering to raise the limit there would
    /// be advice that cannot work.
    private func downloadTip(for failed: [String], log: String) -> Tip? {
        let names = failed.joined(separator: ", ")
        switch curlExitCode(in: log) {
        case 28 where Settings.downloadGuardEnabled:
            return Tip(
                id: "download-timed-out",
                text: "\(names): the download was still going but too slowly, so it was given up "
                    + "on after \(Settings.downloadStallSeconds)s below "
                    + "\(Settings.downloadSpeedFloorKBps) KB/s. Allow it more time if that host "
                    + "is merely slow.",
                section: .general)
        case 28:
            // Guard off, so this was curl's own connect-timeout.
            return Tip(id: "download-timed-out",
                       text: "\(names): the download timed out while connecting.",
                       section: .general)
        case .some(let code) where [5, 6, 7, 35, 52, 56].contains(code):
            return Tip(
                id: "download-host-unreachable",
                text: "\(names): the download host refused or dropped the connection "
                    + "(curl \(code)). More time wouldn't have helped — that mirror is down, "
                    + "not slow. Worth retrying later.",
                section: nil)
        default:
            return Tip(id: "download-failed",
                       text: "\(names) failed to download. The log has brew's own reason.",
                       section: nil)
        }
    }
}
