// ClaudeNotch: hover the MacBook notch to see Claude usage for every claude-swap account.
// Data sources:
//   usage    `claude-swap list --json` (uses claude-swap's own usage cache and polling)
//   activity Claude Code's own `sessions/<pid>.json` files, which carry `status: busy | idle | waiting`,
//            read from ~/.claude/sessions and every ~/.claude-swap-backup/sessions/<N-email>/sessions.
//   drives   `smartctl -j -A` (smartmontools) on each external disk, for its temperature.
// The one file the app writes is the notes: ~/Library/Application Support/ClaudeNotch/notes.md.
import AppKit
import Combine
import DiskArbitration
import IOKit.pwr_mgt
import SwiftUI

// Each colour has a light and a dark value: the light one is deeper, so it keeps its contrast on
// light glass. Core Animation layers take the fixed brand values, since they sit on black or glow.
func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
        let hex = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                       blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    })
}

// Two colours, each with one job. Clay is the accent: a session that needs you. Red is the alarm:
// a limit at 90% or more, or a problem. Everything else is ink on the glass (see `Ink`).
let brandOrange = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)  // #D97757, the mark
let accent = adaptive(0xB4512D, 0xE58F6C)
let alarm = adaptive(0xBE3A30, 0xF07A6E)
// Text on a filled accent or on filled ink.
let onAccent = adaptive(0xFFFFFF, 0x1C120D)
let onInk = adaptive(0xFFFFFF, 0x161412)

// The appearance of the panel. Closed and dark, the notch is black, like the hardware it hides.
enum Appearance: String, CaseIterable {
    case system, light, dark

    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - Data

struct Session: Identifiable, Equatable {
    let pid: Int32
    var name: String  // the iTerm2 tab title you set, else the name Claude Code gives the session
    let cwd: String
    let tty: String?
    let status: String
    let waitingFor: String?
    let account: Int?  // nil: a plain `claude` on ~/.claude, which runs as claude-swap's default account
    var shellBusy = true  // `shell`: a background Bash shell does work; false when only a service rests
    var id: Int32 { pid }
    // `waiting` with "dialog open" is a dialog you opened yourself (a slash command), not Claude asking.
    var needsYou: Bool { status == "waiting" && waitingFor != "dialog open" }
    // `shell` is an idle session that still owns a background shell. A resting `pnpm dev` is not work.
    var working: Bool { status == "shell" ? shellBusy : status != "idle" && status != "waiting" }
    // Claude Code's own grouping: "input needed" is a question, every other wait is a permission.
    var ask: String { waitingFor == "input needed" ? "question" : "permission" }
    var folder: String { (cwd as NSString).lastPathComponent }
}

private struct SessionFile: Decodable {
    let pid: Int32
    let name: String?
    let cwd: String?
    let status: String?
    let waitingFor: String?
}

struct Limit: Decodable {
    let pct: Double
    let countdown: String?
    let name: String?  // a scoped limit only: the model it covers, such as "Fable"
}

struct Usage: Decodable {
    let fiveHour: Limit?
    let sevenDay: Limit?
    let scoped: [Limit]?  // weekly limits that cover one model each
}

extension Usage {
    // Near the weekly cap the shorter windows stop deciding anything. From 90% the 5-hour window
    // hides; at 100% the per-model weekly limits hide too, since nothing runs until the week resets.
    // Compared on the rounded % the ring shows, so a ring that reads "100" never sits beside them.
    // A plan with no weekly window (Team seats) keeps every ring.
    private var weekly: Int { sevenDay.map { Int($0.pct.rounded()) } ?? 0 }
    var showsFiveHour: Bool { weekly < 90 }
    var showsScoped: Bool { weekly < 100 }
    // The window the collapsed notch reports: the weekly one once the 5-hour one hides.
    var headline: (title: String, limit: Limit?) { showsFiveHour ? ("5h", fiveHour) : ("7d", sevenDay) }
}

struct Account: Decodable, Identifiable {
    let number: Int
    let email: String
    let alias: String?
    let active: Bool
    let usageStatus: String?
    let usage: Usage?
    var id: Int { number }
    var label: String { alias ?? String(email.split(separator: "@").first ?? Substring(email)) }
}

struct Payload: Decodable {
    let accounts: [Account]
}

// What a session file's status cannot see: a background subagent writes its own transcript while
// the session reads `idle`, and a background Bash task is a shell the session still owns.
struct Activity {
    var lastWrite: Date?  // newest write to any transcript, subagents included
    var shells = 0  // busy Bash tool shells under a live session (see `busyShells`)
}

// An external disk and its temperature, read with smartctl. Only disks that report one show.
struct Drive: Identifiable, Equatable {
    let disk: String  // BSD name of the whole disk, for example disk5
    let name: String  // the volume name, for example irr-v1
    let model: String
    let celsius: Int

    static let warm = 50
    static let hot = 65  // from here the notch shows the temperature in red: time for the fan

    var id: String { disk }
    var isHot: Bool { celsius >= Self.hot }
    var state: String { isHot ? "hot, turn on the fan" : celsius >= Self.warm ? "warm" : "cool" }
}

final class Model: ObservableObject {
    static let cli = NSHomeDirectory() + "/.local/bin/claude-swap"
    // A launch agent gets a short PATH, so smartctl is looked up at the two Homebrew prefixes.
    static let smartctl = ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Published var accounts: [Account] = []
    @Published var error: String?
    @Published var updatedAt: Date?
    @Published var expanded = false
    @Published var contentSize: CGSize = .zero
    @Published var sessions: [Session] = []
    @Published var notice: String?
    @Published var notesOpen = false
    @Published var appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }
    // Account numbers whose card is folded to one row. Kept across launches.
    @Published var minimized = Set(UserDefaults.standard.array(forKey: "minimizedAccounts") as? [Int] ?? []) {
        didSet { UserDefaults.standard.set(minimized.sorted(), forKey: "minimizedAccounts") }
    }

    func toggleMinimized(_ account: Int) {
        if minimized.remove(account) == nil { minimized.insert(account) }
    }

    // Mode lembur: one-shot. It holds the Mac awake until every agent on this Mac stops, then sleeps it.
    @Published var lembur = false
    @Published var sleepAt: Date?  // when the current quiet streak ends in sleep; nil while anything runs

    @Published var drives: [Drive] = []
    var hottestDrive: Drive? { drives.filter(\.isHot).max { $0.celsius < $1.celsius } }

    private var loading = false
    private var readingDrives = false
    private var cycle: [Int: Int] = [:]
    private var noticeWork: DispatchWorkItem?
    private var assertion = IOPMAssertionID(0)
    private var activity = Activity()
    private var scannedAt = Date.distantPast
    private var scanning = false
    private var quietSince: Date?
    private var shellsAt = Date.distantPast
    private var busy: [Int32: Int] = [:]  // busy shells per `shell` session, from the last shell scan
    private var tabTitles: [String: String] = [:]  // tty -> tab title you set in iTerm2, from the last scan

