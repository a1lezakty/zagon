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
    /// only a line of a zagon before accounts has no `config_dir`. `measured`: see `spoolLine`.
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
    /// line wakes the daemon. The last reading of a session lives in `spool/.limits-<session>`
    /// ("<ts> [<measured> ]<reading>"); SpoolIngest removes old ones.
    ///
    /// `measured` = when the session got its reading from the API, as far as seen here. A redraw only repeats what the
    /// session last got, so that is when its values changed, or when they came to a session first drawn without any
    /// (`spool/.unread-<session>`). Not known (left out): a session first seen with a reading (`/clear` gives the process
    /// a new id and keeps the old reading; zagon installed under a running session) until it changes. `live`: the
    /// input is the API's own event, not a redraw.
    static func spoolLine(_ input: [UInt8], ts: Double, paths: ZagonPaths, live: Bool = false) -> String? {
        let sid = JValue.parse(input)?["session_id"]?.string ?? ""
        let safe = String(sid.unicodeScalars.filter { $0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "-" }
            .prefix(64).map(Character.init))
        let state = paths.spool + "/.limits-" + (safe.isEmpty ? "none" : safe), unread = paths.spool + "/.unread-" + safe
        guard let reading = limitsLine(input, ts: 0)?.line else {
            if !safe.isEmpty, !Sys.exists(state), !Sys.exists(unread) {
                Sys.mkdirs(paths.spool)
                _ = Sys.writeFile(unread, [], mode: 0o600)
            }
            return nil
        }
        var measured: Double?
        if let b = Sys.readFile(state), case let s = String(decoding: b, as: UTF8.self), let brace = s.firstIndex(of: "{") {
            let head = s[..<brace].split(separator: " ").map { Double($0) }, last = String(s[brace...])
            if let at = head.first ?? nil, last == reading, ts - at < refresh, ts >= at { return nil }
            measured = changed(from: last, to: reading) ? ts : head.count > 1 ? head[1] : nil
        } else if Sys.exists(unread) {
            measured = ts
        }
        if live { measured = ts } else if safe.isEmpty { measured = nil }  // sessions without an id share one file
        Sys.mkdirs(paths.spool)
        _ = Sys.writeFile(state, Array("\(HookSpool.fmt(ts)) \(measured.map { HookSpool.fmt($0) + " " } ?? "")\(reading)".utf8), mode: 0o600)
        return limitsLine(input, ts: ts, measured: measured)?.line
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
