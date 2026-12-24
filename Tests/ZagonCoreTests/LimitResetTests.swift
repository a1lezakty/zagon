import Foundation
import Testing
@testable import ZagonCore

/// A limit reset in the middle of its window period: the percent drops, `resets_at` stays, and idle sessions go on
/// re-sending the percent from before with a fresh time. `measured` on a spool line = when the session got it from the API.
@Suite struct LimitResetTests {
    let resets = T0 + 50 * hour

    func line(_ s: Store, _ session: String, _ pct: Double, at ts: Timestamp, measured: Timestamp?, dir: String = "",
              resets r: Timestamp? = nil) throws {
        var res = SpoolIngest.Result()
        let m = measured.map { ",\"measured\":\($0)" } ?? ""
        try SpoolIngest.apply(Array("""
            {"kind":"limits","tool":"claude","ts":\(ts),"session_id":"\(session)","config_dir":"\(dir)"\(m),"seven_day_pct":\(pct),"seven_day_resets_at":\(r ?? resets)}
            """.utf8), store: s, names: SpoolIngest.Names(home: "/home/u", map: ["/home/u/.claude-x": "corp"]), into: &res)
        #expect(res.bad == 0)
    }

    func week(_ s: Store, account: String = "default") throws -> Double? {
        try s.latestLimits().first { $0.window == "seven_day" && $0.account == account }?.usedPct
    }

    /// 80 → 86 % by session a, then a reset at `T0 + 2 h` seen by it as 0 %; idle sessions hold older values.
    func resetStore() throws -> Store {
        let s = try Store(path: ":memory:")
        try line(s, "a", 80, at: T0, measured: T0)
        try line(s, "a", 86, at: T0 + hour, measured: T0 + hour)
        try line(s, "a", 0, at: T0 + 2 * hour, measured: T0 + 2 * hour)
        return s
    }

    @Test func afterAResetIdleSessionsReSendingTheOldPercentDoNotWin() throws {
        let s = try resetStore(), at = T0 + 2 * hour
        #expect(try week(s) == 0)
        for i in 1...300 {  // five hours of 25 idle sessions
            let t = at + Double(i) * minute
            for k in 0..<25 { try line(s, "idle\(k)", [9, 13, 28, 52, 83, 86][k % 6], at: t + Double(k), measured: T0 - Double(k)) }
            try line(s, "old", 86, at: t + 30, measured: nil)  // not known when: a spool line of an older zagon
            let now = Double(i / 10)
            try line(s, "a", now, at: t + 40, measured: at + Double(i / 10 * 10) * minute + 40)
            #expect(try week(s) == now)
        }
        #expect(try week(s) == 30)
        // The next period starts as ever, with readings not known when too.
        try line(s, "old", 2, at: resets + minute, measured: nil, resets: resets + 7 * 86400)
        #expect(try week(s) == 2)
    }

    /// A session whose percent goes up can tell of the reset too: its last answer was from early in the period.
    @Test func aSessionNewSinceTheResetShowsIt() throws {
        let s = try Store(path: ":memory:")
        try line(s, "a", 86, at: T0, measured: T0)
        try line(s, "b", 4, at: T0 + minute, measured: T0 - 40 * hour)
        #expect(try week(s) == 86)
        try line(s, "b", 7, at: T0 + hour, measured: T0 + hour)
        #expect(try week(s) == 7)
        try line(s, "a", 86, at: T0 + hour + minute, measured: T0)
        #expect(try week(s) == 7)
    }

    @Test func withoutAResetNothingChanges() throws {
        let s = try Store(path: ":memory:")
        try line(s, "a", 60, at: T0, measured: T0)
        // Two working sessions' answers out of order; idle ones; a new id after `/clear` with the old reading.
        try line(s, "b", 58, at: T0 + 1, measured: T0 + 1)
        #expect(try week(s) == 60)
        try line(s, "idle", 12, at: T0 + minute, measured: T0 - 30 * hour)
        try line(s, "cleared", 20, at: T0 + 2 * minute, measured: nil)
        #expect(try week(s) == 60)
        try line(s, "b", 61, at: T0 + 3 * minute, measured: T0 + 3 * minute)
        #expect(try week(s) == 61)
        #expect(try s.db.one("SELECT count(*) FROM meta WHERE key LIKE 'limit_reset%'") { $0.int(0) } == 0)
    }

    @Test func aResetOfOneAccountLeavesTheOtherAlone() throws {
        let s = try Store(path: ":memory:"), corp = "/home/u/.claude-x"
        try line(s, "c", 70, at: T0, measured: T0, dir: corp)
        try line(s, "a", 86, at: T0, measured: T0)
        try line(s, "c", 1, at: T0 + hour, measured: T0 + hour, dir: corp)
        #expect(try week(s, account: "corp") == 1 && week(s) == 86)
        try line(s, "c2", 70, at: T0 + hour + minute, measured: T0, dir: corp)
        try line(s, "a2", 85, at: T0 + hour + minute, measured: nil)
        #expect(try week(s, account: "corp") == 1 && week(s) == 86)
    }

    @Test func paceAndUsageCountFromTheReset() throws {
        let s = try resetStore(), at = T0 + 2 * hour
        try line(s, "a", 4, at: at + 20 * minute, measured: at + 20 * minute)
        try line(s, "a", 6, at: at + 30 * minute, measured: at + 30 * minute)
        let r = try #require(try Query(store: s).limits(now: at + 30 * minute).first)
        #expect(r.usedPct == 6 && abs((r.pctPerHour ?? -1) - 12) < 1e-9)  // from 0 % at the reset, not from 86 %
        // 80 → 86 before it, 0 → 6 after it.
        #expect(try TaskTime.limitGrowth(s.db, tool: "claude", window: "seven_day", from: T0 + 1, to: at + hour) == 12)
        #expect(try TaskTime.limitGrowth(s.db, tool: "claude", window: "seven_day", from: at + 21 * minute, to: at + hour) == 2)
    }