    static let quietFor: TimeInterval = 120  // every session idle this long before the sleep
    static let transcriptQuiet: TimeInterval = 180  // no transcript write for this long
    static let scanEvery: TimeInterval = 10
    static let shellEvery: TimeInterval = 5
    static let restingCPU = 5.0  // %CPU of a whole shell tree under which a service counts as resting
    // A service never ends by itself: a dev server or a watcher. Matched on the shell's child processes.
    static let servicePattern = #"(^|\s)(dev|serve|preview)(\s|$)|--watch|(^|\s)-w(\s|$)|tail -f|nodemon"#

    var active: Account? { accounts.first(where: \.active) }
    var working: [Session] { sessions.filter(\.working) }
    var needsYou: [Session] { sessions.filter(\.needsYou) }

    func workingCount(account: Int) -> Int { working.filter { accountOf($0) == account }.count }
    func needsYouCount(account: Int) -> Int { needsYou.filter { accountOf($0) == account }.count }

    // claude-swap's `active` is the account holding ~/.claude: the one a plain `claude` uses,
    // while `claude-swap run N` tabs carry their own config dir.
    func accountOf(_ s: Session) -> Int? { s.account ?? active?.number }

    // Sessions waiting for you first, then working ones, so the first click lands where you are needed.
    func sessions(account: Int) -> [Session] {
        func rank(_ s: Session) -> Int { s.needsYou ? 0 : s.working ? 1 : 2 }
        return sessions.filter { accountOf($0) == account }.sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    // Each click on the same account steps to its next open session.
    func open(account: Int) {
        let list = sessions(account: account)
        guard !list.isEmpty else { return }
        let i = cycle[account, default: 0] % list.count
        cycle[account] = i + 1
        open(list[i])
    }

    func open(_ s: Session) {
        guard let problem = TerminalFocus.focus(pid: s.pid) else { return }
        show(problem)
    }

    private func show(_ problem: String) {
        noticeWork?.cancel()
        notice = problem
        let work = DispatchWorkItem { [weak self] in self?.notice = nil }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func refreshSessions() {
        let rescan = Date().timeIntervalSince(shellsAt) >= Self.shellEvery
        if rescan { shellsAt = Date() }
        DispatchQueue.global(qos: .utility).async {
            let scanned = Self.scanSessions()
            let shelled = Set(scanned.filter { $0.status == "shell" }.map(\.pid))
            let busy = rescan ? Self.busyShells(under: shelled) : nil
            let titles = rescan ? Self.scanTabTitles() : nil
            DispatchQueue.main.async {
                var found = scanned
                if let busy { self.busy = busy }
                if let titles { self.tabTitles = titles }
                for i in found.indices {
                    if let t = found[i].tty.flatMap({ self.tabTitles[$0] }) { found[i].name = t }
                }
                // Before the first shell scan of a session, its shell counts as busy.
                for i in found.indices where found[i].status == "shell" {
                    found[i].shellBusy = self.busy[found[i].pid].map { $0 > 0 } ?? true
                }
                if found != self.sessions { self.sessions = found }
                self.checkLembur()
            }
        }
    }

    func refreshDrives() {
        guard !readingDrives else { return }
        readingDrives = true
        DispatchQueue.global(qos: .utility).async {
            let found = Self.scanDrives()
            DispatchQueue.main.async {
                self.readingDrives = false
                if found != self.drives { self.drives = found }
            }
        }
    }

    // Each local volume that is not internal, grouped by its whole disk (an APFS volume reads as its
    // container, which smartctl accepts). A disk whose bridge hides SMART gives no temperature and
    // does not show.
    private static func scanDrives() -> [Drive] {
        guard let smartctl, let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeIsLocalKey, .volumeNameKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var names: [String: String] = [:]
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.volumeIsInternal == false, v.volumeIsLocal == true,
                  let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
                  let whole = DADiskCopyWholeDisk(disk), let bsd = DADiskGetBSDName(whole) else { continue }
            let id = String(cString: bsd)
            let name = v.volumeName ?? url.lastPathComponent
            if names[id].map({ name < $0 }) ?? true { names[id] = name }
        }
        return names.keys.sorted().compactMap { id in
            guard let json = readSmart(smartctl, disk: id),
                  let temp = (json["temperature"] as? [String: Any])?["current"] as? Int else { return nil }
            return Drive(disk: id, name: names[id]!, model: json["model_name"] as? String ?? "", celsius: temp)
        }
    }

    // smartctl's exit code is a bit mask that is often non-zero on a healthy disk, so only the JSON
    // counts. A disk that does not answer in 5 seconds is skipped.
    private static func readSmart(_ smartctl: String, disk: String) -> [String: Any]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: smartctl)
        proc.arguments = ["-j", "-i", "-A", "/dev/" + disk]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if proc.isRunning { proc.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func toggleLembur() {
        if lembur { endLembur(); return }
        let made = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                               IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                               "ClaudeNotch mode lembur: agents are still running" as CFString, &assertion)
        guard made == kIOReturnSuccess else { show("Could not hold the Mac awake (IOKit \(made))"); return }
        lembur = true
        quietSince = nil
        scannedAt = .distantPast
        checkLembur()
    }

    private func endLembur() {
        if lembur { IOPMAssertionRelease(assertion) }
        lembur = false
        sleepAt = nil
        quietSince = nil
    }

    // Runs every second. The Mac sleeps only when no session works, no Bash shell runs, no transcript
    // was written for `transcriptQuiet`, all of that held for `quietFor`, and a scan made after the
    // deadline still agrees. Any activity restarts the streak.
    private func checkLembur() {
        guard lembur else { return }
        let now = Date()
        let due = sleepAt.map { now >= $0 } ?? false
        if !scanning, now.timeIntervalSince(scannedAt) >= Self.scanEvery || (due && scannedAt < sleepAt!) {
            scanning = true
            let pids = Set(sessions.map(\.pid))
            DispatchQueue.global(qos: .utility).async {
                let found = Self.scanActivity(sessionPids: pids)
                DispatchQueue.main.async {
                    self.activity = found
                    self.scannedAt = Date()
                    self.scanning = false
                    self.checkLembur()
                }
            }
        }
        guard scannedAt != .distantPast else { return }
        let wrote = activity.lastWrite.map { now.timeIntervalSince($0) < Self.transcriptQuiet } ?? false
        if !working.isEmpty || activity.shells > 0 || wrote {
            quietSince = nil
            if sleepAt != nil { sleepAt = nil }
            return
        }
        let since = quietSince ?? now
        quietSince = since
        let at = since + Self.quietFor
        if sleepAt != at { sleepAt = at }
        if now >= at, scannedAt >= at { sleepNow() }
    }

    private func sleepNow() {
        endLembur()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["sleepnow"]
        do { try proc.run() } catch { show("pmset sleepnow failed: \(error.localizedDescription)") }
    }

