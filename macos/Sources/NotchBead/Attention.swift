import AppKit

/// Something an agent app is waiting on you for: a reply or approval, a finished run you haven't
/// looked at, or an error. Items are worked out fresh on every poll, so one disappears by itself
/// as soon as its app no longer reports it.
struct AttentionItem: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Stopped to ask you something: approval, a choice, a reply.
        case waiting
        case finished
        case failed
    }

    enum Source: String, Sendable {
        case orca = "Orca"
        case workBuddy = "WorkBuddy"
        case chatGPT = "ChatGPT"

        /// The app whose icon stands for this source beside Bead.
        var bundleID: String {
            switch self {
            case .orca: OrcaAttention.bundleID
            case .workBuddy: WorkBuddyAttention.bundleID
            case .chatGPT: ChatGPTAttention.bundleID
            }
        }

        /// Each source once, in the order its first item appears.
        static func distinct(in items: [AttentionItem]) -> [Source] {
            var seen = Set<Source>()
            return items.map(\.source).filter { seen.insert($0).inserted }
        }
    }

    /// Changes when the same pane or session needs you again, so a dismissal covers one occasion only.
    var id: String
    var source: Source
    var kind: Kind
    /// The conversation or session name.
    var title: String
    /// The project it belongs to.
    var project: String?
    /// Which agent, such as "claude" or "pi".
    var agent: String?
    var since: Date
    /// How to bring you to it.
    var target: Target

    enum Target: Equatable, Sendable {
        case orcaPane(paneKey: String)
        /// A chat in one of Orca's bots: it opens on the bot's Home, by the bot's name.
        case orcaBot(name: String)
        /// A bot group's room: a folder workspace, opened through the bridge plugin; the bot's Home
        /// when that can't be done.
        case orcaRoom(path: String, bot: String)
        case app(bundleID: String)
    }
}

// MARK: - Orca

