#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// `zagon statusline`: Claude Code status-line wrapper. Saves `rate_limits` to the spool, then runs the user's
/// original status-line command (`[statusline] original_command` in config.toml) with the same stdin; its stdout
/// is the inherited fd, so the output passes through byte for byte.
public enum StatusLine {
    public static let configSection = "statusline", configKey = "original_command"
    static let loopMark = "ZAGON_STATUSLINE"
    static let windows = [("five_hour", "5h"), ("seven_day", "wk")]

    /// Spool line with the limit readings, nil if the input has none. `configDir`: `CLAUDE_CONFIG_DIR` of the Claude
    /// Code that runs the status line (its account, `Accounts`); nil = not set: written as `""` (the default account), so
    /// only a line of a zagon before accounts has no `config_dir`. `measured`: see `measuredAt`.
    public static func limitsLine(_ input: [UInt8], ts: Double, measured: Double? = nil,
                                  configDir: String? = HookSpool.claudeConfigDir) -> (line: String, text: String)? {
        guard let v = JValue.parse(input), let rl = v["rate_limits"] else { return nil }
        var m: [JValue.Member] = [.init("kind", .string("limits")), .init("tool", .string("claude")),
                                  .init("ts", .number(HookSpool.fmt(ts)))]
        if let sid = v["session_id"]?.string { m.append(.init("session_id", .string(sid))) }
        m.append(.init("config_dir", .string(String((configDir ?? "").prefix(HookSpool.maxField)))))
        if let measured { m.append(.init("measured", .number(HookSpool.fmt(measured)))) }
        var parts: [String] = []
        for (w, label) in windows {
            guard case .number(let pct)? = rl[w]?["used_percentage"], let p = Double(pct), p.isFinite, abs(p) < 1e9 else { continue }
            m.append(.init(w + "_pct", .number(pct)))
            if case .number(let r)? = rl[w]?["resets_at"] { m.append(.init(w + "_resets_at", .number(r))) }
            parts.append("\(label) \(Int(p.rounded()))%")
        }
        guard !parts.isEmpty else { return nil }
        return (JValue.object(m).compact, parts.joined(separator: " · "))
    }

    static let refresh = 60.0

    /// The spool line of a reading, nil when there is nothing to spool: a reading is spooled only when it changed or
    /// `refresh` seconds passed for this session. Claude Code redraws the status line every few seconds, and each spool
    /// line wakes the daemon. The last reading of a session lives in `spool/.limits-<session>` ("<ts> <reading>");
    /// SpoolIngest removes old ones. `pid`: the Claude Code process that draws, see `measuredAt`. `live`: the input is the
    /// API's own event, not a redraw.
    static func spoolLine(_ input: [UInt8], ts: Double, paths: ZagonPaths, pid: Int32? = Sys.callerPid(), live: Bool = false) -> String? {
        let sid = JValue.parse(input)?["session_id"]?.string ?? ""
        let safe = String(sid.unicodeScalars.filter { $0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" }
            .prefix(64).map(Character.init))
        let line = limitsLine(input, ts: 0)?.line
        var measured: Double? = live ? ts : nil
        if !live, !safe.isEmpty, let pid { measured = measuredAt(line, session: safe, pid: pid, ts: ts, paths: paths) }
        guard let reading = line else { return nil }
        let state = paths.spool + "/.limits-" + (safe.isEmpty ? "none" : safe)
        if let b = Sys.readFile(state) {
            let s = String(decoding: b, as: UTF8.self)
            if let sp = s.firstIndex(of: " "), let at = Double(s[..<sp]), s[s.index(after: sp)...] == reading,
               ts - at < refresh, ts >= at { return nil }
        }
        Sys.mkdirs(paths.spool)
        _ = Sys.writeFile(state, Array("\(HookSpool.fmt(ts)) \(reading)".utf8), mode: 0o600)
        return limitsLine(input, ts: ts, measured: measured)?.line
    }

    /// When the process that draws the status line got `reading` from the API, as far as seen here; nil = not known. A
    /// redraw only repeats what the process last got, so that is when its values changed, or when they came to a process
    /// that had first drawn the session without any. Not known: a session a process first draws with a reading (`/clear`
    /// and `/resume` change the session of a process that keeps its old reading; zagon installed under a running one)
    /// until it changes. Per process, not per session: one session open in two terminals is drawn by both, each with the
    /// reading it last got. Lives in `spool/.readers-<session>`, a line "<pid> <measured or -> <reading or nothing>" for
    /// each running process; written only when a reading changes, removed by SpoolIngest like `.limits-<session>`.
    static func measuredAt(_ reading: String?, session: String, pid: Int32, ts: Double, paths: ZagonPaths) -> Double? {
        let file = paths.spool + "/.readers-" + session, mine = "\(pid) "
        let rows = Sys.readFile(file).map { String(decoding: $0, as: UTF8.self).split(separator: "\n").map(String.init) } ?? []
        let row = rows.first { $0.hasPrefix(mine) }?.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false) ?? []
        let last = row.count == 3 ? String(row[2]) : nil
        // A damaged file must not put a wild number on a line.
        let known = row.count == 3 ? Double(row[1]).flatMap { $0 > 0 && $0 <= ts ? $0 : nil } : nil
        if reading == last || reading == nil && last != nil { return known }
        let measured = last.flatMap { last in reading.map { changed(from: last, to: $0) } } == true ? ts : known
        let running = rows.filter { r in
            guard !r.hasPrefix(mine), let p = r.split(separator: " ").first.flatMap({ Int32($0) }), p > 0 else { return false }
            return kill(p, 0) == 0 || errno == EPERM
        }
        Sys.mkdirs(paths.spool)
        _ = Sys.writeFile(file, Array((running + ["\(pid) \(measured.map(HookSpool.fmt) ?? "-") \(reading ?? "")"])
            .joined(separator: "\n").utf8), mode: 0o600)
        return measured
    }

    /// Whether a window of the reading has other values than before. One that is gone is no news from the API.
    static func changed(from old: String, to new: String) -> Bool {
        let (o, n) = (JValue.parse(Array(old.utf8)), JValue.parse(Array(new.utf8)))
        return windows.contains { w, _ in
            n?[w + "_pct"] != nil && (n?[w + "_pct"] != o?[w + "_pct"] || n?[w + "_resets_at"] != o?[w + "_resets_at"])
        }
    }

    /// Runs the wrapper; returns the process exit status (the original command's, or 0).
    public static func run(stdinFD: Int32 = 0, paths: ZagonPaths = ZagonPaths()) -> Int32 {
        if HookSpool.isInternal { return 0 }
        let input = isatty(stdinFD) == 1 ? [] : Sys.readAll(fd: stdinFD)
        let ts = Sys.now()
        let limits = limitsLine(input, ts: ts)
        if let line = spoolLine(input, ts: ts, paths: paths) { HookSpool.append(line, paths: paths, ts: ts) }
        // The env mark stops a loop when the saved command is (or calls) this wrapper again.
        if Sys.env(loopMark) == nil, let cmd = TOMLLite.string(at: paths.config, section: configSection, key: configKey),
           !cmd.isEmpty {
            setenv(loopMark, "1", 1)
            return Sys.run(["/bin/sh", "-c", cmd], stdin: input)
        }
        // Own short line: model and limits; never empty (limits are missing on the first render).
        let own = [JValue.parse(input)?["model"]?["display_name"]?.string, limits?.text].compactMap { $0 }
        Sys.writeAll(fd: 1, Array(((own.isEmpty ? "zagon" : own.joined(separator: " · ")) + "\n").utf8))
        return 0
    }
}