    private static func scanActivity(sessionPids: Set<Int32>) -> Activity {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var roots = [home + "/.claude/projects"]
        let swap = home + "/.claude-swap-backup/sessions"
        for d in (try? fm.contentsOfDirectory(atPath: swap)) ?? [] { roots.append(swap + "/" + d + "/projects") }
        var newest: Date?
        for root in roots {
            guard let walk = fm.enumerator(at: URL(fileURLWithPath: root),
                                           includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for case let url as URL in walk where url.pathExtension == "jsonl" {
                guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                else { continue }
                if d > newest ?? .distantPast { newest = d }
            }
        }
        return Activity(lastWrite: newest, shells: busyShells(under: sessionPids).values.reduce(0, +))
    }

    // Busy Bash tool shells per session pid, 0 for a session with none. The Bash tool runs each
    // command as a child `/bin/zsh -c source …/shell-snapshots/…` of its session. MCP servers and
    // Claude Code's own `caffeinate` are children too, so they do not count. A shell rests, and is
    // not busy, when it runs a service (it listens on a TCP port or matches `servicePattern`) and its
    // whole tree uses less than `restingCPU`. A build, a test or a wait on a deploy stays busy.
    private static func busyShells(under pids: Set<Int32>) -> [Int32: Int] {
        guard !pids.isEmpty, let out = output("/bin/ps", ["-axo", "pid=,ppid=,pcpu=,command="]) else { return [:] }
        var children: [Int32: [Int32]] = [:]
        var cpu: [Int32: Double] = [:]
        var command: [Int32: Substring] = [:]
        var roots: [(pid: Int32, session: Int32)] = []
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3)
            guard f.count == 4, let pid = Int32(f[0]), let ppid = Int32(f[1]) else { continue }
            children[ppid, default: []].append(pid)
            cpu[pid] = Double(f[2]) ?? 0
            command[pid] = f[3]
            if pids.contains(ppid), f[3].contains("/shell-snapshots/") { roots.append((pid, ppid)) }
        }
        // The root's own command line holds Claude Code's wrapper (`< /dev/null`, the snapshot path),
        // so only its descendants are matched against `servicePattern`.
        let trees = roots.map { root -> (session: Int32, pids: [Int32], service: Bool, quiet: Bool) in
            var tree = [root.pid], i = 0
            while i < tree.count { tree += children[tree[i]] ?? []; i += 1 }
            let service = tree.dropFirst().contains {
                command[$0]?.range(of: servicePattern, options: .regularExpression) != nil
            }
            return (root.session, tree, service, tree.reduce(0) { $0 + (cpu[$1] ?? 0) } < restingCPU)
        }
        let unsure = trees.filter { $0.quiet && !$0.service }.flatMap(\.pids)
        let listening = unsure.isEmpty ? [] : Set(
            (output("/usr/sbin/lsof", ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fp",
                                       "-p", unsure.map(String.init).joined(separator: ",")]) ?? "")
                .split(separator: "\n").compactMap { $0.first == "p" ? Int32($0.dropFirst()) : nil })
        var busy = Dictionary(uniqueKeysWithValues: pids.map { ($0, 0) })
        for t in trees where !(t.quiet && (t.service || t.pids.contains(where: listening.contains))) {
            busy[t.session, default: 0] += 1
        }
        return busy
    }

    private static func output(_ path: String, _ args: [String]) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private static func scanSessions() -> [Session] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var dirs: [(path: String, account: Int?)] = [(home + "/.claude/sessions", nil)]
        let swap = home + "/.claude-swap-backup/sessions"
        for d in (try? fm.contentsOfDirectory(atPath: swap)) ?? [] {
            dirs.append((swap + "/" + d + "/sessions", Int(d.prefix(while: \.isNumber))))
        }
        var seen = Set<Int32>()
        var out: [Session] = []
        for dir in dirs {
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".json") {
                guard let data = fm.contents(atPath: dir.path + "/" + f),
                      let s = try? JSONDecoder().decode(SessionFile.self, from: data),
                      isAlive(s.pid), seen.insert(s.pid).inserted else { continue }
                out.append(Session(pid: s.pid, name: s.name ?? "pid \(s.pid)", cwd: s.cwd ?? "",
                                   tty: TerminalFocus.tty(s.pid), status: s.status ?? "idle", waitingFor: s.waitingFor, account: dir.account))
            }
        }
        return out.sorted { ($0.account ?? 0, $0.name) < ($1.account ?? 0, $1.name) }
    }

    // Tab titles you set in iTerm2 (Edit Tab Title), keyed by the tty of each session in the tab.
    // A tab with no title of your own is left out, so its session keeps Claude Code's name. iTerm2
    // is asked only while it runs, because an AppleScript `tell` would launch it.
    private static func scanTabTitles() -> [String: String] {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.googlecode.iterm2").isEmpty,
              let out = output("/usr/bin/osascript", ["-e", """
                tell application id "com.googlecode.iterm2"
                    set out to ""
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                tell s to set o to variable named "tab.titleOverride"
                                if o is not missing value and o is not "" then
                                    set out to out & (tty of s) & (character id 9) & o & linefeed
                                end if
                            end repeat
                        end repeat
                    end repeat
                    return out
                end tell
                """]) else { return [:] }
        var titles: [String: String] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 1)
            if f.count == 2 { titles[String(f[0])] = String(f[1]).trimmingCharacters(in: .whitespaces) }
        }
        return titles
    }

    // A crashed session leaves its file behind with a stale status, so only live pids count.
    private static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .utility).async {
            let result = Self.fetch()
            DispatchQueue.main.async {
                self.loading = false
                switch result {
                case .success(let accounts):
                    self.accounts = accounts
                    self.error = nil
                    self.updatedAt = Date()
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
        }
    }

    private static func fetch() -> Result<[Account], Error> {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cli)
        proc.arguments = ["list", "--json"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return .success(try JSONDecoder().decode(Payload.self, from: data).accounts)
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - Notes

// One page of plain text, saved on every change. The file is read again each time the notes open,
// so an edit made in another editor is not overwritten.
final class Notes: ObservableObject {
    static let defaultFile = URL.applicationSupportDirectory.appending(path: "ClaudeNotch/notes.md")

    let file: URL
    @Published var text = "" { didSet { if text != saved { save() } } }
    @Published var problem: String?
    private var saved = ""

    init(file: URL = defaultFile) { self.file = file }

    func load() {
        saved = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        if text != saved { text = saved }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
            saved = text
            if problem != nil { problem = nil }
        } catch {
            problem = "Could not save the notes: \(error.localizedDescription)"
        }
    }
}

// MARK: - Terminal focus

// Finds the terminal app that owns a session's pid and brings that window to the front.
// iTerm2 and Terminal.app expose their tabs to AppleScript, so the tab with the session's tty is
// selected. Other terminals (Warp, Ghostty) have no tab API, so the app itself comes forward.
enum TerminalFocus {
    private static func info(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    static func tty(_ pid: Int32) -> String? {
        guard let dev = info(pid)?.kp_eproc.e_tdev, dev != -1, let name = devname(dev, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    // The first ancestor that is a regular app: iTerm2 above its iTermServer, Warp above its shell.
    static func app(_ pid: Int32) -> NSRunningApplication? {
        var p = pid
        for _ in 0..<16 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            guard let parent = info(p)?.kp_eproc.e_ppid, parent > 1 else { return nil }
            p = parent
        }
        return nil
    }

    // nil when the terminal came forward; otherwise a short message for the footer.
    static func focus(pid: Int32) -> String? {
        guard let app = app(pid) else { return "Could not find the terminal for this session" }
        let name = app.localizedName ?? "the terminal"
        if let tty = tty(pid), let script = script(bundle: app.bundleIdentifier, tty: tty) {
            var err: NSDictionary?
            let result = NSAppleScript(source: script)?.executeAndReturnError(&err)
            if result?.booleanValue == true { return nil }
            if (err?[NSAppleScript.errorNumber] as? Int) == -1743 {
                bringForward(app)
                return "Allow ClaudeNotch to control \(name): System Settings › Privacy › Automation"
            }
        }
        bringForward(app)
        return nil
    }

    // A background app cannot activate another one directly since macOS 14; a launch request can.
    private static func bringForward(_ app: NSRunningApplication) {
        guard let url = app.bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    private static func script(bundle: String?, tty: String) -> String? {
        switch bundle {
        case "com.googlecode.iterm2":
            return """
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is "\(tty)" then
                                select w
                                select t
                                select s
                                activate
                                return true
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return false
            """
        case "com.apple.Terminal":
            return """
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is "\(tty)" then
                            set selected of t to true
                            set index of w to 1
                            activate
                            return true
                        end if
                    end repeat
                end repeat
            end tell
            return false
            """
        default:
            return nil
        }
    }
}

// MARK: - Views

// Ink: the one neutral, at three text strengths and two fills. Every grey in the app is one of these,
// so the glass reads as one material and the two colours (`accent`, `alarm`) stand out.
enum Ink {
    static let primary = Color.primary.opacity(0.88)
    static let secondary = Color.primary.opacity(0.55)
    static let tertiary = Color.primary.opacity(0.34)
    static let hairline = Color.primary.opacity(0.08)
    static let fill = Color.primary.opacity(0.055)
    static let fillStrong = Color.primary.opacity(0.11)
}

// Four sizes of SF Pro. Every number that can change uses tabular digits, so it never shifts.
enum Fonts {
    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 12, weight: .medium)
    static let figure = Font.system(size: 13, weight: .semibold).monospacedDigit()
    static let caption = Font.system(size: 10.5, weight: .medium)
}

// A limit is critical from 90%, compared on the rounded % the app shows.
func critical(_ pct: Double) -> Bool { pct.rounded() >= 90 }

// The glass of the panel: Liquid Glass on macOS 26 and later, a behind-window blur before it.
// A warm tint, dense enough that the text stays legible over a busy wallpaper.
struct GlassBackground<S: Shape>: View {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    private var tint: Color {
        scheme == .dark ? Color(red: 0.07, green: 0.064, blue: 0.058).opacity(0.76)
                        : Color(red: 0.99, green: 0.982, blue: 0.968).opacity(0.72)
    }

    // Liquid Glass keeps its tint light, so a scrim over it gives the dark glass its depth.
    private var scrim: Color {
        scheme == .dark ? Color(red: 0.05, green: 0.045, blue: 0.04).opacity(0.5) : Color.white.opacity(0.22)
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular.tint(tint), in: shape).overlay(shape.fill(scrim))
        } else {
            fallback
        }
        #else
        fallback
        #endif
    }

    private var fallback: some View {
        BlurView().clipShape(shape).overlay(shape.fill(tint))
    }
}

struct BlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active  // the panel never becomes the active app, so the blur must not wait for it
        return v
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// The shared look of the small controls: an 8pt squircle that fills on hover and sinks on press.
struct ControlBackground: View {
    let on: Bool
    let hovering: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(on ? Ink.primary : hovering ? Ink.fillStrong : Ink.fill)
    }
}