/// Reads Orca's own view of its agents with its bundled CLI (`orca worktree ps --json`).
/// Two signals for "finished and you haven't seen it": Orca's own unread mark on a workspace, and
/// NotchBead watching each agent go from working to done. The second is needed because Orca counts
/// a workspace open in any of its windows as seen, so a reply in another Orca window never goes unread.
enum OrcaAttention {
    static let bundleID = "com.stablyai.orca"
    static let cli = "/Applications/Orca.app/Contents/Resources/bin/orca"

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: cli) }

    struct Status: Sendable {
        var items: [AttentionItem] = []
        /// Agents busy right now, anywhere in Orca: Bead runs while there are any.
        var working = 0
        var worktrees: [Worktree] = []
    }

    /// nil when Orca is running but couldn't be read this time; the caller keeps what it had.
    static func scan(orcaIsFrontmost: Bool, focusedPane: String?) -> Status? {
        guard isInstalled, isRunning else { return Status() }
        let result = Shell.run(cli, ["worktree", "ps", "--json"])
        guard result.status == 0 else { return nil }
        let data = Data(result.output.utf8)
        return Status(items: parse(data, orcaIsFrontmost: orcaIsFrontmost, focusedPane: focusedPane),
                      working: workingCount(data), worktrees: decode(data))
    }

    static func decode(_ data: Data) -> [Worktree] {
        ((try? JSONDecoder().decode(Response.self, from: data))?.result.worktrees ?? []).filter { $0.isArchived != true }
    }

    static func workingCount(_ data: Data) -> Int {
        decode(data).flatMap { $0.agents ?? [] }.filter { $0.isYours && $0.current == "working" }.count
    }

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    struct Response: Decodable {
        struct Result: Decodable { var worktrees: [Worktree] }
        var result: Result
    }

    struct Worktree: Decodable, Sendable {
        var worktreeId: String
        var repo: String?
        var path: String?
        var displayName: String?
        var isArchived: Bool?
        var isActive: Bool?
        var unread: Bool?
        var agents: [Agent]?
        /// Set on a bot's Home workspace: the bot's name.
        var bot: String?
    }

    /// Only names and states are decoded; prompts, tool input and replies are left alone.
    struct Agent: Decodable, Sendable {
        var paneKey: String
        var state: String?
        /// For Claude: the main conversation's own state. The top-level state can stay "working"
        /// for hours because of background subagents, so this one is trusted first.
        var mainAgent: MainState?
        /// Set on workers started by another agent (orchestration); they report to that agent, not to you.
        var parentPaneKey: String?
        var agentType: String?
        var conversationName: String?
        var displayName: String?
        var taskTitle: String?
        var stateStartedAt: Double?
        var interrupted: Bool?
        var orcaSessionId: String?

        struct MainState: Decodable, Sendable { var state: String?; var stateStartedAt: Double? }

        var current: String { (mainAgent?.state ?? state ?? "").lowercased() }
        /// When it reached its current state, by the main conversation when there is one.
        var finishedAt: Double { mainAgent?.stateStartedAt ?? stateStartedAt ?? 0 }
        var isYours: Bool { parentPaneKey?.isEmpty ?? true }
        /// A bot answering in a bot group. The group's talk is between the bots; a member's turn
        /// ending is no news for you, only one that waits on you or fails is.
        var isGroupMember: Bool {
            (orcaSessionId ?? "").hasPrefix("bot-group-member-") || paneKey.hasPrefix("structured-agent-session-bot-group-member-")
        }
        var key: String { "\(paneKey)|\(agentType ?? "")" }
    }

    /// Waiting and error states, plus Orca's own unread mark. `focusedPane` is the pane you last
    /// sent something in (see `Memory`); when known, it decides what you're looking at while Orca is
    /// in front, since Orca can't say which window or pane has your attention.
    static func parse(_ data: Data, orcaIsFrontmost: Bool, focusedPane: String? = nil) -> [AttentionItem] {
        guard (try? JSONDecoder().decode(Response.self, from: data)) != nil else { return [] }
        var items: [AttentionItem] = []
        for worktree in decode(data) {
            let workspaceOnScreen = orcaIsFrontmost && worktree.isActive == true
            let project = projectName(worktree)
            let agents = (worktree.agents ?? []).filter(\.isYours)
            let bot = worktree.bot
            var flagged = false
            for agent in agents {
                let looking = orcaIsFrontmost && (focusedPane.map { $0 == agent.paneKey } ?? workspaceOnScreen)
                guard !looking else { continue }
                let kind: AttentionItem.Kind
                switch agent.current {
                case "waiting", "blocked", "needs-input", "needs_input", "permission": kind = .waiting
                case "error", "failed": kind = .failed
                default: continue
                }
                flagged = true
                items.append(item(for: agent, kind: kind, project: project, bot: bot))
            }
            // Unread is per workspace; name it after the agent that finished last. By the main
            // conversation's time, like the item's id: Claude's top-level time can be hours old, which
            // pinned this on an earlier finish in another pane, so one reply showed as two.
            // A bot's Home goes unread when its group members talk too; when the newest finish there
            // is a group member's, the mark is theirs, not a reply to you.
            if worktree.unread == true, !flagged, !workspaceOnScreen,
               let latest = agents.filter({ $0.current == "done" }).max(by: { $0.finishedAt < $1.finishedAt }),
               !latest.isGroupMember {
                items.append(item(for: latest, kind: .finished, project: project, bot: bot))
            }
        }
        return items
    }

    /// What NotchBead remembers between polls.
    struct Memory: Equatable, Sendable {
        /// Each agent's state at the last poll; nil before the first poll.
        var states: [String: String]?
        /// When each pane last started working: the newest is where you last sent something.
        var started: [String: Date] = [:]
        /// Finished items found by watching states, by agent.
        var items: [String: AttentionItem] = [:]

        var focusedPane: String? { started.max { $0.value < $1.value }?.key }
    }

    /// An agent of yours going from working to done is a finished item, unless you're looking at it:
    /// Orca is in front showing its workspace, or it's the pane you last sent something in. It goes
    /// when you look at it that way, when the agent works again, when you click it, or when the pane closes.
    static func step(_ memory: Memory, worktrees: [Worktree], orcaIsFrontmost: Bool, now: Date = .now) -> Memory {
        var next = memory
        var states: [String: String] = [:]
        for worktree in worktrees {
            let workspaceOnScreen = orcaIsFrontmost && worktree.isActive == true
            for agent in (worktree.agents ?? []) where agent.isYours {
                defer {
                    if workspaceOnScreen || (orcaIsFrontmost && next.focusedPane == agent.paneKey) { next.items[agent.key] = nil }
                }
                let state = agent.current
                states[agent.key] = state
                guard let known = memory.states else { continue }
                let before = known[agent.key]
                if state == "working" {
                    // A group member starts on the bots' say, not yours, so it isn't where you're typing.
                    if before != "working", !agent.isGroupMember { next.started[agent.paneKey] = now }
                    next.items[agent.key] = nil
                } else if state == "done", before == "working", !agent.isGroupMember {
                    next.items[agent.key] = item(for: agent, kind: .finished, project: projectName(worktree), bot: worktree.bot)
                }
            }
        }
        next.items = next.items.filter { states[$0.key] != nil }
        let panes = Set(states.keys.map { String($0.split(separator: "|", maxSplits: 1).first ?? "") })
        next.started = next.started.filter { panes.contains($0.key) }
        next.states = states
        return next
    }

    private static func item(for agent: Agent, kind: AttentionItem.Kind, project: String?, bot: String? = nil) -> AttentionItem {
        // The main conversation's own start time: Claude's top-level one can stay put for hours, which
        // gave every finish in that pane the same id, so later ones never chimed.
        let started = agent.finishedAt
        let title = [agent.taskTitle, agent.displayName, agent.conversationName]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? agent.agentType?.capitalized ?? "Agent"
        return AttentionItem(
            id: "orca:\(agent.paneKey):\(kind):\(Int(started))",
            source: .orca,
            kind: kind,
            title: title,
            project: project,
            agent: agent.agentType,
            since: Date(timeIntervalSince1970: started / 1000),
            // A bot's chats aren't terminals, so `terminal switch` can't reach them; the bot's Home can.
            target: bot.flatMap { $0.isEmpty ? nil : .orcaBot(name: $0) } ?? .orcaPane(paneKey: agent.paneKey)
        )
    }

    /// The repository's name; the worktree folder when there isn't one.
    private static func projectName(_ worktree: Worktree) -> String? {
        if let repo = worktree.repo, !repo.isEmpty { return URL(fileURLWithPath: repo).lastPathComponent }
        return worktree.path.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    /// Brings Orca forward, then switches it to the pane. paneKey is "<tab id>:<pane id>".
    /// In that order, like Orca's own notifications: a pane switched to while Orca's window
    /// isn't focused often doesn't get the keyboard, so you'd have to click it before typing.
    static func open(paneKey: String) {
        Task { @MainActor in activate(bundleID: bundleID) }
        let parts = paneKey.split(separator: ":", maxSplits: 1).map(String.init)
        let list = Shell.run(cli, ["terminal", "list", "--json"])
        guard parts.count == 2, let handle = terminalHandle(in: Data(list.output.utf8), tabID: parts[0], leafID: parts[1])
        else { return }
        waitUntilFocused()
        let switched = Shell.run(cli, ["terminal", "switch", "--terminal", handle])
        Task { @MainActor in FocusLog.note("orca terminal switch exit=\(switched.status)") }
    }

    /// Opens a bot's Home with Orca's own link, `orca://bot/<id>`; the id comes from `orca bot list`.
    static func openBot(named name: String) {
        Task { @MainActor in activate(bundleID: bundleID) }
        let list = Shell.run(cli, ["bot", "list", "--json"])
        guard list.status == 0, let id = botID(named: name, in: Data(list.output.utf8)),
              let url = URL(string: "orca://bot/\(id)") else { return }
        Task { @MainActor in
            // Handed to Orca itself, whatever else claims orca:// links.
            guard let orca = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
            NSWorkspace.shared.open([url], withApplicationAt: orca, configuration: NSWorkspace.OpenConfiguration())
            FocusLog.note("orca bot link opened")
        }
    }

    static let bridgePlugin = "local.notchbead-bridge"

    /// Shows a bot group's room through the bridge plugin (the CLI can't open folder workspaces);
    /// the bot's Home when the plugin isn't there or can't find the room.
    static func openRoom(path: String, bot: String) {
        Task { @MainActor in activate(bundleID: bundleID) }
        guard let data = try? JSONSerialization.data(withJSONObject: ["path": path]),
              let json = String(data: data, encoding: .utf8) else { return openBot(named: bot) }
        let result = Shell.run(cli, ["plugin", "dev", "request", bridgePlugin, "open-workspace",
                                     "--data", json, "--timeout-ms", "5000", "--json"], timeout: 10)
        let opened = result.status == 0 && roomOpened(Data(result.output.utf8))
        Task { @MainActor in FocusLog.note("orca room opened=\(opened)") }
        if !opened { openBot(named: bot) }
    }

    static func roomOpened(_ data: Data) -> Bool {
        struct Reply: Decodable {
            struct Result: Decodable { struct Inner: Decodable { var opened: Bool? }; var result: Inner? }
            var ok: Bool?
            var result: Result?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        return reply?.ok != false && reply?.result?.result?.opened == true
    }

    static func botID(named name: String, in data: Data) -> String? {
        struct List: Decodable {
            struct Result: Decodable { var bots: [Bot] }
            struct Bot: Decodable { var id: String; var name: String }
            var result: Result
        }
        let bots = (try? JSONDecoder().decode(List.self, from: data))?.result.bots ?? []
        // Bot ids are safe in a URL path; anything else is not an id.
        let id = bots.first { $0.name == name }?.id
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return id.flatMap { (1...128).contains($0.count) && $0.allSatisfy(allowed.contains) ? $0 : nil }
    }

    /// Waits, up to 2 seconds, until Orca is the active app, plus a moment for its window to take
    /// focus (moving to another desktop takes a while).
    private static func waitUntilFocused() {
        let deadline = Date.now.addingTimeInterval(2)
        while Date.now < deadline {
            let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
            if front == bundleID { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.15)
    }

    static func terminalHandle(in data: Data, tabID: String, leafID: String) -> String? {
        struct List: Decodable {
            struct Result: Decodable { var terminals: [Terminal] }
            struct Terminal: Decodable { var handle: String; var tabId: String?; var leafId: String? }
            var result: Result
        }
        let list = try? JSONDecoder().decode(List.self, from: data)
        return list?.result.terminals.first { $0.tabId == tabID && $0.leafId == leafID }?.handle
    }
}

// MARK: - Orca bots

/// Questions Orca's bots put to you: an item of theirs in "Needs you" (Orca's own "asked you"
/// notice). A group member asking doesn't change how its chat looks to `worktree ps`, so these are
/// read from `orca bot item list`, one bot at a time, and only for bots whose chats changed.
enum OrcaBotAsks {
    struct Cache: Equatable, Sendable {
        /// Per bot: its chats' states when last read, and the questions found then.
        var seen: [String: String] = [:]
        var asks: [String: [AttentionItem]] = [:]
        var readAt: Date = .distantPast
        /// Questions you have looked at in Orca: they stay quiet until the bot asks a new one.
        var seenAsks: Set<String> = []
    }

    /// Every bot is read again this often anyway, for questions answered or asked out of view.
    static let fullReadInterval: TimeInterval = 120

    /// What a bot's chats look like now; a bot asks only in a turn, which changes this.
    static func signature(_ worktree: OrcaAttention.Worktree) -> String {
        (worktree.agents ?? []).map { "\($0.paneKey)=\($0.current)@\(Int($0.finishedAt))" }.sorted().joined(separator: ",")
    }

    static func read(_ cache: Cache, worktrees: [OrcaAttention.Worktree], now: Date = .now,
                     list: (String) -> Data?) -> Cache {
        var next = cache
        let full = now.timeIntervalSince(cache.readAt) >= fullReadInterval
        if full { next.readAt = now }
        var bots = Set<String>()
        for worktree in worktrees {
            guard let bot = worktree.bot, !bot.isEmpty else { continue }
            bots.insert(bot)
            let signature = signature(worktree)
            guard full || cache.seen[bot] != signature else { continue }
            // A bot that couldn't be read keeps what it had and is tried again next time.
            guard let data = list(bot), let asks = parse(data, bot: bot) else { continue }
            next.seen[bot] = signature
            next.asks[bot] = asks
        }
        next.seen = next.seen.filter { bots.contains($0.key) }
        next.asks = next.asks.filter { bots.contains($0.key) }
        let open = Set(next.asks.values.flatMap { $0.map(\.id) })
        next.seenAsks = next.seenAsks.intersection(open)
        return next
    }

    static func list(bot: String) -> Data? {
        let result = Shell.run(OrcaAttention.cli, ["bot", "item", "list", "--bot", bot, "--status", "needs_you", "--json"])
        return result.status == 0 ? Data(result.output.utf8) : nil
    }

    struct Response: Decodable {
        struct Result: Decodable { var items: [Item] }
        struct Item: Decodable {
            var uid: String
            var title: String?
            var status: String?
            var updatedAt: Double?
            var chat: Chat?
            var question: Question?
        }
        struct Chat: Decodable { var title: String? }
        struct Question: Decodable { var eventId: String?; var gist: String? }
        var ok: Bool?
        var result: Result
    }

    /// nil when the output isn't a list of items.
    static func parse(_ data: Data, bot: String) -> [AttentionItem]? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        return response.result.items.filter { $0.status == nil || $0.status == "needs_you" }.map { item in
            let gist = item.question?.gist?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let room = item.chat?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return AttentionItem(
                // A new question on the same item is news again.
                id: "orca-ask:\(item.uid):\(item.question?.eventId ?? "")",
                source: .orca,
                kind: .waiting,
                title: [gist, title].compactMap { $0 }.first { !$0.isEmpty } ?? bot,
                project: [room, bot].compactMap { $0 }.first { !$0.isEmpty }.map { $0 == bot ? $0 : "\(bot) · \($0)" },
                agent: nil,
                since: Date(timeIntervalSince1970: (item.updatedAt ?? 0) / 1000),
                target: .orcaBot(name: bot)
            )
        }
    }

    /// The questions to show. Orca in front on the bot's Home or the room it asked in counts as
    /// seeing it, and a seen question stays quiet until it is answered or a new one comes (hiding it
    /// only while on screen brought it back as new as soon as you looked away). One asked in a
    /// group's room takes you to that room.
    static func items(_ cache: inout Cache, worktrees: [OrcaAttention.Worktree], orcaIsFrontmost: Bool) -> [AttentionItem] {
        let onScreen = orcaIsFrontmost
            ? Set(worktrees.filter { $0.isActive == true }.flatMap { [$0.bot, $0.displayName].compactMap { $0 } })
            : []
        // A group's room is a folder workspace of its own, named after the group, with no bot of its own.
        var rooms: [String: String] = [:]
        for worktree in worktrees where (worktree.bot ?? "").isEmpty {
            if let name = worktree.displayName, let path = worktree.path, !path.isEmpty, rooms[name] == nil { rooms[name] = path }
        }
        var seen = cache.seenAsks
        let shown = cache.asks.sorted { $0.key < $1.key }.flatMap { bot, asks in
            asks.compactMap { ask -> AttentionItem? in
                let room = ask.project.flatMap { $0.contains(" · ") ? $0.components(separatedBy: " · ").last : nil }
                if onScreen.contains(bot) || room.map(onScreen.contains) == true { seen.insert(ask.id) }
                guard !seen.contains(ask.id) else { return nil }
                var ask = ask
                if let room, let path = rooms[room] { ask.target = .orcaRoom(path: path, bot: bot) }
                return ask
            }
        }
        cache.seenAsks = seen
        return shown
    }

    /// You clicked it in Bead: seen, like looking at it in Orca.
    static func markSeen(_ id: String, in cache: inout Cache) {
        if id.hasPrefix("orca-ask:") { cache.seenAsks.insert(id) }
    }
}

// MARK: - WorkBuddy

/// Reads WorkBuddy's local database, read-only. WorkBuddy doesn't record which sessions you've
/// looked at, so NotchBead watches status changes instead: a session that stops working while
/// WorkBuddy isn't in front is one you didn't see finish.
enum WorkBuddyAttention {
    static let bundleID = "com.tencent.workbuddy.mac"

    static var database: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".workbuddy/workbuddy.db").path
    }

    static func query(_ sql: String) -> Data? {
        guard FileManager.default.fileExists(atPath: database) else { return nil }
        // mode=ro: never writes, never takes a write lock on the app's database.
        let result = Shell.run("/usr/bin/sqlite3", ["-readonly", "-json", "file:\(database)?mode=ro", sql])
        guard result.status == 0 else { return nil }
        return Data(result.output.utf8)
    }

    struct Session: Decodable, Equatable, Sendable {
        var id: String
        var title: String?
        var status: String?
        var updated_at: Double?
        var cwd: String?
    }

    /// Sessions active in the last day; only titles and states, never the conversation.
    /// nil when the database is there but couldn't be read this time; the caller keeps what it had.
    static func sessions() -> [Session]? {
        guard FileManager.default.fileExists(atPath: database) else { return [] }
        guard let data = query("""
            SELECT id, COALESCE(NULLIF(custom_title, ''), title) AS title, status, updated_at, cwd
            FROM sessions
            WHERE (deleted_at IS NULL OR deleted_at = -1)
              AND updated_at > (strftime('%s', 'now') - 86400) * 1000
            ORDER BY updated_at DESC LIMIT 100
            """)
        else { return nil }
        if data.isEmpty { return [] }
        return try? JSONDecoder().decode([Session].self, from: data)
    }

    /// What NotchBead remembers between polls.
    struct Memory: Equatable, Sendable {
        /// Each session's status at the last poll; nil before the first poll.
        var statuses: [String: String]?
        /// Open items, by session id.
        var items: [String: AttentionItem] = [:]
    }

    static func kind(for status: String?) -> AttentionItem.Kind? {
        switch status?.lowercased() {
        case "completed", "done": .finished
        case "error", "failed", "terminated": .failed
        default: nil
        }
    }

    static func isBusy(_ status: String?) -> Bool {
        ["working", "running", "in_progress"].contains(status?.lowercased() ?? "")
    }

    /// How far back the first poll looks for interruptions, so ones from just before NotchBead started show.
    static let recentWindow: TimeInterval = 30 * 60
    /// How recently a session or thread new to the list must have changed to count as just finished.
    static let newWindow: TimeInterval = 3 * 60

    /// One poll's worth of change.
    /// - An interruption (error) or a stop to ask you something always shows, even with WorkBuddy
    ///   in front, since NotchBead can't tell which session you're looking at. It goes when the session
    ///   runs again or disappears, or when you click or dismiss it.
    /// - A normal finish shows only if WorkBuddy wasn't in front, and goes when you switch to it.
    static func step(_ memory: Memory, sessions: [Session], workBuddyInFront: Bool, now: Date = .now) -> Memory {
        var next = memory
        let known = memory.statuses
        var statuses: [String: String] = [:]
        for session in sessions {
            let status = session.status?.lowercased() ?? ""
            statuses[session.id] = status
            let before = known?[session.id]

            if known == nil {
                // First poll: only recent interruptions; everything else is where things stand.
                let updated = Date(timeIntervalSince1970: (session.updated_at ?? 0) / 1000)
                if kind(for: status) == .failed, now.timeIntervalSince(updated) < recentWindow {
                    next.items[session.id] = item(session, kind: .failed)
                }
                continue
            }
            guard before != status else { continue }

            if isBusy(status) {
                // It picked up again, so whatever it was waiting on is handled.
                next.items[session.id] = nil
                continue
            }
            // A brand-new session that's already done ran between two polls, so it counts too, but only
            // if it really is new: one that merely came back into the list finished long ago.
            let updated = Date(timeIntervalSince1970: (session.updated_at ?? 0) / 1000)
            guard isBusy(before) || (before == nil && now.timeIntervalSince(updated) < newWindow) else { continue }
            switch kind(for: status) {
            case .failed?:
                next.items[session.id] = item(session, kind: .failed)
            case .finished?:
                if !workBuddyInFront { next.items[session.id] = item(session, kind: .finished) }
            default:
                // Went from working back to pending: it stopped to ask you something.
                if status == "pending", before != nil { next.items[session.id] = item(session, kind: .waiting) }
            }
        }
        // Sessions that were deleted, or fell out of the last day.
        next.items = next.items.filter { statuses[$0.key] != nil }
        // In WorkBuddy now: finished ones are there to see. Interruptions stay until handled.
        if workBuddyInFront { next.items = next.items.filter { $0.value.kind != .finished } }
        next.statuses = statuses
        return next
    }

    private static func item(_ session: Session, kind: AttentionItem.Kind) -> AttentionItem {
        let updated = session.updated_at ?? 0
        return AttentionItem(
            id: "workbuddy:\(session.id):\(kind):\(Int(updated))",
            source: .workBuddy,
            kind: kind,
            title: session.title?.isEmpty == false ? session.title! : "WorkBuddy session",
            project: session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
            agent: nil,
            since: Date(timeIntervalSince1970: updated / 1000),
            target: .app(bundleID: bundleID)
        )
    }

    /// Sessions working right now, so Bead runs for WorkBuddy too.
    static func workingCount(_ sessions: [Session]) -> Int {
        sessions.filter { isBusy($0.status) }.count
    }
}