    @Test func thresholdsFireOncePerThresholdAndAgainAfterAReset() throws {
        let s = try Store(path: ":memory:")
        var c = NotifyConfig()
        c.quiet = nil; c.summaryAt = nil; c.worklogAt = nil
        let n = Notifier(store: s, config: c, channels: [])
        n.log = { _ in }
        try line(s, "a", 86, at: T0, measured: T0)
        #expect(try n.tick(now: T0 + 1) == ["limit:claude:seven_day:80"])
        try line(s, "idle", 20, at: T0 + minute, measured: T0 - hour)
        try line(s, "a", 87, at: T0 + 2 * minute, measured: T0 + 2 * minute)
        #expect(try n.tick(now: T0 + 3 * minute) == [])
        try line(s, "a", 0, at: T0 + hour, measured: T0 + hour)
        try line(s, "idle2", 86, at: T0 + hour + 1, measured: T0)
        #expect(try n.tick(now: T0 + hour + 2) == [])
        try line(s, "a", 81, at: T0 + 20 * hour, measured: T0 + 20 * hour)
        #expect(try n.tick(now: T0 + 20 * hour + 1) == ["limit:claude:seven_day:80"])
        #expect(try n.tick(now: T0 + 20 * hour + 2) == [])
    }

    /// "Was N %" of the reset at the period's end is the percent since the reset in its middle.
    @Test func theResetNoticeCountsFromTheReset() throws {
        let s = try resetStore()
        try line(s, "a", 33, at: T0 + 30 * hour, measured: T0 + 30 * hour)
        #expect(try Notifier(store: s, config: NotifyConfig(), channels: []).resetEvents(now: resets + minute).isEmpty)
    }

    /// A Mac pulling a server's readings: the export tells of the reset; a server that has not seen it does not bring
    /// the old percent back.
    @Test func anImportFollowsTheReset() throws {
        let server = try resetStore(), mac = try Store(path: ":memory:"), at = T0 + 2 * hour
        func pull(_ s: Store, _ source: String) throws {
            var lines: [String] = []
            try Export.run(store: s, since: 0) { lines.append($0) }
            try ExportImport(store: mac, source: source).apply(lines)
        }
        let old = try Store(path: ":memory:")
        try old.addLimitSnapshot(LimitSnapshot(tool: .claude, window: "seven_day", usedPct: 86, resetsAt: resets, windowMinutes: 10080, ts: at + minute))
        // The Mac's own idle session, and the server not updated yet.
        try line(mac, "m", 86, at: at + minute, measured: T0)
        try pull(old, "old-box")
        #expect(try week(mac) == 86)
        try line(server, "a", 3, at: at + 5 * minute, measured: at + 5 * minute)
        try pull(server, "build-box")
        #expect(try week(mac) == 3)
        try line(mac, "m", 86, at: at + 6 * minute, measured: T0)
        try old.addLimitSnapshot(LimitSnapshot(tool: .claude, window: "seven_day", usedPct: 86, resetsAt: resets, windowMinutes: 10080, ts: at + 7 * minute))
        try pull(old, "old-box"); try pull(server, "build-box")
        #expect(try week(mac) == 3)
        // The Mac's own session gets an answer; the server's older one changes nothing.
        try line(mac, "m", 12, at: at + 9 * minute, measured: at + 9 * minute)
        try pull(server, "build-box")
        #expect(try week(mac) == 12)
    }

    /// The whole way of the status line: sessions first drawn without a reading get one; `idle` is redrawn a minute later.
    @Test(.enabled(if: Sys.exists(zagonBin))) func theStatusLineTellsAReSentReadingFromANewOne() throws {
        let dir = makeTempDir(), s = try Store(path: ":memory:"), r = (Sys.now() + 86400).rounded()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func draw(_ session: String, _ pct: Int?) throws {
            let limits = pct.map { #","rate_limits":{"seven_day":{"used_percentage":\#($0),"resets_at":\#(r)}}"# } ?? ""
            _ = try runZagon(["statusline"], stdin: Array(#"{"session_id":"\#(session)"\#(limits)}"#.utf8),
                             env: ["ZAGON_DIR": dir, "PATH": "/usr/bin:/bin"])
            try SpoolIngest.run(store: s, spoolDir: dir + "/spool")
        }
        func aMinuteLater(_ session: String) {
            let f = dir + "/spool/.limits-" + session, t = String(decoding: Sys.readFile(f) ?? [], as: UTF8.self)
            let rest = t.drop { $0 != " " }
            Sys.writeFile(f, Array((HookSpool.fmt((Double(t.dropLast(rest.count)) ?? 0) - 61) + rest).utf8))
        }
        try draw("idle", nil); try draw("idle", 86)
        #expect(try week(s) == 86)
        try draw("cleared", 40)  // a new id with the reading the process had: not a new answer
        #expect(try week(s) == 86)
        try draw("new", nil); try draw("new", 2)
        #expect(try week(s) == 2)
        aMinuteLater("idle"); try draw("idle", 86)
        aMinuteLater("cleared"); try draw("cleared", 40)
        #expect(try week(s) == 2)
        #expect(spoolLines(dir).count == 5)
        try draw("idle", 3)
        #expect(try week(s) == 3)
    }
}