// System, light or dark, as three icons in one well.
struct AppearancePicker: View {
    @Binding var value: Appearance

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Appearance.allCases, id: \.self) { a in
                let on = value == a
                Button { value = a } label: {
                    Image(systemName: a.icon)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(on ? Ink.primary : Ink.tertiary)
                        .frame(width: 24, height: 20)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Ink.fillStrong : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .pointerStyle(.link)
                .help(a == .system ? "Follow the system appearance" : "\(a.title) appearance")
                .accessibilityLabel(a == .system ? "Follow the system appearance" : "\(a.title) appearance")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Ink.fill))
        .animation(.easeOut(duration: 0.14), value: value)
    }
}

// Small sentence-case label over a group, with an optional count.
struct Eyebrow: View {
    let text: String
    var count: Int?

    var body: some View {
        HStack(spacing: 5) {
            Text(text)
            if let count { Text("\(count)").monospacedDigit() }
        }
        .font(Fonts.caption)
        .foregroundStyle(Ink.tertiary)
        .padding(.leading, 10)
        .accessibilityAddTraits(.isHeader)
    }
}

struct NotchShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: r.maxX - radius, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - radius), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

// The Claude starburst: rounded rays of uneven length around one centre.
// `wobble` 0 is the resting mark; 1 lets every ray breathe on its own beat of `phase`.
struct ClaudeMark: Shape {
    var phase: Double = 0
    var wobble: Double = 0
    static let rays: [Double] = [1.0, 0.74, 0.93, 0.68, 0.97, 0.79, 0.9, 0.7, 1.0, 0.77, 0.88, 0.72]

    func path(in r: CGRect) -> Path {
        let c = CGPoint(x: r.midX, y: r.midY)
        let radius = min(r.width, r.height) / 2
        let w = radius * 0.26
        var p = Path()
        for (i, length) in Self.rays.enumerated() {
            let angle = Double(i) / Double(Self.rays.count) * 2 * .pi - .pi / 2
            let beat = 0.5 + 0.5 * sin(phase * 4 + Double(i) * 1.7)
            let len = radius * length * (1 - wobble * 0.32 * beat) - w / 2
            let ray = Path(roundedRect: CGRect(x: -w / 2, y: -w / 2, width: len + w, height: w), cornerRadius: w / 2)
            p.addPath(ray, transform: CGAffineTransform(translationX: c.x, y: c.y).rotated(by: angle))
        }
        return p
    }
}

// Static mark when idle; while a session works it turns slowly and its rays breathe.
// Reduced motion keeps the static mark and lets the glow alone say "working".
// The motion is Core Animation on a CAShapeLayer, so it runs in the render server: a SwiftUI
// TimelineView or repeatForever re-rendered the hosting view every frame (6-18% CPU).
struct ClaudeLogo: View {
    let working: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MarkLayer(animating: working && !reduceMotion, glow: working)
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(working ? "Claude is working" : "Claude is idle")
    }
}

private struct MarkLayer: NSViewRepresentable {
    let animating: Bool
    let glow: Bool

    func makeNSView(context: Context) -> MarkView { MarkView() }
    func updateNSView(_ view: MarkView, context: Context) { view.set(animating: animating, glow: glow) }
}