// MARK: - ChatGPT

/// Tasks in the ChatGPT desktop app, which is OpenAI's Codex app (bundle id com.openai.codex).
/// Reads Codex's own thread list (`~/.codex/state_5.sqlite`, read-only) and the end of each
/// thread's log, where every turn ends with `task_complete` (or `turn_aborted` when you stop it).
/// Like WorkBuddy, nothing records what you've seen, so NotchBead watches turns end while the app
/// isn't in front. The Codex CLI and background review threads are left out: CLI runs live in
/// Orca, which already reports them.
enum ChatGPTAttention {
    static let bundleID = "com.openai.codex"

    static var database: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/state_5.sqlite").path
    }

    struct Thread: Decodable, Equatable, Sendable {
        var id: String
        var title: String?
        var cwd: String?
        var updated_ms: Double
        var rollout_path: String
        /// The ChatGPT project's name, when the thread is in one.
        var project: String?

        /// The project's name, or the working folder's; nil for ChatGPT's own hidden folders.
        var projectName: String? {
            if let project, !project.isEmpty { return project }
            guard let cwd, !cwd.contains("/.codex/") else { return nil }
            return URL(fileURLWithPath: cwd).lastPathComponent
        }
    }

    /// Desktop-app threads active in the last day; only names and paths, never the conversation.
    /// nil when the database is there but couldn't be read this time; the caller keeps what it had.
    static func threads() -> [Thread]? {
        guard FileManager.default.fileExists(atPath: database) else { return [] }
        let sql = """
            SELECT id, COALESCE(NULLIF(name, ''), title) AS title, cwd,
                   COALESCE(updated_at_ms, updated_at * 1000) AS updated_ms, rollout_path,
                   (SELECT name FROM projects WHERE projects.id = threads.project_id) AS project
            FROM threads
            WHERE originator = 'codex_work_desktop' AND archived = 0
              AND source NOT LIKE '{%' AND updated_at > strftime('%s', 'now') - 86400
            ORDER BY updated_at DESC LIMIT 50
            """
        let result = Shell.run("/usr/bin/sqlite3", ["-readonly", "-json", "file:\(database)?mode=ro", sql])
        guard result.status == 0 else { return nil }
        if result.output.isEmpty { return [] }
        return try? JSONDecoder().decode([Thread].self, from: Data(result.output.utf8))
    }

    /// Where a thread's latest turn stands.
    enum Turn: String, Equatable, Sendable {
        case running, done, stopped
    }

    /// The latest turn event in a piece of log: the last of task_started / task_complete / turn_aborted.
    /// The first line may be cut off when `text` is the end of a file; it's skipped unless `whole`.
    static func lastTurn(in text: Substring, whole: Bool) -> Turn? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if !whole, !lines.isEmpty { lines.removeFirst() }
        for line in lines.reversed() {
            // Turn events are short and say what they are near the start; skip everything else unread.
            let head = line.prefix(200)
            guard head.contains("\"type\":\"event_msg\"") else { continue }
            if head.contains("\"payload\":{\"type\":\"task_complete\"") { return .done }
            if head.contains("\"payload\":{\"type\":\"task_started\"") { return .running }
            if head.contains("\"payload\":{\"type\":\"turn_aborted\"") { return .stopped }
        }
        return nil
    }

    /// Reads only the end of the log (they reach 100 MB+), a bit more if the last turn event is further back.
    static func lastTurn(path: String) -> Turn? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        for window in [UInt64(256 << 10), 4 << 20] {
            let start = size > window ? size - window : 0
            try? file.seek(toOffset: start)
            guard let data = try? file.readToEnd() else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            if let turn = lastTurn(in: text[...], whole: start == 0) { return turn }
            if start == 0 { return nil }
        }
        return nil
    }

    struct Snapshot: Equatable, Sendable {
        var thread: Thread
        var turn: Turn
        /// The log was written recently, so a running turn is really running and not left over.
        var live: Bool
    }

    /// Each thread's turn, remembered by last update so unchanged logs aren't read again.
    typealias Cache = [String: (updated: Double, turn: Turn)]

    static func scan(cache: Cache) -> (snapshots: [Snapshot], cache: Cache)? {
        guard let threads = threads() else { return nil }
        var next: Cache = [:]
        var snapshots: [Snapshot] = []
        for thread in threads {
            let turn: Turn?
            if let known = cache[thread.id], known.updated == thread.updated_ms {
                turn = known.turn
            } else {
                turn = lastTurn(path: thread.rollout_path) ?? cache[thread.id]?.turn
            }
            guard let turn else { continue }
            next[thread.id] = (thread.updated_ms, turn)
            var live = false
            if turn == .running,
               let modified = (try? FileManager.default.attributesOfItem(atPath: thread.rollout_path))?[.modificationDate] as? Date {
                live = Date.now.timeIntervalSince(modified) < 15 * 60
            }
            snapshots.append(Snapshot(thread: thread, turn: turn, live: live))
        }
        return (snapshots, next)
    }

    struct Memory: Equatable, Sendable {
        /// Each thread's turn at the last poll; nil before the first poll.
        var turns: [String: Turn]?
        var items: [String: AttentionItem] = [:]
    }

    /// One poll's worth of change. A turn that finishes while the app isn't in front shows as
    /// finished; it goes when you switch to the app, start another turn, or archive the thread.
    /// Stopping a turn is something you did, so it never shows.
    static func step(_ memory: Memory, snapshots: [Snapshot], appInFront: Bool, now: Date = .now) -> Memory {
        var next = memory
        var turns: [String: Turn] = [:]
        for snapshot in snapshots {
            let id = snapshot.thread.id
            turns[id] = snapshot.turn
            // First poll: just where things stand.
            guard let known = memory.turns else { continue }
            let before = known[id]
            guard before != snapshot.turn else { continue }
            switch snapshot.turn {
            case .running, .stopped:
                next.items[id] = nil
            case .done:
                // A thread new to the list counts only if it changed just now; one that merely came back
                // into the list (or was missed while unreadable) finished long ago.
                let updated = Date(timeIntervalSince1970: snapshot.thread.updated_ms / 1000)
                let isNew = before == nil && now.timeIntervalSince(updated) < WorkBuddyAttention.newWindow
                if before == .running || isNew, !appInFront {
                    next.items[id] = item(snapshot.thread)
                }
            }
        }
        next.items = next.items.filter { turns[$0.key] != nil }
        if appInFront { next.items = [:] }
        next.turns = turns
        return next
    }

    private static func item(_ thread: Thread) -> AttentionItem {
        AttentionItem(
            id: "chatgpt:\(thread.id):finished:\(Int(thread.updated_ms))",
            source: .chatGPT,
            kind: .finished,
            title: thread.title?.isEmpty == false ? thread.title! : "ChatGPT task",
            project: thread.projectName,
            agent: nil,
            since: Date(timeIntervalSince1970: thread.updated_ms / 1000),
            target: .app(bundleID: bundleID)
        )
    }

    static func workingCount(_ snapshots: [Snapshot]) -> Int {
        snapshots.filter { $0.turn == .running && $0.live }.count
    }
}

