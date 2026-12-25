import AppKit
import Foundation
import QuartzCore
import SwiftUI
import TriCrypto

/// Timing marks for `scripts/bench.sh`: with `TRIWARDEN_BENCH=1` in the environment, `mark` prints
/// `BENCH <name> <ms>` to stderr, the milliseconds counted from when the kernel started the process (so dyld, the
/// runtime and app init are inside the number). Off otherwise, and cheap: one environment lookup at launch.
enum Bench {
    static let on = ProcessInfo.processInfo.environment["TRIWARDEN_BENCH"] != nil

    /// When the kernel started this process.
    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return .now }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }()

    nonisolated(unsafe) private static var marked: Set<String> = []
    nonisolated(unsafe) private static var started: [String: Date] = [:]

    /// Prints a mark; `once` marks (launch milestones) print only the first time.
    static func mark(_ name: String, once: Bool = true) {
        guard on, !once || marked.insert(name).inserted else { return }
        let ms = Date.now.timeIntervalSince(processStart) * 1000
        FileHandle.standardError.write(Data(String(format: "BENCH %@ %.1f\n", name, ms).utf8))
    }

    /// Prints a mark once the frame being built now is on screen (after Core Animation commits it).
    static func markAfterCommit(_ name: String) {
        guard on, !marked.contains(name) else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { mark(name) }
        CATransaction.commit()
    }

    /// Starts a span (an unlock); `end` prints how long it took as `BENCH <name> <ms>`.
    static func begin(_ name: String) {
        guard on else { return }
        started[name] = .now
    }

    static func end(_ name: String) {
        guard on, let start = started.removeValue(forKey: name) else { return }
        let ms = Date.now.timeIntervalSince(start) * 1000
        FileHandle.standardError.write(Data(String(format: "BENCH %@ %.1f\n", name, ms).utf8))
    }

    /// Ends the open-the-vault spans once the frame now being built is on screen.
    static func endAfterCommit(_ names: [String]) {
        guard on else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { names.forEach(end) }
        CATransaction.commit()
    }

    #if DEBUG
    /// `--bench-unlock`: times a master-password unlock offline — exactly the steps `AccountStore.unlock` takes (derive
    /// the master key with the account's KDF, stretch it, decrypt the user key) — for Bitwarden's default KDF
    /// settings, and exits. Prints `BENCH unlock-<kdf> <median ms>`.
    static func runUnlockIfRequested() {
        guard CommandLine.arguments.contains("--bench-unlock") else { return }
        let runs = 5
        let configs: [(String, KDFConfig)] = [
            ("pbkdf2-600k", .pbkdf2(iterations: 600_000)),
            ("argon2id-64m-3-4", .argon2id(iterations: 3, memoryMiB: 64, parallelism: 4)),
        ]
        let email = "alex@example.com"
        let password = "correct horse battery staple"
        for (name, kdf) in configs {
            do {
                var userKey = Data(count: 64)
                _ = userKey.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
                let stretched = try SymmetricKeyPair.stretched(masterKey: KDF.masterKey(password: password, email: email, config: kdf))
                let protected = try EncString.encrypt(userKey, with: stretched).description
                var times: [Double] = []
                for _ in 0..<runs {
                    let start = Date.now
                    let mk = try KDF.masterKey(password: password, email: email, config: kdf)
                    let key = try SymmetricKeyPair.stretched(masterKey: mk)
                    let raw = try EncString(protected).decrypt(with: key)
                    _ = try SymmetricKeyPair(combined: raw)
                    times.append(Date.now.timeIntervalSince(start) * 1000)
                }
                let median = times.sorted()[runs / 2]
                print(String(format: "BENCH unlock-%@ %.1f", name, median))
            } catch {
                print("BENCH unlock-\(name) failed: \(error)")
            }
        }
        exit(0)
    }

    /// `--bench-watchtower <server> <email> <password>`: signs in to a dev account (isolated storage), then times
    /// Watchtower on its vault: building the report, the page's first draw, a redraw after one login is fixed, and
    /// scrolling through the page. Prints `BENCH watchtower-<step> <ms>` and exits. Seed a large vault first with
    /// `DevServer/seed_watchtower.py`.
    static func runWatchtowerIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--bench-watchtower"), i + 3 < args.count else { return }
        let (server, email, password) = (args[i + 1], args[i + 2], args[i + 3])
        AccountStore.namespace = "BenchWatchtowerAccounts"
        AutoFillIdentities.isEnabled = false
        Task { @MainActor in
            func ms(_ start: Date) -> Double { Date.now.timeIntervalSince(start) * 1000 }
            func report(_ name: String, _ value: Double) { print(String(format: "BENCH watchtower-%@ %.1f", name, value)) }
            let model = AppModel()
            for account in model.accounts { model.logOut(account.id) }
            model.serverKind = .selfHosted
            model.serverURL = server
            model.email = email
            await model.login(password: password)
            guard model.isUnlocked else { print("BENCH watchtower failed: \(model.errorMessage ?? "not unlocked")"); exit(1) }
            let logins = model.items.filter { $0.kind == .login }.count
            print("BENCH watchtower items \(model.items.count) logins \(logins)")

            var times: [Double] = []
            var built = WatchtowerReport(items: model.vaultItems, breaches: nil)
            for _ in 0..<10 {
                let start = Date.now
                built = WatchtowerReport(items: model.vaultItems, breaches: model.breachCounts)
                times.append(ms(start))
            }
            report("report", times.sorted()[times.count / 2])
            print("BENCH watchtower problems \(built.problemCount) " + WatchtowerReport.Issue.allCases
                .map { "\($0)=\(built.issues[$0]?.count ?? 0)" }.joined(separator: " "))

            // The page in a window, as the vault shows it.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            func settle() {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: .now.addingTimeInterval(0.01))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            var start = Date.now
            window.contentView = NSHostingView(rootView: WatchtowerView(onOpen: { _ in }).environment(model).frame(width: 1000, height: 800))
            window.orderFrontRegardless()
            settle()
            report("first-draw", ms(start))

            // Fix one weak login, as the editor's save does: the vault changes and the page redraws.
            if let index = model.items.firstIndex(where: { $0.kind == .login && $0.password.map(WatchtowerReport.isWeak) == true }) {
                let old = model.items[index]
                let fixed = VaultItem(id: old.id, accountId: old.accountId, kind: old.kind, name: old.name, username: old.username,
                                      host: old.host, password: "Fixed-\(UUID().uuidString)", totp: old.totp, notes: old.notes,
                                      uri: old.uri, uris: old.uris, favorite: old.favorite, revised: .now)
                start = Date.now
                model.items[index] = fixed
                settle()
                report("redraw-after-fix", ms(start))
            }

            // Hovering or highlighting changes nothing in the vault: the page should redraw only what changed.
            start = Date.now
            model.reuseKeepers.insert("bench-none")
            settle()
            report("redraw-unrelated-state", ms(start))

            // Scroll down the page a screen at a time.
            if let scroll = window.contentView.flatMap(findScrollView) {
                let height = scroll.documentView?.frame.height ?? 0
                print(String(format: "BENCH watchtower page-height %.0f", height))
                // A trackpad scroll moves tens of points a frame; a jump (the scroller dragged) a screen or more.
                for (name, step, limit) in [("scroll", CGFloat(40), CGFloat(4000)), ("jump", 600, height - 800)] {
                    var frames: [Double] = []
                    var y: CGFloat = 0
                    scroll.contentView.scroll(to: .zero)
                    settle()
                    while y + step < limit {
                        y += step
                        start = Date.now
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        window.contentView?.layoutSubtreeIfNeeded()
                        window.displayIfNeeded()
                        CATransaction.flush()
                        frames.append(ms(start))
                    }
                    guard !frames.isEmpty else { continue }
                    let sorted = frames.sorted()
                    report("\(name)-frame-median", sorted[sorted.count / 2])
                    report("\(name)-frame-p95", sorted[min(sorted.count - 1, sorted.count * 95 / 100)])
                    report("\(name)-frame-max", sorted.last ?? 0)
                    print("BENCH watchtower \(name)-frames-over-16ms \(frames.filter { $0 > 16.7 }.count)/\(frames.count)")
                }
            }
            for account in model.accounts { model.logOut(account.id) }
            exit(0)
        }
    }

    /// `--demo-full --bench-search [scale] [rounds]`: types into the vault's search field as the keyboard does, one
    /// character at a time into the field's editor, and measures for each character how long the main thread works
    /// before the frame with it is committed (the display cycle and Core Animation's commit, where SwiftUI lays out
    /// the changed views): what a person waits between pressing a key and seeing it. The demo vault is copied `scale`
    /// times over first. Prints `BENCH search-<name> <ms>` and exits.
    static func runSearchIfRequested(_ model: AppModel) {
        let args = CommandLine.arguments
        guard let at = args.firstIndex(of: "--bench-search") else { return }
        let number = { (offset: Int) in args.indices.contains(at + offset) ? Int(args[at + offset]) ?? 1 : 1 }
        let scale = number(1), rounds = number(2)
        // Site icons: this run's icon cache can't be read (a key for this launch only, see `IconStore.shared`), so
        // every row that arrives would fetch and decode its icon on the main thread, and that isn't the search.
        UserDefaults.standard.set(false, forKey: Pref.showIcons)
        Task { @MainActor in
            func ms(_ start: Date) -> Double { Date.now.timeIntervalSince(start) * 1000 }
            func report(_ name: String, _ value: Double) { print(String(format: "BENCH search-%@ %.1f", name, value)) }

            if scale > 1 {
                let base = model.items
                var extra: [VaultItem] = []
                for copy in 1..<scale {
                    extra += base.map { item in
                        var clone = VaultItem(id: "\(item.id)-\(copy)", name: "\(item.name) \(copy)", username: item.username, host: item.host,
                                              password: item.password, totp: item.totp, notes: nil, favorite: item.favorite)
                        clone.accountId = item.accountId; clone.folderId = item.folderId; clone.folderName = item.folderName
                        clone.organizationId = item.organizationId; clone.collectionIds = item.collectionIds
                        clone.created = item.created; clone.revised = item.revised; clone.hasPasskey = item.hasPasskey
                        return clone
                    }
                }
                model.items += extra
            }
            print("BENCH search items \(model.items.count)")

            // The vault window, with its list drawn.
            var window: NSWindow?
            for _ in 0..<300 {
                window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })
                if window != nil, !model.items.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let window else { print("BENCH search failed: no window"); exit(1) }
            try? await Task.sleep(for: .seconds(1.5))
            window.setContentSize(NSSize(width: 1200, height: 800))
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            // The list's search field, as ⌘F reaches it; its editor is then the window's first responder.
            var editor: NSTextView?
            for _ in 0..<20 {
                model.wantsSearchFocus = true
                try? await Task.sleep(for: .milliseconds(150))
                if let text = window.firstResponder as? NSTextView, text.isFieldEditor { editor = text; break }
            }
            guard let editor else { print("BENCH search failed: search field not focused"); exit(1) }

            /// The main thread's processor time (user and system) so far.
            func cpu() -> Double {
                var thread = mach_thread_self()
                var info = thread_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
                let result = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
                }
                mach_port_deallocate(mach_task_self_, thread)
                guard result == KERN_SUCCESS else { return 0 }
                return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
            }
            /// Returns at the end of this turn of the main run loop, after the display cycle and Core Animation's commit.
            func afterCommit() async {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { _, _ in
                        MainActor.assumeIsolated { done.resume() }
                    }
                    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                }
            }

            // Whole words, a character at a time; each narrows the list further, so the first one changes it most.
            let words = ["git", "ale", "nor", "com", "pa"]
            var wall: [Double] = [], busy: [Double] = [], first: Double?
            for _ in 0..<rounds {
                for word in words {
                    for character in word {
                        let cpuBefore = cpu(), start = Date.now
                        editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                        await afterCommit()
                        let taken = ms(start), committed = cpu()
                        // The rows that left or arrived animate over the next frames: their cost belongs to the keystroke too.
                        try? await Task.sleep(for: .milliseconds(250))
                        let animated = cpu() - committed
                        print(String(format: "BENCH search key \"%@\" %.1f %.1f", editor.string, taken, animated * 1000))
                        wall.append(taken)
                        busy.append((committed - cpuBefore) * 1000)
                        if first == nil { first = taken }
                    }
                    print("BENCH search typed \"\(editor.string)\"")
                    editor.selectAll(nil)
                    editor.delete(nil)
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
            let sorted = wall.sorted()
            report("first-key", first ?? 0)
            report("key-median", sorted[sorted.count / 2])
            report("key-p95", sorted[min(sorted.count - 1, sorted.count * 95 / 100)])
            report("key-max", sorted.last ?? 0)
            report("busy-median", busy.sorted()[busy.count / 2])
            report("busy-max", busy.max() ?? 0)
            exit(0)
        }
    }

    /// `--demo-full --bench-codes [scale]`: opens the codes page on the demo vault and scrolls its grid, timing the
    /// main thread's work per step — once mid-period, when nothing updates, and again across a rollover, when every
    /// visible code rolls its digits at once (codes share one period, so they update together). Prints
    /// `BENCH codes-<name> <ms>` and exits.
    static func runCodesIfRequested(_ model: AppModel) {
        let args = CommandLine.arguments
        guard let at = args.firstIndex(of: "--bench-codes") else { return }
        let scale = args.indices.contains(at + 1) ? Int(args[at + 1]) ?? 1 : 1
        // Site icons fetch and decode as cards arrive mid-scroll; that isn't the codes' cost.
        UserDefaults.standard.set(false, forKey: Pref.showIcons)
        Task { @MainActor in
            func ms(_ start: Date) -> Double { Date.now.timeIntervalSince(start) * 1000 }
            func report(_ name: String, _ value: Double) { print(String(format: "BENCH codes-%@ %.1f", name, value)) }
            /// The wall clock's place in the codes' period, 0..<period seconds.
            func intoPeriod() -> Double {
                Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: Double(period))
            }

            if scale > 1 {
                let base = model.items
                var extra: [VaultItem] = []
                for copy in 1..<scale {
                    extra += base.map { item in
                        var clone = VaultItem(id: "\(item.id)-\(copy)", name: "\(item.name) \(copy)", username: item.username,
                                              host: item.host, password: item.password, totp: item.totp, notes: nil, favorite: false)
                        clone.accountId = item.accountId; clone.organizationId = item.organizationId
                        return clone
                    }
                }
                model.items += extra
            }
            let period = Dictionary(grouping: model.items.compactMap { $0.isDeleted || $0.isArchived ? nil : $0.totp }, by: \.period)
                .max { $0.value.count < $1.value.count }?.key ?? 30
            let codes = model.items.filter { !$0.isDeleted && !$0.isArchived && $0.totp != nil }.count
            print("BENCH codes items \(model.items.count) codes \(codes) period \(period)s")

            var window: NSWindow?
            for _ in 0..<300 {
                window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })
                if window != nil, !model.items.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let window else { print("BENCH codes failed: no window"); exit(1) }
            try? await Task.sleep(for: .seconds(1.5))
            window.setContentSize(NSSize(width: 1200, height: 800))
            // This process launches from a shell and can't take key, and a plain window lands in another Space
            // (behind a fullscreen terminal), where the render server never composites it and every frame reads
            // cheaper than it is. A floating all-spaces panel is drawn wherever the user is.
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.level = .floating
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)

            model.requestedSection = .codes
            try? await Task.sleep(for: .seconds(1))

            // The grid's scroll view: the window also holds the sidebar's (tall and at the window's left edge), so
            // take the tallest one right of it, and only once its height has settled (the pane builds lazily).
            var scroll: NSScrollView?, height: CGFloat = 0
            for _ in 0..<20 {
                let content = window.contentView ?? NSView()
                let panes = allScrollViews(content).filter { view in
                    // In window coordinates: the sidebar's scroll view sits at the left edge, the grid's doesn't.
                    let x = view.convert(view.bounds, to: content).minX
                    return x > 200 && (view.documentView?.frame.height ?? 0) > 800
                }
                let tallest = panes.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
                let tall = tallest?.documentView?.frame.height ?? 0
                if let tallest, tall == height { scroll = tallest; height = tall; break } // stable twice in a row: done
                scroll = tallest; height = tall
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard let scroll, height > 800 else {
                print("BENCH codes failed: codes grid not found"); exit(1)
            }
            print(String(format: "BENCH codes page-height %.0f", height))

            func settle() {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: .now.addingTimeInterval(0.01))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            /// The main thread's processor time (user and system) so far.
            func cpu() -> Double {
                var thread = mach_thread_self()
                var info = thread_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
                let result = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
                }
                mach_port_deallocate(mach_task_self_, thread)
                guard result == KERN_SUCCESS else { return 0 }
                return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
            }
            /// One scroll step: moves the content to `y`, then times the frame that shows it.
            func step(to y: CGFloat) -> (wall: Double, cpu: Double) {
                let cpuBefore = cpu(), start = Date.now
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                return (ms(start), (cpu() - cpuBefore) * 1000)
            }
            /// Runs the main loop for `seconds` (sync, so the timers and frames keep coming).
            func idle(_ seconds: Double) {
                RunLoop.main.run(until: .now.addingTimeInterval(seconds))
            }
            /// Scrolls down and back up until the period reaches `stop`, starting once it reaches `start`; each
            /// sample is tagged with the period's place when its frame committed.
            @MainActor func scrollRun(startingAt start: Double, stop: (Double) -> Bool, limit: CGFloat, named name: String) async -> [(into: Double, wall: Double, cpu: Double)] {
                while !(start..<start + 0.4).contains(intoPeriod()) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                window.orderFrontRegardless() // a background launch can't take key: show it anyway, or the render
                // server skips the vsync cadence and every step reads cheaper than it is
                try? await Task.sleep(for: .milliseconds(100))
                phase("\(name) visible=\(window.occlusionState.contains(.visible)) active=\(NSApp.isActive) key=\(window.isKeyWindow)")
                var samples: [(into: Double, wall: Double, cpu: Double)] = []
                var y = CGFloat(0), down = true
                scroll.contentView.scroll(to: .zero)
                settle()
                while !stop(intoPeriod()) {
                    let by = down ? CGFloat(30) : CGFloat(-30)
                    if y + by < 0 || y + by > limit { down.toggle(); continue }
                    y += by
                    let sample = step(to: y)
                    samples.append((into: intoPeriod(), wall: sample.wall, cpu: sample.cpu))
                    if samples.count > 800 { break } // the clock never reached `stop`'s window; don't spin forever
                }
                return samples
            }
            /// Announces a phase on stderr (unbuffered): an outer `sample` run can wait for it to profile exactly
            /// this stretch.
            func phase(_ name: String) {
                FileHandle.standardError.write(Data("BENCH codes-phase \(name)\n".utf8))
            }
            /// Median, p95 and over-16.7 ms count of a bucket's wall times, and the CPU median.
            func stats(_ name: String, _ samples: [(into: Double, wall: Double, cpu: Double)]) {
                guard !samples.isEmpty else { print("BENCH codes \(name): no samples"); return }
                let walls = samples.map(\.wall).sorted(), cpus = samples.map(\.cpu).sorted()
                report("\(name)-wall-median", walls[walls.count / 2])
                report("\(name)-wall-p95", walls[min(walls.count - 1, walls.count * 95 / 100)])
                report("\(name)-wall-max", walls.last ?? 0)
                report("\(name)-cpu-median", cpus[cpus.count / 2])
                print("BENCH codes \(name)-over-16ms \(walls.filter { $0 > 16.7 }.count)/\(walls.count)")
            }

            // Mid-period: codes sit still (the clock's once-a-second tick still lands in here).
            stats("quiet", await scrollRun(startingAt: Double(period) / 3, stop: { $0 >= Double(period) * 2 / 3 }, limit: height - 800, named: "quiet"))
            // Across a rollover: the last seconds (urgent), the digits rolling (roll), the settling spring (after).
            let rolled = await scrollRun(startingAt: Double(period) - 2.4, stop: { $0 >= 2.5 && $0 < Double(period) / 2 }, limit: height - 800, named: "roll")
            stats("urgent", rolled.filter { $0.into >= Double(period) - 4.5 })
            stats("roll", rolled.filter { $0.into < 1.2 })
            stats("after", rolled.filter { $0.into >= 1.2 && $0.into < 2.5 })

            // Sitting still on the page: what the once-a-second tick and the countdown's 15 Hz redraws burn.
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
            let cpuBefore = cpu(), idleStart = Date.now
            idle(3.5)
            report("idle-cpu-per-sec", (cpu() - cpuBefore) / (ms(idleStart) / 1000))
            exit(0)
        }
    }

    @MainActor private static func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews { if let found = findScrollView(sub) { return found } }
        return nil
    }

    @MainActor private static func allScrollViews(_ view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += allScrollViews(sub) }
        return found
    }
    #endif
}