final class MarkView: NSView {
    private let shape = CAShapeLayer()
    private var animating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shape.fillColor = brandOrange.cgColor
        shape.shadowColor = brandOrange.cgColor
        shape.shadowOffset = .zero
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        shape.frame = bounds
        shape.shadowRadius = bounds.width * 0.22
        shape.path = ClaudeMark().path(in: bounds).cgPath
        restart()
    }

    func set(animating: Bool, glow: Bool) {
        shape.shadowOpacity = glow ? 0.5 : 0
        guard animating != self.animating else { return }
        self.animating = animating
        restart()
    }

    private func restart() {
        shape.removeAllAnimations()
        guard animating, bounds.width > 0 else { return }
        // One beat of every ray is phase 0 to pi/2 (rays run at 4x phase), so the loop is seamless.
        let breathe = CAKeyframeAnimation(keyPath: "path")
        breathe.values = (0...24).map { ClaudeMark(phase: Double($0) / 24 * .pi / 2, wobble: 1).path(in: bounds).cgPath }
        breathe.duration = 1.4
        breathe.repeatCount = .infinity
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi  // clockwise on screen
        spin.duration = 8
        spin.repeatCount = .infinity
        for anim in [breathe, spin] as [CAAnimation] {
            anim.isRemovedOnCompletion = false
            shape.add(anim, forKey: (anim as? CAPropertyAnimation)?.keyPath)
        }
    }
}

// A clay dot that pulses while a session waits for you. Reduced motion keeps it lit and still.
struct PulseDot: NSViewRepresentable {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ view: PulseView, context: Context) { view.set(animating: !reduceMotion) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulseView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class PulseView: NSView {
    private let dot = CALayer()
    private var animating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dot.backgroundColor = brandOrange.cgColor
        dot.shadowColor = brandOrange.cgColor
        dot.shadowOffset = .zero
        dot.shadowOpacity = 0.8
        layer?.addSublayer(dot)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        dot.frame = bounds
        dot.cornerRadius = bounds.width / 2
        dot.shadowRadius = bounds.width * 0.5
        restart()
    }

    func set(animating: Bool) {
        guard animating != self.animating else { return }
        self.animating = animating
        restart()
    }

    private func restart() {
        dot.removeAllAnimations()
        guard animating, bounds.width > 0 else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.3
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        dot.add(pulse, forKey: "pulse")
    }
}

// One limit in the account table: the % over a thin bar, and the time until it resets.
// Folded, only the % shows. Ink below 90%, the alarm from 90%.
struct Meter: View {
    let title: String
    let limit: Limit?  // nil: the API sent no data for this window
    var folded = false

    private static let bar: CGFloat = 3

    var body: some View {
        let tone = limit.map { critical($0.pct) ? alarm : Ink.primary } ?? Ink.tertiary
        VStack(alignment: .leading, spacing: 5) {
            Text(limit.map { "\(Int($0.pct.rounded()))%" } ?? "–")
                .font(Fonts.figure)
                .foregroundStyle(tone)
            if !folded {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Ink.fillStrong)
                        if let limit, limit.pct > 0 {
                            Capsule().fill(critical(limit.pct) ? alarm : Ink.secondary)
                                .frame(width: max(Self.bar, g.size.width * min(limit.pct, 100) / 100))
                        }
                    }
                }
                .frame(height: Self.bar)
                Text(limit?.countdown ?? " ")
                    .font(Fonts.caption.monospacedDigit())
                    .foregroundStyle(Ink.tertiary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) \(limit.map { "\(Int($0.pct.rounded())) percent" } ?? "no data")")
        .accessibilityValue(limit?.countdown.map { "resets in \($0)" } ?? "")
    }
}

// Presses sink a touch; reduced motion keeps the colour change and drops the scale.
struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// Header toggle for mode lembur. Off: "Lembur". On: filled ink, with a countdown once everything is quiet.
struct LemburToggle: View {
    let on: Bool
    let sleepAt: Date?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: on ? "moon.zzz.fill" : "moon.zzz")
                if on, let sleepAt {
                    let now = Date()
                    Text("Sleep")
                    Text(timerInterval: now...max(sleepAt, now), countsDown: true).monospacedDigit()
                } else {
                    Text("Lembur")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(on ? onInk : hovering ? Ink.primary : Ink.secondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(ControlBackground(on: on, hovering: hovering))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(on ? "Mode lembur is on. Click to cancel. The Mac stays awake, then sleeps once every agent stops."
                 : "Keep the Mac awake until every Claude agent on this Mac stops, then sleep it.")
        .accessibilityLabel(on ? "Mode lembur on" : "Mode lembur off")
        .accessibilityHint(on ? "Cancels mode lembur" : "Keeps the Mac awake until every agent stops, then sleeps it")
    }
}

// Header button for a free limit reset. The usage API does not report the resets an account has,
// and the reset itself has no public endpoint, so the button opens the usage page of claude.ai,
// where "Reset for free" sits under "Limit resets". The page is for the account signed in there.
struct ResetLimitButton: View {
    static let url = URL(string: "https://claude.ai/settings/usage")!
    @State private var hovering = false

    var body: some View {
        Button { NSWorkspace.shared.open(Self.url) } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.counterclockwise")
                Text("Reset for free")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(hovering ? Ink.primary : Ink.secondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(ControlBackground(on: false, hovering: hovering))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help("Open the usage page of claude.ai to reset your limits for free")
        .accessibilityLabel("Reset for free")
        .accessibilityHint("Opens the usage page of claude.ai in the browser")
    }
}

// Header toggle for the notes: a pencil in a square, filled while the notes are open.
struct NotesToggle: View {
    let on: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(on ? onInk : hovering ? Ink.primary : Ink.secondary)
                .frame(width: 26, height: 26)
                .background(ControlBackground(on: on, hovering: hovering))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(on ? "Close the notes" : "Notes: write anything, it saves as you type")
        .accessibilityLabel(on ? "Close notes" : "Notes")
    }
}

// The notes page. It takes the keyboard when it opens. Esc or a click outside the notch gives it back.
struct NotesView: View {
    @ObservedObject var notes: Notes
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                // TextEditor insets its text by the line fragment padding, 5pt.
                if notes.text.isEmpty {
                    Text("Write a note").foregroundStyle(Ink.tertiary).padding(.leading, 5)
                }
                TextEditor(text: $notes.text)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .focusEffectDisabled()
                    .accessibilityLabel("Notes")
            }
            .font(.system(size: 12.5))
            .lineSpacing(3)
            .foregroundStyle(Ink.primary)
            .padding(10)
            .frame(height: 260)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.fill))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(focused ? Ink.fillStrong : .clear, lineWidth: 1))
            Text(notes.problem ?? "Saves as you type · Esc to close")
                .font(Fonts.caption)
                .foregroundStyle(notes.problem == nil ? Ink.tertiary : alarm)
                .lineLimit(2)
                .padding(.leading, 10)
                .help("Saved in \(notes.file.path)")
        }
        .onAppear { focused = true }
        .transition(.opacity)
    }
}