/// Ordinary ChatGPT chats, as opposed to Codex tasks. While a reply is being written, ChatGPT lists
/// the chat in `active_chat_turns` (in ~/.codex/sqlite/codex.db); when the chat leaves that list,
/// its reply is done. Only chat ids and titles are read, never the conversation.
enum ChatGPTChats {
    static var database: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sqlite/codex.db").path
    }

    struct Turn: Decodable, Equatable, Sendable {
        var thread_id: String
        var title: String?
    }

    /// Chats with a reply being written right now; nil when the database couldn't be read this time.
    static func activeTurns() -> [Turn]? {
        guard FileManager.default.fileExists(atPath: database) else { return [] }
        let sql = """
            SELECT a.thread_id,
                   (SELECT display_title FROM local_thread_catalog c WHERE c.thread_id = a.thread_id LIMIT 1) AS title
            FROM active_chat_turns a
            """
        let result = Shell.run("/usr/bin/sqlite3", ["-readonly", "-json", "file:\(database)?mode=ro", sql])
        guard result.status == 0 else { return nil }
        if result.output.isEmpty { return [] }
        return try? JSONDecoder().decode([Turn].self, from: Data(result.output.utf8))
    }

    /// A recent chat and when it last changed.
    struct Chat: Decodable, Equatable, Sendable {
        var thread_id: String
        var title: String?
        var updated: Double
    }

    /// The most recently changed chats; nil when the database couldn't be read this time.
    static func recentChats() -> [Chat]? {
        guard FileManager.default.fileExists(atPath: database) else { return [] }
        let sql = """
            SELECT thread_id, display_title AS title, source_updated_at AS updated
            FROM local_thread_catalog WHERE source_kind = 'chatgpt'
            ORDER BY source_recency_at DESC LIMIT 20
            """
        let result = Shell.run("/usr/bin/sqlite3", ["-readonly", "-json", "file:\(database)?mode=ro", sql])
        guard result.status == 0 else { return nil }
        if result.output.isEmpty { return [] }
        return try? JSONDecoder().decode([Chat].self, from: Data(result.output.utf8))
    }

    struct Memory: Equatable, Sendable {
        /// Chats replying at the last poll, with their titles; nil before the first poll.
        var active: [String: String]?
        /// When each recent chat last changed; nil before the first good read.
        var updated: [String: Double]?
        var items: [String: AttentionItem] = [:]
    }

    /// A reply that finishes while ChatGPT isn't in front shows as finished. A quick reply can start
    /// and end between two polls, so a chat that changes while ChatGPT isn't in front counts too.
    /// It goes when you switch to ChatGPT or send that chat something new.
    static func step(_ memory: Memory, active turns: [Turn], recent: [Chat]? = nil, appInFront: Bool, now: Date = .now) -> Memory {
        var next = memory
        var active: [String: String] = [:]
        for turn in turns { active[turn.thread_id] = turn.title ?? memory.active?[turn.thread_id] ?? "" }
        var finished: [String: String] = [:]
        if let before = memory.active {
            for (id, title) in before where active[id] == nil { finished[id] = title }
        }
        if let recent {
            if let before = memory.updated {
                for chat in recent where chat.updated > (before[chat.thread_id] ?? now.timeIntervalSince1970 - 3 * 60) {
                    finished[chat.thread_id] = chat.title ?? finished[chat.thread_id] ?? ""
                }
            }
            var updated = memory.updated ?? [:]
            for chat in recent { updated[chat.thread_id] = max(chat.updated, updated[chat.thread_id] ?? 0) }
            next.updated = updated
        }
        if !appInFront {
            for (id, title) in finished where next.items[id] == nil {
                next.items[id] = AttentionItem(
                    id: "chatgpt-chat:\(id):\(Int(now.timeIntervalSince1970))",
                    source: .chatGPT, kind: .finished,
                    title: title.isEmpty ? "ChatGPT reply" : title,
                    since: now, target: .app(bundleID: ChatGPTAttention.bundleID))
            }
        }
        for id in active.keys { next.items[id] = nil }
        if appInFront { next.items = [:] }
        next.active = active
        return next
    }
}