// Folds an account row to its numbers and back. Shown while the pointer is on the row.
struct MinimizeButton: View {
    let minimized: Bool
    let account: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: minimized ? "chevron.down" : "chevron.up")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(hovering ? Ink.primary : Ink.tertiary)
                .frame(width: 18, height: 18)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hovering ? Ink.fillStrong : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(minimized ? "Show the bars" : "Fold to the numbers")
        .accessibilityLabel(minimized ? "Expand account \(account)" : "Minimize account \(account)")
    }
}

// One row of the account table: who the account is and what runs on it, then one column per limit.
// The columns are the same on every row (see `RootView.columns`), so every limit lines up.
struct AccountRow: View {
    let account: Account
    let columns: [String]
    let working: Int
    let waiting: Int
    let targets: [Session]  // open sessions of this account, working first
    let minimized: Bool
    let onOpen: () -> Void
    let onMinimize: () -> Void
    @State private var hovering = false
    @State private var app: String?

    static let nameWidth: CGFloat = 116
    private var clickable: Bool { !targets.isEmpty }
    private var lit: Bool { hovering && clickable }

    var body: some View {
        let limits = Dictionary(Self.meters(account).map { ($0.title, $0.limit) }, uniquingKeysWith: { a, _ in a })
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        badge
                        Text(account.label).font(Fonts.body).foregroundStyle(Ink.primary).lineLimit(1)
                        // Folded to one line, the status is a dot: clay when a session needs you.
                        if minimized && (waiting > 0 || working > 0) {
                            let label = waiting > 0 ? "\(waiting) needs you" : "\(working) working"
                            Circle().fill(waiting > 0 ? accent : Ink.secondary).frame(width: 5, height: 5)
                                .help(label).accessibilityLabel(label)
                        }
                    }
                    .padding(.trailing, 18)  // the fold button sits here
                    if !minimized {
                        status.font(Fonts.caption).lineLimit(1).padding(.leading, 25)
                    }
                }
                .frame(width: Self.nameWidth, alignment: .leading)
                if account.usage == nil, let s = account.usageStatus, s != "ok" {
                    Text("Usage \(s)").font(Fonts.caption).foregroundStyle(Ink.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                } else {
                    ForEach(columns, id: \.self) { c in
                        if let limit = limits[c] {
                            Meter(title: c, limit: limit, folded: minimized)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 9).padding(.bottom, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(lit ? Ink.fill : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .disabled(!clickable)
        // Over the row, not inside its label, so its click never opens the terminal.
        .overlay(alignment: .topLeading) {
            MinimizeButton(minimized: minimized, account: account.number, action: onMinimize)
                .opacity(hovering ? 1 : 0)
                .padding(.leading, 10 + Self.nameWidth - 18).padding(.top, 8)
        }
        .onHover { inside in
            if inside, let first = targets.first { app = TerminalFocus.app(first.pid)?.localizedName ?? "Terminal" }
            hovering = inside
        }
        .pointerStyle(clickable ? .link : nil)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .help(targets.count > 1 ? "Click to open its terminal. Click again for the next of \(targets.count) sessions." : "")
        .accessibilityLabel("Account \(account.number), \(account.label)\(account.active ? ", default" : "")")
        .accessibilityHint(clickable ? "Opens its terminal" : "No open session")
    }

    // The number, filled for the default account: the one in ~/.claude that a plain `claude` runs as.
    private var badge: some View {
        Text("\(account.number)")
            .font(.system(size: 10, weight: .semibold).monospacedDigit())
            .foregroundStyle(account.active ? onInk : Ink.secondary)
            .frame(width: 18, height: 18)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(account.active ? Ink.primary : Ink.fillStrong))
            .help(account.active ? "Default: the account in ~/.claude, what a plain `claude` runs as" : "")
    }

    // Under the name: where a click goes while you point at it, else whether a session needs you or works.
    @ViewBuilder private var status: some View {
        if lit, let app {
            Text("Open in \(app)\(targets.count > 1 ? " · \(targets.count)" : "") ↗").foregroundStyle(Ink.secondary)
        } else if waiting > 0 {
            // One line fits one state: the one that needs you wins.
            Text("\(waiting) needs you").foregroundStyle(accent)
        } else if working > 0 {
            Text("\(working) working").foregroundStyle(Ink.secondary)
        } else if hovering {
            Text("No open session").foregroundStyle(Ink.tertiary)
        } else {
            Text(account.active ? "Default" : "Idle").foregroundStyle(Ink.tertiary)
        }
    }

    // The limits of an account, in column order. The 5-hour window hides from 90% weekly and the
    // model limits from 100% (see `Usage.showsFiveHour`).
    static func meters(_ account: Account) -> [(title: String, limit: Limit?)] {
        let usage = account.usage
        var out: [(title: String, limit: Limit?)] = []
        if usage?.showsFiveHour ?? true { out.append(("5-hour", usage?.fiveHour)) }
        // Team-plan seats report no 7d window, so the column only shows when the API sends one.
        if let w = usage?.sevenDay { out.append(("Weekly", w)) }
        // One column per model-scoped weekly limit, titled with the model's name ("Fable").
        if usage?.showsScoped ?? true { out += (usage?.scoped ?? []).map { ($0.name ?? "Model", $0) } }
        return out
    }
}

// One external disk: its volume, its model, the state and the temperature. Red only when hot.
struct DriveRow: View {
    let drive: Drive

    var body: some View {
        let tone = drive.isHot ? alarm : Ink.secondary
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tone)
                .frame(width: 12)
            Text(drive.name).font(Fonts.body).foregroundStyle(Ink.primary).lineLimit(1)
            Text(drive.model).font(Fonts.caption).foregroundStyle(Ink.tertiary).lineLimit(1)
            Spacer(minLength: 6)
            Text(drive.state).font(Fonts.caption).foregroundStyle(tone)
            Text("\(drive.celsius)°C").font(Fonts.figure).foregroundStyle(drive.isHot ? alarm : Ink.primary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(drive.name), \(drive.celsius) degrees Celsius, \(drive.state)")
    }
}

struct SessionRow: View {
    let session: Session
    let account: Int?
    let onOpen: () -> Void
    @State private var hovering = false

    // A waiting session names what it waits for; a working one only names an unusual status.
    private var label: String? {
        session.needsYou ? session.ask : session.status != "busy" ? session.status : nil
    }

    // A session that needs you is the one place the accent fills a surface.
    private var background: Color {
        session.needsYou ? accent.opacity(hovering ? 0.18 : 0.11) : hovering ? Ink.fill : .clear
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Circle().fill(session.needsYou ? accent : Ink.tertiary).frame(width: 6, height: 6)
                Text(session.name).font(Fonts.body).foregroundStyle(Ink.primary).lineLimit(1)
                Text(session.folder).font(Fonts.caption).foregroundStyle(Ink.tertiary).lineLimit(1)
                Spacer(minLength: 6)
                if let label {
                    Text(label).font(Fonts.caption).foregroundStyle(session.needsYou ? accent : Ink.secondary)
                }
                if let n = account {
                    Text("#\(n)").font(Fonts.caption.monospacedDigit()).foregroundStyle(Ink.tertiary)
                }
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(session.needsYou ? accent : Ink.secondary)
                    .opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(background))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .animation(.easeOut(duration: 0.14), value: hovering)
        .accessibilityHint("Opens its terminal")
    }
}

struct RootView: View {
    @ObservedObject var model: Model
    let notes: Notes
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let setNotes: (Bool) -> Void
    static let wing: CGFloat = 84
    static let maxSessions = 5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        content
            .background(shape)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { model.contentSize = $0 }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.working)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.needsYou)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.lembur)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.notesOpen)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.minimized)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.drives.map(\.disk))
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82), value: model.hottestDrive?.disk)
    }

    // Closed in the dark appearance, the shape is black like the hardware it hides. Otherwise it is
    // glass up to the top edge, and the hardware notch reads as a cutout in it. In the light
    // appearance the closed glass morphs into the open glass. A hairline draws the edge on any
    // wallpaper, and a soft shadow lifts the shape off the menu bar.
    @ViewBuilder private var shape: some View {
        if scheme == .dark && !model.expanded {
            NotchShape(radius: 10).fill(.black).transition(.opacity)
        } else {
            let open = model.expanded
            let s = NotchShape(radius: open ? 22 : 10)
            let shade = scheme == .dark ? Color.black.opacity(0.45) : Color(red: 0.24, green: 0.2, blue: 0.16).opacity(0.18)
            GlassBackground(shape: s)
                .overlay(s.stroke(Ink.hairline, lineWidth: 0.5))
                .shadow(color: shade, radius: open ? 24 : 6, y: open ? 10 : 2)
                .transition(.opacity)
        }
    }

    @ViewBuilder private var content: some View {
        if model.expanded {
            VStack(alignment: .leading, spacing: 18) {
                header
                if model.notesOpen {
                    NotesView(notes: notes)
                } else {
                    if !model.needsYou.isEmpty { sessionList("Needs you", model.needsYou) }
                    if !model.working.isEmpty { sessionList("Working", model.working) }
                    accounts
                    if !model.drives.isEmpty { drives }
                    footer
                }
            }
            .padding(.top, notchHeight + 14)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
            .frame(width: 400)
            .transition(.opacity)
        } else {
            HStack(spacing: 0) {
                statusWing
                Color.clear.frame(width: notchWidth)
                usageWing
            }
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(Ink.primary)
            .frame(height: notchHeight)
            .transition(.opacity)
        }
    }

    private var header: some View {
        let n = model.working.count
        let w = model.needsYou.count
        return HStack(spacing: 10) {
            ClaudeLogo(working: n > 0, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text("Claude").font(Fonts.title).tracking(-0.2).foregroundStyle(Ink.primary)
                summary(working: n, waiting: w)
                    .font(Fonts.caption)
                    .contentTransition(.opacity)
            }
            Spacer()
            HStack(spacing: 6) {
                ResetLimitButton()
                NotesToggle(on: model.notesOpen) { setNotes(!model.notesOpen) }
                LemburToggle(on: model.lembur, sleepAt: model.sleepAt) { model.toggleLembur() }
            }
        }
        .padding(.horizontal, 6)
    }

    private func summary(working n: Int, waiting w: Int) -> Text {
        if w == 0 && n == 0 { return Text("Idle").foregroundStyle(Ink.tertiary) }
        let ask = Text("\(w) needs you").foregroundStyle(accent)
        let work = Text("\(n) working").foregroundStyle(Ink.secondary)
        if w > 0 && n > 0 { return ask + Text("  ·  ").foregroundStyle(Ink.tertiary) + work }
        return w > 0 ? ask : work
    }

    private func sessionList(_ title: String, _ list: [Session]) -> some View {
        let shown = list.prefix(Self.maxSessions)
        let rest = list.count - shown.count
        return VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: title, count: list.count)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(shown) { s in SessionRow(session: s, account: model.accountOf(s)) { model.open(s) } }
                if rest > 0 {
                    Text("\(rest) more").font(Fonts.caption).foregroundStyle(Ink.tertiary)
                        .padding(.leading, 24).padding(.vertical, 2)
                }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // Every limit any account reports, as one column each: 5-hour, weekly, then the model limits.
    private var columns: [String] {
        var out: [String] = []
        for a in model.accounts {
            for m in AccountRow.meters(a) where !out.contains(m.title) { out.append(m.title) }
        }
        func rank(_ t: String) -> Int { t == "5-hour" ? 0 : t == "Weekly" ? 1 : 2 }
        return out.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private var accounts: some View {
        let cols = columns
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Accounts").frame(width: AccountRow.nameWidth, alignment: .leading)
                ForEach(cols, id: \.self) { Text($0).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .font(Fonts.caption)
            .foregroundStyle(Ink.tertiary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(Array(model.accounts.enumerated()), id: \.element.id) { i, a in
                    if i > 0 { Rectangle().fill(Ink.hairline).frame(height: 0.5).padding(.horizontal, 10) }
                    AccountRow(account: a, columns: cols,
                               working: model.workingCount(account: a.number),
                               waiting: model.needsYouCount(account: a.number),
                               targets: model.sessions(account: a.number),
                               minimized: model.minimized.contains(a.number),
                               onOpen: { model.open(account: a.number) },
                               onMinimize: { model.toggleMinimized(a.number) })
                }
            }
        }
    }

    private var drives: some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: "Drives")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.drives) { DriveRow(drive: $0) }
            }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let notice = model.notice {
                Text(notice).foregroundStyle(alarm).lineLimit(2)
            } else if let err = model.error {
                Text(err).foregroundStyle(alarm).lineLimit(2)
            } else if model.lembur {
                Text(model.sleepAt == nil ? "Lembur: waiting for every agent to stop"
                                          : "Lembur: all quiet. Any activity restarts the countdown")
                    .foregroundStyle(Ink.secondary)
            } else if let t = model.updatedAt {
                Text("Updated \(t.formatted(date: .omitted, time: .shortened))")
            }
            Spacer()
            AppearancePicker(value: $model.appearance)
        }
        .font(Fonts.caption)
        .foregroundStyle(Ink.tertiary)
        .padding(.leading, 10)
    }

    // Left of the notch: the Claude mark, how many sessions work, and a pulsing clay dot with a
    // count when a session waits for your answer.
    private var statusWing: some View {
        let n = model.working.count
        let w = model.needsYou.count
        return HStack(spacing: 6) {
            ClaudeLogo(working: n > 0, size: 14)
            if n > 0 {
                Text("\(n)").transition(.opacity.combined(with: .scale))
            }
            if w > 0 {
                HStack(spacing: 4) {
                    PulseDot(size: 5)
                    Text("\(w)").foregroundStyle(accent)
                }
                .transition(.opacity.combined(with: .scale))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(w) session\(w == 1 ? "" : "s") waiting for you")
            }
            if model.lembur {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Ink.secondary)
                    .transition(.opacity.combined(with: .scale))
                    .accessibilityLabel("Mode lembur on")
            }
            if let hot = model.hottestDrive {
                HStack(spacing: 2) {
                    Image(systemName: "thermometer.medium").font(.system(size: 9, weight: .semibold))
                    Text("\(hot.celsius)°")
                }
                .foregroundStyle(alarm)
                .transition(.opacity.combined(with: .scale))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(hot.name) is hot, \(hot.celsius) degrees Celsius")
            }
        }
        .frame(width: Self.wing)
    }

    // Right of the notch: one tick per account (the active one lit), then the active account's %.
    // Each tick reads the account's 5h window, or its weekly one once the 5h one hides.
    private var usageWing: some View {
        let head = model.active?.usage?.headline
        let pct = head?.limit?.pct
        return HStack(spacing: 7) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(model.accounts) { a in
                    let p = a.usage?.headline.limit?.pct ?? 0
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 1).fill(Ink.fillStrong)
                        RoundedRectangle(cornerRadius: 1).fill(critical(p) ? alarm : Ink.primary)
                            .frame(height: max(1.5, 12 * min(p, 100) / 100))
                    }
                    .frame(width: 2.5, height: 12)
                    .opacity(a.active ? 1 : 0.45)
                }
            }
            .accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                if let head, head.title != "5h" {
                    Text(head.title).font(.system(size: 9, weight: .medium)).foregroundStyle(Ink.tertiary)
                }
                Text(pct.map { "\(Int($0.rounded()))%" } ?? "–")
                    .foregroundStyle(pct.map { critical($0) ? alarm : Ink.primary } ?? Ink.tertiary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(pct.map { "\(head?.title == "7d" ? "Weekly" : "5-hour") usage \(Int($0.rounded())) percent" }
                                ?? "No usage data")
        }
        .frame(width: Self.wing)
    }
}

// MARK: - Window

// The panel takes the keyboard only while the notes are open, so a click on a row never takes it
// from your terminal. As a nonactivating panel it never makes ClaudeNotch the active app.
final class NotchPanel: NSPanel {
    var keyable = false
    var onEscape: (() -> Void)?
    var onResignKey: (() -> Void)?

    override var canBecomeKey: Bool { keyable }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    // Esc closes the notes. The text view would otherwise use it to offer word completions.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, let onEscape {
            onEscape()
            return
        }
        super.sendEvent(event)
    }

    // The app has no menu bar, so the Edit shortcuts that a menu would send to the text go from here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let action: Selector? = switch (event.modifierFlags.intersection([.command, .shift, .option, .control]),
                                        event.charactersIgnoringModifiers ?? "") {
        case ([.command], "x"): #selector(NSText.cut(_:))
        case ([.command], "c"): #selector(NSText.copy(_:))
        case ([.command], "v"): #selector(NSText.paste(_:))
        case ([.command], "a"): #selector(NSText.selectAll(_:))
        case ([.command], "z"): Selector(("undo:"))
        case ([.command, .shift], "Z"): Selector(("redo:"))
        default: nil
        }
        if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

// Once the panel takes mouse events the global monitor goes quiet over it, so the view reports
// moves itself. First mouse: a click on a row works while another app is frontmost.
final class HostingView: NSHostingView<RootView> {
    var onMouseMove: (() -> Void)?
    private var tracker: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracker { removeTrackingArea(tracker) }
        let t = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracker = t
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMouseMove?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseMove?()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    let notes = Notes()
    var panel: NotchPanel!
    var collapseWork: DispatchWorkItem?
    var appearanceSink: AnyCancellable?
    // Wider and taller than the open shape, so its drop shadow and a long session list both fit.
    static let panelSize = CGSize(width: 460, height: 760)