/// Brings an app to the front. NotchBead is never the active app, and since macOS 14 a plain
/// `NSRunningApplication.activate()` from a background app is quietly ignored, so this goes through
/// Launch Services instead, like the Dock or `open -a`, which works from the background.
@MainActor
func activate(bundleID: String) {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
        return
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
        if let error { NSLog("NotchBead: could not bring \(bundleID) forward: \(error.localizedDescription)") }
    }
}

/// The frontmost app, but only when you can see it: it has a window on the desktop you're on.
/// Switching to another desktop that no app claims leaves the old app frontmost, and minimised or
/// hidden apps can stay frontmost too; in those cases nothing counts as in front.
@MainActor
func visibleFrontmostApp() -> String? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    guard !app.isHidden, hasWindowOnCurrentDesktop(pid: app.processIdentifier) else { return nil }
    return app.bundleIdentifier
}

/// Whether the process has an ordinary window on screen right now. The on-screen list covers only
/// the current desktop, and owner and layer need no screen-recording permission.
func hasWindowOnCurrentDesktop(pid: pid_t) -> Bool {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] else { return true }
    return windows.contains { window in
        (window[kCGWindowOwnerPID as String] as? pid_t) == pid
            && (window[kCGWindowLayer as String] as? Int) == 0
            && ((window[kCGWindowBounds as String] as! CFDictionary?).flatMap { CGRect(dictionaryRepresentation: $0) }?.width ?? 0) > 50
    }
}