    func applicationDidFinishLaunching(_ note: Notification) {
        buildPanel()
        appearanceSink = model.$appearance.dropFirst().sink { [weak self] in self?.panel.appearance = $0.nsAppearance }
        model.refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.model.refresh() }
        // Session files are a handful of tiny JSON reads, so a 1s poll keeps the logo honest.
        model.refreshSessions()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.model.refreshSessions() }
        // A temperature moves slowly, so 30s is enough. A mount or an unmount reads at once.
        model.refreshDrives()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.model.refreshDrives() }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.model.refreshDrives() }
        }
        NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in self?.trackMouse() }
        // While the notes hold the keyboard, ClaudeNotch is the active app, so a move can come here
        // rather than to the app below.
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] e in
            self?.trackMouse()
            return e
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.buildPanel() }
    }

    var screen: NSScreen {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    var notchSize: CGSize {
        let s = screen
        guard s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea else {
            return CGSize(width: 180, height: NSStatusBar.system.thickness)
        }
        return CGSize(width: s.frame.width - l.width - r.width, height: s.safeAreaInsets.top)
    }

    func buildPanel() {
        panel?.orderOut(nil)
        let size = Self.panelSize
        let f = screen.frame
        panel = NotchPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height,
                                               width: size.width, height: size.height),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // nil follows the system. The notes draw their caret and selection for this appearance.
        panel.appearance = model.appearance.nsAppearance
        panel.keyable = model.notesOpen
        panel.onEscape = { [weak self] in self?.setNotes(false) }
        panel.onResignKey = { [weak self] in self?.trackMouse() }
        let n = notchSize
        let host = HostingView(rootView: RootView(model: model, notes: notes, notchWidth: n.width,
                                                  notchHeight: n.height) { [weak self] in self?.setNotes($0) })
        host.onMouseMove = { [weak self] in self?.trackMouse() }
        panel.contentView = host
        panel.orderFrontRegardless()
    }

    // Visible shape in screen coordinates, anchored to the top center of the panel.
    var hotRect: NSRect {
        let size = model.contentSize
        let f = panel.frame
        return NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height)
    }

    func trackMouse() {
        let inside = hotRect.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        // While you type a note, the panel holds the keyboard and stays open wherever the pointer goes.
        let typing = panel.isKeyWindow
        if inside {
            collapseWork?.cancel()
            collapseWork = nil
            if !model.expanded {
                setExpanded(true)
                model.refresh()
            }
        } else if model.expanded, collapseWork == nil, !typing {
            let work = DispatchWorkItem { [weak self] in
                self?.collapseWork = nil
                self?.setExpanded(false)
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        // Clicks land only on the open shape; everywhere else they fall through to the app below.
        panel.ignoresMouseEvents = !(inside && model.expanded)
    }

    func setExpanded(_ value: Bool) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            model.expanded = value
        } else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { model.expanded = value }
        }
        // The next hover opens on the sessions again, not on the notes.
        if !value { setNotes(false) }
    }

    // Opening the notes gives the panel the keyboard. Closing gives it back to the app you were in:
    // a window gives up the keyboard when it leaves the screen, so the panel steps out and back in.
    func setNotes(_ open: Bool) {
        guard open != model.notesOpen else { return }
        if open { notes.load() }
        model.notesOpen = open
        panel.keyable = open
        if open {
            panel.makeKey()
        } else if panel.isKeyWindow {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }
}

@main
struct ClaudeNotchApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
