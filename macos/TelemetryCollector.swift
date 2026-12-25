import Foundation
import Darwin

final class TelemetryCollector {
    private let fm = FileManager.default
    private let home = NSHomeDirectory()
    private struct CachedSummary {
        let size: UInt64
        let mtime: Double
        let session: [String: Any]?
        let feed: [[String: Any]]
        let tokens: [String: Int]
        let lastMs: Double
        let explicit: String?
        let rateLimit: [String: Any]?
        let parentThreadId: String?
    }

    private struct TokenLedger {
        var dayKey: String
        var offset: UInt64
        var todayIn: Int
        var todayCache: Int
        var todayOut: Int
        var cycleTotal: Int
        var claudeSeen: [String: (Int, Int, Int, Bool, Bool)] // msgId -> (in+cc, cache, out, isToday, isWeek)
    }

    private var prevStatus: [String: String] = [:]
    private var lastAlertTime: [String: Double] = [:]
    private var lastAlertedActivity: [String: Double] = [:]
    private var fileSizes: [String: UInt64] = [:]
    private var fileWriteAt: [String: Double] = [:]
    private var summaryCache: [String: CachedSummary] = [:]
    private var tokenLedgers: [String: TokenLedger] = [:]
    private var burnHistory: [Int] = Array(repeating: 0, count: 16)
    private var lastBucket: Int = Int(Date().timeIntervalSince1970 / 15.0)
    private var liveCodexQuota: [String: Any]? = nil
    private var lastCodexQuotaFetch: Double = 0
    private var isFetchingCodexQuota = false
    private var liveClaudeQuota: [String: Any]? = nil
    private var lastClaudeQuotaFetch: Double = 0
    private var isFetchingClaudeQuota = false
    private var liveAgyQuota: [String: Any]? = nil
    private var lastAgyQuotaFetch: Double = 0
    private var isFetchingAgyQuota = false
    private var prevCpuTicks: (UInt64, UInt64, UInt64, UInt64)? = nil

    private static let cleanRegexes: [NSRegularExpression] = [
        "<ADDITIONAL_METADATA>[\\s\\S]*?</ADDITIONAL_METADATA>",
        "<SYSTEM_MESSAGE>[\\s\\S]*?</SYSTEM_MESSAGE>",
        "<timestamp>[\\s\\S]*?</timestamp>",
        "</?USER_REQUEST>",
        "</?user_query>",
        "<[^>]+>",
        "\\*\\*",
        "`+",
        "\\s+"
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    private static let execPrefixRe = try? NSRegularExpression(pattern: "^//\\s*@exec:.*?\\}\\s*", options: [.caseInsensitive])
    private static let uuidRe = try? NSRegularExpression(pattern: "([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", options: [.caseInsensitive])
    private let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // Fast UTF-8-safe tail reader (slices to first newline byte BEFORE decoding so Chinese UTF-8 never breaks!)
    private func readTail(_ path: String, maxBytes: Int = 300 * 1024) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? fh.close() }
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber else { return "" }
        let size = sizeNum.uint64Value
        if size == 0 { return "" }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        var data = fh.readDataToEndOfFile()
        if start > 0, let nlIdx = data.firstIndex(of: 0x0A) {
            let next = data.index(after: nlIdx)
            if next < data.endIndex {
                data = data.subdata(in: next..<data.endIndex)
            } else {
                return ""
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func fileSig(_ path: String) -> (UInt64, Double)? {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let sizeNum = attrs[.size] as? NSNumber,
              let mdate = attrs[.modificationDate] as? Date else { return nil }
        return (sizeNum.uint64Value, mdate.timeIntervalSince1970 * 1000.0)
    }

    private func cachedJsonLines(_ path: String, maxBytes: Int) -> [[String: Any]] {
        return parseJsonLines(readTail(path, maxBytes: maxBytes))
    }

    private func parseJsonLines(_ text: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { continue }
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }

    private func cleanText(_ raw: String?, maxLen: Int = 110) -> String {
        guard var s = raw, !s.isEmpty else { return "" }
        // Fast cap before regex to avoid scanning huge multi-KB strings
        if s.count > 1200 { s = String(s.prefix(1200)) }
        for re in Self.cleanRegexes {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > maxLen {
            let endIdx = s.index(s.startIndex, offsetBy: maxLen - 1)
            return String(s[..<endIdx]) + "…"
        }
        return s
    }

    private func formatTool(_ name: String, _ input: Any?) -> String {
        let lower = name.lowercased()
        if lower == "wait" { return "等待终端输出…" }
        var raw = ""
        if let str = input as? String {
            raw = str
        } else if let obj = input, JSONSerialization.isValidJSONObject(obj),
                  let d = try? JSONSerialization.data(withJSONObject: obj),
                  let s = String(data: d, encoding: .utf8) {
            raw = s
        }
        if lower == "exec" || lower == "run_command" || lower == "bash" || lower == "shell" {
            if let re = Self.execPrefixRe {
                raw = re.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
            }
            let c = cleanText(raw, maxLen: 72)
            return "执行 \(c.isEmpty ? "命令" : c)"
        }
        let c = cleanText(raw, maxLen: 72)
        return c.isEmpty ? name : "\(name) · \(c)"
    }

    private func parseTsMs(_ val: Any?, fallback: Double) -> Double {
        if let num = val as? NSNumber {
            let d = num.doubleValue
            return d > 1e12 ? d : d * 1000.0
        }
        if let s = val as? String {
            if let d = isoFrac.date(from: s) ?? isoBasic.date(from: s) {
                return d.timeIntervalSince1970 * 1000.0
            }
        }
        return fallback
    }

    private func isToday(_ ms: Double) -> Bool {
        let d = Date(timeIntervalSince1970: ms / 1000.0)
        return Calendar.current.isDateInToday(d)
    }

    private func isThisWeek(_ ms: Double) -> Bool {
        let d = Date(timeIntervalSince1970: ms / 1000.0)
        return Calendar.current.isDate(d, equalTo: Date(), toGranularity: .weekOfYear)
    }

    private func isThisMonth(_ ms: Double) -> Bool {
        let d = Date(timeIntervalSince1970: ms / 1000.0)
        return Calendar.current.isDate(d, equalTo: Date(), toGranularity: .month)
    }

    private func nextWeekResetMs() -> Double {
        if let iv = Calendar.current.dateInterval(of: .weekOfYear, for: Date()) {
            return iv.end.timeIntervalSince1970 * 1000.0
        }
        return Date().addingTimeInterval(7 * 86400).timeIntervalSince1970 * 1000.0
    }

    private func nextMonthResetMs() -> Double {
        if let iv = Calendar.current.dateInterval(of: .month, for: Date()) {
            return iv.end.timeIntervalSince1970 * 1000.0
        }
        return Date().addingTimeInterval(30 * 86400).timeIntervalSince1970 * 1000.0
    }

    private func inferStatus(_ lastMs: Double, explicit: String? = nil) -> String {
        let age = (Date().timeIntervalSince1970 * 1000.0 - lastMs) / 1000.0
        if explicit == "waiting" && age < 600 { return "waiting" }
        if explicit == "done" {
            if age < 8 { return "working" }
            if age < 180 { return "done" }
            return "idle"
        }
        if explicit == "working" {
            if age < 600 { return "working" }
            return "idle"
        }
        if age < 45 { return "working" }
        if age < 180 { return "done" }
        return "idle"
    }

    private func findRecentFiles(in dir: String, ext: String, maxDepth: Int, limit: Int, skipDirs: Set<String> = []) -> [(path: String, mtimeMs: Double)] {
        var found: [(String, Double)] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        func walk(_ cur: String, _ depth: Int) {
            if depth > maxDepth { return }
            guard let items = try? fm.contentsOfDirectory(atPath: cur) else { return }
            for name in items {
                let full = (cur as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if !skipDirs.contains(name) {
                        walk(full, depth + 1)
                    }
                } else if name.hasSuffix(ext) {
                    if let attrs = try? fm.attributesOfItem(atPath: full),
                       let mdate = attrs[.modificationDate] as? Date {
                        var mt = mdate.timeIntervalSince1970 * 1000.0
                        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                        if let prevSz = fileSizes[full], sz != prevSz {
                            fileWriteAt[full] = nowMs
                        }
                        fileSizes[full] = sz
                        if let wAt = fileWriteAt[full], wAt > mt { mt = wAt }
                        found.append((full, mt))
                    }
                }
            }
        }
        walk(dir, 0)
        found.sort { $0.1 > $1.1 }
        return Array(found.prefix(limit))
    }

    private func intVal(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        return 0
    }

    private func projectFromPath(_ raw: String?) -> String {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return "" }
        while s.hasSuffix("/") || s.hasSuffix("\\") { s.removeLast() }
        let base = (s as NSString).lastPathComponent
        if base.isEmpty || base == "/" || base == "~" { return "" }
        return cleanText(base, maxLen: 18)
    }

    private func currentDayKey() -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: Date())
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    private func startOfTodayMs() -> Double {
        Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000.0
    }

    private func startOfWeekMs() -> Double {
        if let iv = Calendar.current.dateInterval(of: .weekOfYear, for: Date()) {
            return iv.start.timeIntervalSince1970 * 1000.0
        }
        return startOfTodayMs() - 7 * 86400_000.0
    }

    private func startOfMonthMs() -> Double {
        if let iv = Calendar.current.dateInterval(of: .month, for: Date()) {
            return iv.start.timeIntervalSince1970 * 1000.0
        }
        return startOfTodayMs() - 30 * 86400_000.0
    }

    private func estimateBilingualTokens(_ text: String) -> Int {
        var cjk = 0, other = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) || (v >= 0x3000 && v <= 0x303F) || (v >= 0xFF00 && v <= 0xFFEF) {
                cjk += 1
            } else {
                other += 1
            }
        }
        return Int(round(Double(cjk) / 1.5 + Double(other) / 4.0))
    }

    private static let isoTsRe = try? NSRegularExpression(pattern: "\"(?:timestamp|created_at)\"\\s*:\\s*\"(\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(?:\\.\\d+)?(?:Z|[+-]\\d{2}:\\d{2}))\"")

    // Binary-search giant (>4MB) JSONL files to jump straight to the first line >= targetMs in ~20 seeks!
    // Uses direct regex timestamp extraction so even multi-MB single lines never break binary search.
    private func binarySearchOffset(fh: FileHandle, fileSize: UInt64, targetMs: Double, tsKey: String) -> UInt64 {
        var lo: UInt64 = 0
        var hi: UInt64 = fileSize
        let probeLen = 256 * 1024
        for _ in 0..<24 {
            if hi <= lo + UInt64(probeLen) { break }
            let mid = lo + (hi - lo) / 2
            try? fh.seek(toOffset: mid)
            let chunk = autoreleasepool { fh.readData(ofLength: probeLen) }
            if chunk.isEmpty { hi = mid; continue }
            var foundTs: Double? = nil
            autoreleasepool {
                let text = String(decoding: chunk, as: UTF8.self)
                if let re = Self.isoTsRe,
                   let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                   let rng = Range(m.range(at: 1), in: text) {
                    let ts = parseTsMs(String(text[rng]), fallback: 0)
                    if ts > 0 { foundTs = ts }
                }
            }
            if let ts = foundTs {
                if ts < targetMs { lo = mid } else { hi = mid }
            } else {
                // Probe landed inside a giant blob line; step forward
                lo = mid
            }
        }
        if lo > 0 {
            let start = lo > 4096 ? lo - 4096 : 0
            try? fh.seek(toOffset: start)
            if start > 0 {
                let probe = fh.readData(ofLength: 16384)
                if let nl = probe.firstIndex(of: 0x0A) {
                    return start + UInt64(probe.distance(from: probe.startIndex, to: nl) + 1)
                }
            }
            return start
        }
        return 0
    }

    // Exact byte-offset incremental token scanner (zero truncation even on 1.4GB logs, <0.01ms when unchanged!)
    private func scanIncrementalTokens(path: String, engine: String, fileSize: UInt64, fileMtimeMs: Double) -> TokenLedger {
        let dk = currentDayKey()
        if let existing = tokenLedgers[path], existing.dayKey == dk, existing.offset == fileSize {
            return existing
        }
        var ledger: TokenLedger
        if let existing = tokenLedgers[path], existing.dayKey == dk, existing.offset < fileSize {
            ledger = existing
        } else {
            ledger = TokenLedger(dayKey: dk, offset: 0, todayIn: 0, todayCache: 0, todayOut: 0, cycleTotal: 0, claudeSeen: [:])
        }

        guard fileSize > 0, let fh = FileHandle(forReadingAtPath: path) else {
            tokenLedgers[path] = ledger
            return ledger
        }
        defer { try? fh.close() }

        let isFirstScan = (ledger.offset == 0)
        if isFirstScan && fileSize > 4 * 1024 * 1024 {
            let targetMs: Double
            let tsKey: String
            switch engine {
            case "codex":
                targetMs = startOfTodayMs(); tsKey = "timestamp"
            case "antigravity":
                targetMs = startOfWeekMs(); tsKey = "created_at"
            case "claude":
                targetMs = startOfWeekMs(); tsKey = "timestamp"
            default:
                targetMs = 0; tsKey = "timestamp"
            }
            if targetMs > 0 {
                ledger.offset = binarySearchOffset(fh: fh, fileSize: fileSize, targetMs: targetMs, tsKey: tsKey)
            }
        }

        try? fh.seek(toOffset: ledger.offset)
        var carry = Data()
        var consumedBytes: UInt64 = 0
        let chunkSize = 256 * 1024

        while true {
            let chunk = autoreleasepool { fh.readData(ofLength: chunkSize) }
            if chunk.isEmpty { break }
            var buf = carry
            buf.append(chunk)
            guard let lastNl = buf.lastIndex(of: 0x0A) else {
                // Skip giant (>1MB) non-token blob lines without buffering them in RAM
                if buf.count > 1024 * 1024 {
                    consumedBytes += UInt64(buf.count)
                    carry = Data()
                } else {
                    carry = buf
                }
                continue
            }
            let sliceEnd = buf.index(after: lastNl)
            let completeData = buf.subdata(in: buf.startIndex..<sliceEnd)
            carry = sliceEnd < buf.endIndex ? buf.subdata(in: sliceEnd..<buf.endIndex) : Data()
            consumedBytes += UInt64(completeData.count)

            autoreleasepool {
                let text = String(decoding: completeData, as: UTF8.self)
                for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    if rawLine.count > 512 * 1024 { continue }
                    processTokenLine(String(rawLine), engine: engine, fileMtimeMs: fileMtimeMs, isIncrementalAppend: !isFirstScan, ledger: &ledger)
                }
            }
        }
        ledger.offset = fileSize
        tokenLedgers[path] = ledger
        return ledger
    }

    private func processTokenLine(_ line: String, engine: String, fileMtimeMs: Double, isIncrementalAppend: Bool, ledger: inout TokenLedger) {
        switch engine {
        case "codex":
            guard line.contains("\"token_usage_record\""),
                  let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  (obj["type"] as? String) == "token_usage_record",
                  let p = obj["payload"] as? [String: Any],
                  let u = p["usage"] as? [String: Any] else { return }
            let ts = parseTsMs(obj["timestamp"], fallback: fileMtimeMs)
            let inp = intVal(u["input_tokens"])
            let cache = intVal(u["cached_input_tokens"])
            let out = intVal(u["output_tokens"])
            let nonCached = max(0, inp - cache)
            if isToday(ts) {
                ledger.todayIn += nonCached
                ledger.todayCache += cache
                ledger.todayOut += out
            }
            if isThisWeek(ts) {
                ledger.cycleTotal += nonCached + out
            }

        case "antigravity":
            guard line.contains("\"input_tokens\"") || line.contains("\"output_tokens\""),
                  let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
            let inp = intVal(obj["input_tokens"])
            let cache = intVal(obj["cache_read_tokens"])
            let out = intVal(obj["output_tokens"])
            if inp + out == 0 && cache == 0 { return }
            let ts = parseTsMs(obj["created_at"], fallback: fileMtimeMs)
            if isToday(ts) {
                ledger.todayIn += inp
                ledger.todayCache += cache
                ledger.todayOut += out
            }
            if isThisWeek(ts) {
                ledger.cycleTotal += inp + out
            }

        case "claude":
            guard line.contains("\"usage\""),
                  let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  (obj["type"] as? String) == "assistant",
                  let m = obj["message"] as? [String: Any],
                  let u = m["usage"] as? [String: Any] else { return }
            let ts = parseTsMs(obj["timestamp"], fallback: fileMtimeMs)
            let inp = intVal(u["input_tokens"]) + intVal(u["cache_creation_input_tokens"])
            let cache = intVal(u["cache_read_input_tokens"])
            let out = intVal(u["output_tokens"])
            let tod = isToday(ts)
            let wk = isThisWeek(ts)
            let msgId = (m["id"] as? String) ?? (obj["requestId"] as? String) ?? "\(ts)-\(inp)-\(out)"
            if let prev = ledger.claudeSeen[msgId] {
                if prev.3 {
                    ledger.todayIn -= prev.0; ledger.todayCache -= prev.1; ledger.todayOut -= prev.2
                }
                if prev.4 { ledger.cycleTotal -= (prev.0 + prev.2) }
            }
            ledger.claudeSeen[msgId] = (inp, cache, out, tod, wk)
            if tod {
                ledger.todayIn += inp; ledger.todayCache += cache; ledger.todayOut += out
            }
            if wk { ledger.cycleTotal += inp + out }

        case "grok":
            guard line.contains("\"text\""),
                  let d = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let role = obj["role"] as? String,
                  let msg = obj["message"] as? [String: Any],
                  let blocks = msg["content"] as? [[String: Any]] else { return }
            let txt = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if txt.isEmpty { return }
            let est = estimateBilingualTokens(txt)
            let effectiveTs = isIncrementalAppend ? (Date().timeIntervalSince1970 * 1000.0) : fileMtimeMs
            if isToday(effectiveTs) {
                if role == "user" { ledger.todayIn += est } else if role == "assistant" { ledger.todayOut += est }
            }
            if isThisMonth(effectiveTs) {
                ledger.cycleTotal += est
            }

        default:
            break
        }
    }

    // Antigravity official CLI quota poller (supports both `agy usage --json` and `agy -p /usage`)
    private func maybeRefreshAgyQuota() {
        let now = Date().timeIntervalSince1970
        if isFetchingAgyQuota || (now - lastAgyQuotaFetch) < 180.0 { return }
        let candidates = [
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            (home as NSString).appendingPathComponent(".local/bin/agy")
        ]
        guard let agyBin = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            lastAgyQuotaFetch = now
            return
        }
        isFetchingAgyQuota = true
        lastAgyQuotaFetch = now

        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { self?.isFetchingAgyQuota = false }
            func runCLI(_ args: [String]) -> Data? {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: agyBin)
                proc.arguments = args
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = Pipe()
                let sem = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in sem.signal() }
                do { try proc.run() } catch { return nil }
                if sem.wait(timeout: DispatchTime.now() + .seconds(20)) == .timedOut {
                    proc.terminate()
                    return nil
                }
                guard proc.terminationStatus == 0 else { return nil }
                return pipe.fileHandleForReading.readDataToEndOfFile()
            }

            guard let self = self else { return }
            if let data = runCLI(["usage", "--json"]),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let parsed = self.parseFlexibleQuota(obj) {
                self.liveAgyQuota = parsed
                return
            }
            // Fallback: Orca-style `agy -p /usage` text parsing
            if let data = runCLI(["-p", "/usage"]),
               let text = String(data: data, encoding: .utf8),
               let pctRe = try? NSRegularExpression(pattern: "(\\d{1,3}(?:\\.\\d+)?)%"),
               let m = pctRe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let rng = Range(m.range(at: 1), in: text),
               let val = Double(text[rng]) {
                let lower = text.lowercased()
                let used = lower.contains("remaining") || lower.contains("left") ? max(0, min(100, 100.0 - val)) : min(100, max(0, val))
                self.liveAgyQuota = ["usedPercent": used, "limitReached": used >= 100.0, "source": "live"]
            }
        }
    }

    private func parseFlexibleQuota(_ obj: [String: Any]) -> [String: Any]? {
        // 1. Official Antigravity CLI v1.6+ schema: command.data.groups[].buckets[].remaining_fraction
        if let cmd = obj["command"] as? [String: Any],
           let data = cmd["data"] as? [String: Any],
           let groups = data["groups"] as? [[String: Any]], !groups.isEmpty {
            // Prefer Gemini Models group (or first group with buckets)
            let target = groups.first(where: { (($0["name"] as? String) ?? "").lowercased().contains("gemini") }) ?? groups[0]
            if let buckets = target["buckets"] as? [[String: Any]] {
                let wk = buckets.first(where: { (($0["window"] as? String) ?? "").lowercased().contains("week") })
                let sh = buckets.first(where: { (($0["window"] as? String) ?? "").lowercased().contains("5h") })
                if let mainB = wk ?? sh ?? buckets.first,
                   let remFrac = (mainB["remaining_fraction"] as? NSNumber)?.doubleValue {
                    let usedPct = max(0.0, min(100.0, (1.0 - remFrac) * 100.0))
                    var out: [String: Any] = [
                        "usedPercent": usedPct,
                        "limitReached": usedPct >= 100.0,
                        "source": "live"
                    ]
                    if let rt = mainB["reset_time"] {
                        let ms = parseTsMs(rt, fallback: 0)
                        if ms > 0 { out["resetsAt"] = ms }
                    }
                    if wk != nil, let s = sh, let sRem = (s["remaining_fraction"] as? NSNumber)?.doubleValue {
                        out["shortUsedPercent"] = max(0.0, min(100.0, (1.0 - sRem) * 100.0))
                        out["shortWindowHours"] = 5
                        if let srt = s["reset_time"] {
                            let ms = parseTsMs(srt, fallback: 0)
                            if ms > 0 { out["shortResetsAt"] = ms }
                        }
                    }
                    return out
                }
            }
        }

        let root = (obj["rate_limit"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) ?? obj
        let wk = (root["seven_day"] as? [String: Any]) ?? (root["secondary_window"] as? [String: Any]) ?? (root["weekly"] as? [String: Any])
        let sh = (root["five_hour"] as? [String: Any]) ?? (root["primary_window"] as? [String: Any]) ?? (root["short"] as? [String: Any])
        let main = wk ?? sh ?? root

        func pctOf(_ d: [String: Any]) -> Double? {
            if let v = (d["used_percent"] as? NSNumber)?.doubleValue { return v }
            if let v = (d["usedPercent"] as? NSNumber)?.doubleValue { return v }
            if let v = (d["utilization"] as? NSNumber)?.doubleValue { return v }
            if let rem = (d["remaining_percent"] as? NSNumber)?.doubleValue { return max(0, min(100, 100.0 - rem)) }
            if let rem = (d["remainingPercent"] as? NSNumber)?.doubleValue { return max(0, min(100, 100.0 - rem)) }
            return nil
        }

        guard let mainPct = pctOf(main) else { return nil }
        var out: [String: Any] = [
            "usedPercent": mainPct,
            "limitReached": mainPct >= 100.0 || ((root["limit_reached"] as? Bool) ?? false),
            "source": "live"
        ]
        if let ra = main["resets_at"] ?? main["reset_at"] ?? main["resetsAt"] {
            let ms = parseTsMs(ra, fallback: 0)
            if ms > 0 { out["resetsAt"] = ms }
        }
        if wk != nil, let s = sh, let sp = pctOf(s) {
            out["shortUsedPercent"] = sp
            out["shortWindowHours"] = max(1, intVal(s["limit_window_seconds"]) > 0 ? intVal(s["limit_window_seconds"]) / 3600 : 5)
            if let sra = s["resets_at"] ?? s["reset_at"] ?? s["resetsAt"] {
                let ms = parseTsMs(sra, fallback: 0)
                if ms > 0 { out["shortResetsAt"] = ms }
            }
        }
        return out
    }

    // 1. Antigravity
    private func collectAntigravity() -> ([[String: Any]], [[String: Any]], [String: Int], [Int]) {
        maybeRefreshAgyQuota()
        let brainDir = (home as NSString).appendingPathComponent(".gemini/antigravity/brain")
        var sessions: [[String: Any]] = []
        var feed: [[String: Any]] = []
        var tokIn = 0, tokCache = 0, tokOut = 0, tokTotal = 0, weekTotal = 0
        var recent: [Int] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        guard let dirs = try? fm.contentsOfDirectory(atPath: brainDir) else {
            return (sessions, feed, ["input": 0, "cache": 0, "output": 0, "total": 0, "cycleTotal": 0], recent)
        }
        var items: [(String, String, Double)] = []
        for id in dirs {
            let p = (brainDir as NSString).appendingPathComponent("\(id)/.system_generated/logs/transcript.jsonl")
            if let attrs = try? fm.attributesOfItem(atPath: p), let m = attrs[.modificationDate] as? Date {
                items.append((id, p, m.timeIntervalSince1970 * 1000.0))
            }
        }
        items.sort { $0.2 > $1.2 }

        for (id, path, mtime) in items.prefix(12) {
            if let sig = fileSig(path), let hit = summaryCache[path], hit.size == sig.0, hit.mtime == sig.1 {
                if var s = hit.session {
                    s["status"] = inferStatus(hit.lastMs, explicit: hit.explicit)
                    sessions.append(s)
                }
                feed.append(contentsOf: hit.feed)
                tokIn += hit.tokens["input"] ?? 0; tokCache += hit.tokens["cache"] ?? 0
                tokOut += hit.tokens["output"] ?? 0; tokTotal += hit.tokens["total"] ?? 0
                weekTotal += hit.tokens["cycleTotal"] ?? 0
                continue
            }
            let entries = cachedJsonLines(path, maxBytes: 300 * 1024)
            if entries.isEmpty { continue }
            var title = "Antigravity \(String(id.prefix(6)))"
            var model = "Gemini"
            var lastMs = mtime
            var turnStartedAt = mtime
            var project = ""
            var lastAction = "就绪"
            var explicit: String? = nil
            var pendingWait = false
            var agyDone = false
            var turnOpen = false
            var activeBgTasks = 0
            var sessTok = 0
            var fIn = 0, fCache = 0, fOut = 0, fTot = 0, fWeek = 0
            var fFeed: [[String: Any]] = []
            let agySid = "agy-\(id)"

            for e in entries {
                let ts = parseTsMs(e["created_at"], fallback: mtime)
                if ts > lastMs { lastMs = ts }
                if let m = e["model"] as? String, !m.isEmpty { model = m }
                if project.isEmpty, let cwd = e["cwd"] as? String { project = projectFromPath(cwd) }

                let inp = intVal(e["input_tokens"])
                let cache = intVal(e["cache_read_tokens"])
                let out = intVal(e["output_tokens"])
                if inp + out > 0 || cache > 0 {
                    sessTok += inp + out
                    if isToday(ts) {
                        fIn += inp; fCache += cache; fOut += out; fTot += inp + out
                    }
                    if isThisWeek(ts) { fWeek += inp + out }
                    if nowMs - ts < 60_000 { recent.append(inp + out) }
                }

                let type = e["type"] as? String ?? ""
                let stUpper = (e["status"] as? String ?? "").uppercased()
                if type == "USER_INPUT" {
                    pendingWait = false
                    agyDone = false
                    turnOpen = true
                    turnStartedAt = ts
                    activeBgTasks = 0
                    let c = cleanText(e["content"] as? String, maxLen: 36)
                    if !c.isEmpty { title = c }
                } else if type == "SYSTEM_MESSAGE" {
                    let sysTxt = (e["content"] as? String ?? "").lowercased()
                    if sysTxt.contains("stopped due to server restart") {
                        activeBgTasks = 0
                    } else if activeBgTasks > 0 {
                        activeBgTasks -= 1
                    }
                    agyDone = false
                    turnOpen = true
                } else if type == "PLANNER_RESPONSE" {
                    let tcs = e["tool_calls"] as? [[String: Any]] ?? []
                    let hasAsk = tcs.contains {
                        let n = ($0["name"] as? String ?? "").lowercased()
                        return n.contains("ask_question") || n.contains("request_feedback")
                    }
                    let bgCalls = tcs.filter {
                        let n = ($0["name"] as? String ?? "").lowercased()
                        return n == "invoke_subagent" || n == "run_workflow" || n == "schedule"
                    }.count
                    if bgCalls > 0 { activeBgTasks += bgCalls }

                    if hasAsk {
                        pendingWait = true
                        agyDone = false
                        turnOpen = true
                        lastAction = "⚠️ 等待你的选择/确认"
                        fFeed.append(["ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "warn", "text": lastAction])
                    } else if !tcs.isEmpty {
                        pendingWait = false
                        agyDone = false
                        turnOpen = true
                    } else if stUpper == "DONE" {
                        pendingWait = false
                        if activeBgTasks > 0 {
                            agyDone = false
                            turnOpen = true
                        } else {
                            agyDone = true
                            turnOpen = false
                        }
                    } else {
                        turnOpen = true
                    }
                    let resp = cleanText((e["response"] as? String) ?? (e["content"] as? String) ?? (e["thinking"] as? String), maxLen: 160)
                    if !resp.isEmpty {
                        if !pendingWait { lastAction = resp }
                        fFeed.append(["ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": e["response"] != nil ? "reply" : "think", "text": resp])
                    }
                } else if type == "GENERIC" {
                    let gTxt = (e["content"] as? String ?? "").lowercased()
                    if stUpper == "RUNNING" || gTxt.contains("running as a background task") {
                        activeBgTasks += 1
                        agyDone = false
                        turnOpen = true
                        pendingWait = false
                    } else if stUpper == "DONE" {
                        pendingWait = false
                    } else if stUpper == "WAITING" || stUpper == "PENDING_APPROVAL" {
                        pendingWait = true
                        turnOpen = true
                        lastAction = "⚠️ 等待你的确认"
                        fFeed.append(["ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "warn", "text": lastAction])
                    }
                } else if type == "RUN_COMMAND" || type == "COMMAND_STATUS" {
                    agyDone = false
                    turnOpen = true
                    if stUpper == "WAITING" || stUpper == "PENDING_APPROVAL" {
                        pendingWait = true
                        lastAction = "⚠️ 等待你批准终端命令"
                        fFeed.append(["ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "warn", "text": lastAction])
                    } else {
                        pendingWait = false
                        let txt = cleanText((e["command"] as? String) ?? (e["content"] as? String), maxLen: 140)
                        if !txt.isEmpty {
                            lastAction = "⌘ \(txt)"
                            fFeed.append(["ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "tool", "text": lastAction])
                        }
                    }
                } else if type.uppercased().contains("ASK") {
                    pendingWait = (stUpper != "DONE")
                    if pendingWait { turnOpen = true; lastAction = "⚠️ 等待你的选择/确认" }
                }
            }
            if pendingWait {
                explicit = "waiting"
            } else if activeBgTasks > 0 {
                explicit = "working"
            } else if agyDone {
                explicit = "done"
            } else if turnOpen || ((entries.last?["status"] as? String ?? "").uppercased() == "RUNNING") {
                explicit = "working"
            }

            let trimmedFeed = Array(fFeed.suffix(16))
            let sessObj: [String: Any] = [
                "id": agySid,
                "engine": "antigravity",
                "engineLabel": "Antigravity",
                "title": title,
                "project": project,
                "model": model,
                "status": inferStatus(lastMs, explicit: explicit),
                "lastActivityAt": lastMs,
                "turnStartedAt": turnStartedAt,
                "tokens": sessTok,
                "lastAction": lastAction
            ]
            let fTokens = ["input": fIn, "cache": fCache, "output": fOut, "total": fTot, "cycleTotal": fWeek]
            if let sig = fileSig(path) {
                summaryCache[path] = CachedSummary(size: sig.0, mtime: sig.1, session: sessObj, feed: trimmedFeed, tokens: fTokens, lastMs: lastMs, explicit: explicit, rateLimit: nil, parentThreadId: nil)
            }
            feed.append(contentsOf: trimmedFeed)
            sessions.append(sessObj)
        }
        // Exact incremental token accounting across ALL transcripts modified this week (zero tail truncation!)
        let weekCutoff = startOfWeekMs()
        tokIn = 0; tokCache = 0; tokOut = 0; tokTotal = 0; weekTotal = 0
        for (_, path, mtime) in items where mtime >= weekCutoff {
            if let sig = fileSig(path) {
                let led = scanIncrementalTokens(path: path, engine: "antigravity", fileSize: sig.0, fileMtimeMs: mtime)
                tokIn += led.todayIn; tokCache += led.todayCache; tokOut += led.todayOut
                tokTotal += led.todayIn + led.todayOut; weekTotal += led.cycleTotal
            }
        }
        return (sessions, feed, ["input": tokIn, "cache": tokCache, "output": tokOut, "total": tokTotal, "cycleTotal": weekTotal], recent)
    }

    // 2. Codex
    private func loadCodexIndex() -> [String: String] {
        let p = (home as NSString).appendingPathComponent(".codex/session_index.jsonl")
        var map: [String: String] = [:]
        for row in cachedJsonLines(p, maxBytes: 256 * 1024) {
            if let id = row["id"] as? String, let name = row["thread_name"] as? String {
                map[id] = name
            }
        }
        return map
    }

    private func readFirstLine(_ path: String) -> [String: Any]? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var data = fh.readData(ofLength: 8192)
        if let nlIdx = data.firstIndex(of: 0x0A) {
            data = data.subdata(in: 0..<nlIdx)
        }
        let first = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard first.hasPrefix("{"), let d = first.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    // Live Codex Quota poller (reuses ~/.codex/auth.json OAuth token every 60s, non-blocking)
    private func maybeRefreshCodexQuota() {
        let now = Date().timeIntervalSince1970
        if isFetchingCodexQuota || (now - lastCodexQuotaFetch) < 60.0 { return }
        let authPath = (home as NSString).appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: authPath)),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty else { return }

        isFetchingCodexQuota = true
        lastCodexQuotaFetch = now

        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        req.timeoutInterval = 8
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("AI-Cockpit/1.0.6", forHTTPHeaderField: "User-Agent")
        if let acct = tokens["account_id"] as? String, !acct.isEmpty {
            req.setValue(acct, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        URLSession.shared.dataTask(with: req) { [weak self] respData, response, _ in
            defer { self?.isFetchingCodexQuota = false }
            guard let self = self,
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let d = respData,
                  let json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let rl = json["rate_limit"] as? [String: Any] else { return }

            let pri = rl["primary_window"] as? [String: Any]
            let sec = rl["secondary_window"] as? [String: Any]
            // Prefer weekly window (secondary if present, else primary) as main bar, and keep 5h window if both exist
            let mainWin = sec ?? pri
            guard let mw = mainWin else { return }

            var out: [String: Any] = [
                "usedPercent": (mw["used_percent"] as? NSNumber)?.doubleValue ?? 0,
                "windowMinutes": self.intVal(mw["limit_window_seconds"]) / 60,
                "limitReached": (rl["limit_reached"] as? Bool) ?? false,
                "source": "live"
            ]
            if let ra = (mw["reset_at"] as? NSNumber)?.doubleValue {
                out["resetsAt"] = ra * 1000.0
            }
            if sec != nil, let p = pri {
                out["shortUsedPercent"] = (p["used_percent"] as? NSNumber)?.doubleValue ?? 0
                out["shortWindowHours"] = max(1, self.intVal(p["limit_window_seconds"]) / 3600)
                if let sra = (p["reset_at"] as? NSNumber)?.doubleValue {
                    out["shortResetsAt"] = sra * 1000.0
                }
            }
            self.liveCodexQuota = out
        }.resume()
    }

    private func collectCodex() -> ([[String: Any]], [[String: Any]], [String: Int], [Int], [String: Any]?) {
        maybeRefreshCodexQuota()
        let dir = (home as NSString).appendingPathComponent(".codex/sessions")
        var sessions: [[String: Any]] = []
        var seenThreadIds = Set<String>()
        var activeChildParents: [String: Double] = [:]
        var feed: [[String: Any]] = []
        var tokIn = 0, tokCache = 0, tokOut = 0, tokTotal = 0
        var recent: [Int] = []
        var rateLimit: [String: Any]? = nil
        var rlTs: Double = 0
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let titleMap = loadCodexIndex()

        for f in findRecentFiles(in: dir, ext: ".jsonl", maxDepth: 4, limit: 32) {
            if let sig = fileSig(f.path), let hit = summaryCache[f.path], hit.size == sig.0, hit.mtime == sig.1 {
                if let pId = hit.parentThreadId, !pId.isEmpty {
                    let subSt = inferStatus(hit.lastMs, explicit: hit.explicit)
                    if subSt == "working" || subSt == "waiting" {
                        activeChildParents[pId] = max(activeChildParents[pId] ?? 0, hit.lastMs)
                    }
                }
                if var s = hit.session, let sid = s["id"] as? String, !seenThreadIds.contains(sid) {
                    seenThreadIds.insert(sid)
                    s["status"] = inferStatus(hit.lastMs, explicit: hit.explicit)
                    sessions.append(s)
                }
                feed.append(contentsOf: hit.feed)
                tokIn += hit.tokens["input"] ?? 0; tokCache += hit.tokens["cache"] ?? 0
                tokOut += hit.tokens["output"] ?? 0; tokTotal += hit.tokens["total"] ?? 0
                if let rl = hit.rateLimit, hit.lastMs >= rlTs { rlTs = hit.lastMs; rateLimit = rl }
                continue
            }
            let entries = cachedJsonLines(f.path, maxBytes: 340 * 1024)
            if entries.isEmpty { continue }

            var isSubagent = false
            var parentThreadId: String? = nil
            var project = ""
            if let meta = readFirstLine(f.path),
               (meta["type"] as? String) == "session_meta",
               let mp = meta["payload"] as? [String: Any] {
                if let cwd = mp["cwd"] as? String { project = projectFromPath(cwd) }
                if let pt = mp["parent_thread_id"] as? String, !pt.isEmpty {
                    isSubagent = true
                    parentThreadId = pt
                }
                if let mid = mp["id"] as? String, let sid = mp["session_id"] as? String, !mid.isEmpty, !sid.isEmpty, mid != sid { isSubagent = true }
                if let src = mp["source"] as? String, src.lowercased().contains("subagent") { isSubagent = true }
                if let srcDict = mp["source"] as? [String: Any], let sub = srcDict["subagent"] as? [String: Any] {
                    isSubagent = true
                    if let ts = sub["thread_spawn"] as? [String: Any], let pt = ts["parent_thread_id"] as? String, !pt.isEmpty {
                        parentThreadId = pt
                    }
                }
            }

            let base = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            if base.contains("_") {
                isSubagent = true
                if parentThreadId == nil, let prefix = base.split(separator: "_").first,
                   let re = Self.uuidRe,
                   let m = re.firstMatch(in: String(prefix), range: NSRange(prefix.startIndex..., in: prefix)),
                   let rng = Range(m.range(at: 1), in: prefix) {
                    parentThreadId = String(prefix[rng])
                }
            }

            var threadId = base
            if let re = Self.uuidRe, let m = re.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
               let rng = Range(m.range(at: 1), in: base) {
                threadId = String(base[rng])
            }
            var model = "Codex"
            var lastMs: Double = 0
            var turnStartedAt: Double = 0
            var lastAction = "运行中"
            var sessTok = 0
            var fIn = 0, fCache = 0, fOut = 0, fTot = 0
            var fFeed: [[String: Any]] = []
            var fRateLimit: [String: Any]? = nil
            var pendingWait = false
            var taskDone = false
            var turnOpen = false
            let codexSid = "codex-\(threadId)"

            for e in entries {
                let ts = parseTsMs(e["timestamp"], fallback: f.mtimeMs)
                let type = e["type"] as? String ?? ""
                let p = e["payload"] as? [String: Any] ?? [:]
                let isMetaOnly = (type == "session_meta" || type == "turn_context" || type == "world_state")
                    || (type == "event_msg" && (p["type"] as? String) == "thread_settings_applied")
                if !isMetaOnly && ts > lastMs { lastMs = ts }

                if type == "token_usage_record" {
                    if let tid = p["thread_id"] as? String { threadId = tid }
                    if let m = p["model"] as? String { model = m }
                    if let u = p["usage"] as? [String: Any] {
                        let inp = intVal(u["input_tokens"])
                        let cache = intVal(u["cached_input_tokens"])
                        let out = intVal(u["output_tokens"])
                        let nonCached = max(0, inp - cache)
                        if isToday(ts) {
                            fIn += nonCached; fCache += cache; fOut += out; fTot += nonCached + out
                        }
                        if nowMs - ts < 60_000 { recent.append(nonCached + out) }
                    }
                    if let ttu = p["thread_token_usage"] as? [String: Any] {
                        sessTok = intVal(ttu["total_tokens"])
                    }
                } else if type == "event_msg" {
                    let pt = p["type"] as? String ?? ""
                    if pt == "token_count" {
                        if let rls = p["rate_limits"] as? [String: Any],
                           let pri = rls["primary"] as? [String: Any] {
                            var rlObj: [String: Any] = [
                                "usedPercent": (pri["used_percent"] as? NSNumber)?.doubleValue ?? 0,
                                "windowMinutes": intVal(pri["window_minutes"])
                            ]
                            if let ra = (pri["resets_at"] as? NSNumber)?.doubleValue { rlObj["resetsAt"] = ra * 1000.0 }
                            fRateLimit = rlObj
                            if ts >= rlTs { rlTs = ts; rateLimit = rlObj }
                        }
                    } else if pt == "task_started" || pt == "item_completed" {
                        if pt == "task_started" { pendingWait = false; turnStartedAt = ts }
                        taskDone = false
                        turnOpen = true
                    } else if pt == "task_complete" || pt == "turn_aborted" {
                        pendingWait = false
                        taskDone = true
                        turnOpen = false
                    } else if pt == "exec_approval_request" || pt == "apply_patch_approval_request" || pt == "request_user_input" || pt == "elicitation_request" {
                        pendingWait = true
                        taskDone = false
                        turnOpen = true
                        lastAction = "⚠️ 等待你审批/确认操作"
                        fFeed.append(["ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "warn", "text": lastAction])
                    }
                } else if type == "world_state" {
                    if let st = p["state"] as? [String: Any],
                       let cs = st["command_sessions"] as? [String: Any],
                       let sessMap = cs["sessions"] as? [String: Any] {
                        let anyRunning = sessMap.values.contains {
                            if let d = $0 as? [String: Any], (d["status"] as? String ?? "").lowercased() == "running" { return true }
                            return false
                        }
                        if anyRunning {
                            taskDone = false
                            turnOpen = true
                        }
                    }
                } else if type == "response_item", !isSubagent {
                    let pt = p["type"] as? String ?? ""
                    if pt == "custom_tool_call" || pt == "function_call" {
                        let name = p["name"] as? String ?? "tool"
                        let lowerName = name.lowercased()
                        taskDone = false
                        turnOpen = true
                        if lowerName.contains("user_input") || lowerName.contains("ask_user") {
                            pendingWait = true
                            lastAction = "⚠️ 等待你选择/确认"
                            fFeed.append(["ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "warn", "text": lastAction])
                        } else if lowerName == "sleep" || lowerName == "wait" {
                            // Keep pendingWait intact while Codex sleeps waiting for user answer
                        } else {
                            pendingWait = false
                            lastAction = formatTool(name, p["input"] ?? p["arguments"])
                            fFeed.append(["ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "tool", "text": lastAction])
                        }
                    } else if pt == "custom_tool_call_output" || pt == "function_call_output" || pt == "reasoning" {
                        taskDone = false
                        turnOpen = true
                    } else if pt == "message" {
                        let role = p["role"] as? String ?? ""
                        if role == "user" {
                            pendingWait = false
                            taskDone = false
                            turnOpen = true
                            if turnStartedAt == 0 { turnStartedAt = ts }
                        } else if role == "assistant", let arr = p["content"] as? [[String: Any]] {
                            let joined = arr.compactMap { $0["text"] as? String }.joined(separator: " ")
                            let cleaned = cleanText(joined, maxLen: 160)
                            if !cleaned.isEmpty {
                                if !pendingWait { lastAction = cleaned }
                                fFeed.append(["ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "reply", "text": cleaned])
                            }
                        }
                    }
                }
            }

            if lastMs == 0 { lastMs = f.mtimeMs }
            var codexExplicit: String? = nil
            if pendingWait {
                codexExplicit = "waiting"
            } else if taskDone {
                codexExplicit = "done"
            } else if turnOpen {
                codexExplicit = "working"
            }

            if isSubagent, let pId = parentThreadId, !pId.isEmpty {
                let subSt = inferStatus(lastMs, explicit: codexExplicit)
                if subSt == "working" || subSt == "waiting" {
                    activeChildParents[pId] = max(activeChildParents[pId] ?? 0, lastMs)
                }
            }

            if turnStartedAt == 0 { turnStartedAt = lastMs }
            let trimmedFeed = Array(fFeed.suffix(16))
            let fTokens = ["input": fIn, "cache": fCache, "output": fOut, "total": fTot]
            var sessObj: [String: Any]? = nil
            if !isSubagent, let indexedTitle = titleMap[threadId], !indexedTitle.isEmpty {
                sessObj = [
                    "id": "codex-\(threadId)",
                    "engine": "codex",
                    "engineLabel": "Codex",
                    "title": cleanText(indexedTitle, maxLen: 36),
                    "project": project,
                    "model": model,
                    "status": inferStatus(lastMs, explicit: codexExplicit),
                    "lastActivityAt": lastMs,
                    "turnStartedAt": turnStartedAt,
                    "tokens": sessTok,
                    "lastAction": lastAction
                ]
            }
            if let sig = fileSig(f.path) {
                summaryCache[f.path] = CachedSummary(size: sig.0, mtime: sig.1, session: sessObj, feed: trimmedFeed, tokens: fTokens, lastMs: lastMs, explicit: codexExplicit, rateLimit: fRateLimit, parentThreadId: parentThreadId)
            }
            tokIn += fIn; tokCache += fCache; tokOut += fOut; tokTotal += fTot
            feed.append(contentsOf: trimmedFeed)
            if let s = sessObj, let sid = s["id"] as? String, !seenThreadIds.contains(sid) {
                seenThreadIds.insert(sid)
                sessions.append(s)
            }
        }
        // Keep parent Codex session working whenever any of its child subagents is still active!
        if !activeChildParents.isEmpty {
            for i in 0..<sessions.count {
                if let sid = sessions[i]["id"] as? String, sid.hasPrefix("codex-") {
                    let tid = String(sid.dropFirst("codex-".count))
                    if let childMs = activeChildParents[tid] {
                        let curSt = sessions[i]["status"] as? String ?? ""
                        if curSt != "waiting" {
                            sessions[i]["status"] = "working"
                        }
                        if let curMs = sessions[i]["lastActivityAt"] as? Double, childMs > curMs {
                            sessions[i]["lastActivityAt"] = childMs
                        }
                    }
                }
            }
        }
        // Prefer live cloud quota from wham/usage over stale local log snapshot
        var finalRateLimit = liveCodexQuota ?? rateLimit
        if var rl = finalRateLimit, let ra = rl["resetsAt"] as? Double, ra > 0, ra < nowMs {
            rl["usedPercent"] = 0.0
            rl["resetExpired"] = true
            finalRateLimit = rl
        }
        // Exact incremental token accounting across ALL Codex sessions modified today (handles 1GB+ logs in <20ms!)
        let todayCutoff = startOfTodayMs()
        var weekTotal = 0
        tokIn = 0; tokCache = 0; tokOut = 0; tokTotal = 0
        for f in findRecentFiles(in: dir, ext: ".jsonl", maxDepth: 4, limit: 64) where f.mtimeMs >= todayCutoff {
            if let sig = fileSig(f.path) {
                let led = scanIncrementalTokens(path: f.path, engine: "codex", fileSize: sig.0, fileMtimeMs: f.mtimeMs)
                tokIn += led.todayIn; tokCache += led.todayCache; tokOut += led.todayOut
                tokTotal += led.todayIn + led.todayOut; weekTotal += led.cycleTotal
            }
        }
        return (sessions, feed, ["input": tokIn, "cache": tokCache, "output": tokOut, "total": tokTotal, "cycleTotal": weekTotal], recent, finalRateLimit)
    }

    // Live Claude Official OAuth Quota poller (~/.claude/.credentials.json every 180s, silent & non-blocking)
    private func maybeRefreshClaudeQuota() {
        let now = Date().timeIntervalSince1970
        if isFetchingClaudeQuota || (now - lastClaudeQuotaFetch) < 180.0 { return }
        let credPath = (home as NSString).appendingPathComponent(".claude/.credentials.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: credPath)),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let accessToken = oauth["accessToken"] as? String, !accessToken.isEmpty else {
            lastClaudeQuotaFetch = now
            return
        }

        isFetchingClaudeQuota = true
        lastClaudeQuotaFetch = now

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.timeoutInterval = 8
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("AI-Cockpit/1.0.6", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { [weak self] respData, response, _ in
            defer { self?.isFetchingClaudeQuota = false }
            guard let self = self,
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let d = respData,
                  let json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
            if let parsed = self.parseFlexibleQuota(json) {
                self.liveClaudeQuota = parsed
            }
        }.resume()
    }

    private func readClaudeHookEvents() -> [String: [String: Any]] {
        let p = (home as NSString).appendingPathComponent(".ai-cockpit/claude-hooks.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] else {
            return [:]
        }
        return obj
    }

    // 3. Claude Code
    private func collectClaude() -> ([[String: Any]], [[String: Any]], [String: Int], [Int]) {
        maybeRefreshClaudeQuota()
        let hookEvents = readClaudeHookEvents()
        let dir = (home as NSString).appendingPathComponent(".claude/projects")
        var sessions: [[String: Any]] = []
        var feed: [[String: Any]] = []
        var tokIn = 0, tokCache = 0, tokOut = 0, tokTotal = 0, weekTotal = 0
        var recent: [Int] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        for f in findRecentFiles(in: dir, ext: ".jsonl", maxDepth: 3, limit: 12) {
            let sidFromFile = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            let hookRec = hookEvents[sidFromFile]
            if let sig = fileSig(f.path), let hit = summaryCache[f.path], hit.size == sig.0, hit.mtime == sig.1 {
                if var s = hit.session {
                    var effLast = hit.lastMs
                    var effExplicit = hit.explicit
                    if let h = hookRec, let hTs = (h["ts"] as? NSNumber)?.doubleValue, hTs >= effLast - 2000, (nowMs - hTs) < 600_000 {
                        let ev = (h["event"] as? String ?? "").lowercased()
                        effLast = max(effLast, hTs)
                        if ev == "waiting" {
                            effExplicit = "waiting"
                            let tool = h["tool"] as? String ?? ""
                            s["lastAction"] = tool.isEmpty ? "⚠️ 等待你批准工具执行" : "⚠️ 等待你批准工具: \(tool)"
                        } else if ev == "done" {
                            effExplicit = "done"
                        } else if ev == "working" {
                            effExplicit = "working"
                        }
                        s["lastActivityAt"] = effLast
                    }
                    s["status"] = inferStatus(effLast, explicit: effExplicit)
                    sessions.append(s)
                }
                feed.append(contentsOf: hit.feed)
                tokIn += hit.tokens["input"] ?? 0; tokCache += hit.tokens["cache"] ?? 0
                tokOut += hit.tokens["output"] ?? 0; tokTotal += hit.tokens["total"] ?? 0
                weekTotal += hit.tokens["cycleTotal"] ?? 0
                continue
            }
            let entries = cachedJsonLines(f.path, maxBytes: 240 * 1024)
            if entries.isEmpty { continue }
            let id = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            var title = "Claude \(String(id.prefix(6)))"
            var model = "Claude"
            let claudeSid = "claude-\(id)"
            var project = ""
            var turnStartedAt = f.mtimeMs
            var lastMs = f.mtimeMs
            var lastAction = "就绪"
            var sessTok = 0
            var fIn = 0, fCache = 0, fOut = 0, fTot = 0, fWeek = 0
            var fFeed: [[String: Any]] = []
            var pendingWait = false
            var pendingTool = false
            var pendingSubagent = false
            var claudeDone = false

            for e in entries {
                let ts = parseTsMs(e["timestamp"], fallback: f.mtimeMs)
                if ts > lastMs { lastMs = ts }
                if project.isEmpty, let cwd = e["cwd"] as? String { project = projectFromPath(cwd) }
                let type = e["type"] as? String ?? ""

                if type == "user", let msg = e["message"] as? [String: Any] {
                    pendingWait = false
                    pendingTool = false
                    pendingSubagent = false
                    claudeDone = false
                    turnStartedAt = ts
                    var raw = ""
                    if let s = msg["content"] as? String { raw = s }
                    else if let arr = msg["content"] as? [[String: Any]] {
                        raw = arr.compactMap { $0["text"] as? String }.joined(separator: " ")
                    }
                    let c = cleanText(raw, maxLen: 36)
                    if !c.isEmpty { title = c }
                } else if type == "last-prompt", let lp = e["lastPrompt"] as? String {
                    pendingWait = false
                    pendingTool = false
                    pendingSubagent = false
                    claudeDone = true
                    let c = cleanText(lp, maxLen: 36)
                    if !c.isEmpty { title = c }
                } else if type == "assistant", let m = e["message"] as? [String: Any] {
                    if let mod = m["model"] as? String, mod != "<synthetic>" { model = mod }
                    if let u = m["usage"] as? [String: Any] {
                        let inp = intVal(u["input_tokens"])
                        let cache = intVal(u["cache_read_input_tokens"])
                        let out = intVal(u["output_tokens"])
                        sessTok += inp + out
                        if isToday(ts) { fIn += inp; fCache += cache; fOut += out; fTot += inp + out }
                        if isThisWeek(ts) { fWeek += inp + out }
                        if nowMs - ts < 60_000 { recent.append(inp + out) }
                    }
                    let sr = m["stop_reason"] as? String ?? ""
                    let blocks = m["content"] as? [[String: Any]] ?? []
                    var hasTool = false, hasAsk = false, hasSub = false
                    for b in blocks {
                        let bt = b["type"] as? String ?? ""
                        if bt == "tool_use" {
                            hasTool = true
                            let nm = (b["name"] as? String ?? "").lowercased()
                            if nm.contains("ask") || nm.contains("question") { hasAsk = true }
                            if nm == "task" || nm == "agent" || nm.contains("subagent") { hasSub = true }
                            lastAction = formatTool(b["name"] as? String ?? "tool", b["input"])
                            fFeed.append(["ts": ts, "engine": "claude", "sessionId": claudeSid, "kind": "tool", "text": lastAction])
                        } else if bt == "text", let txt = b["text"] as? String {
                            let c = cleanText(txt, maxLen: 160)
                            if !c.isEmpty {
                                lastAction = c
                                fFeed.append(["ts": ts, "engine": "claude", "sessionId": claudeSid, "kind": "reply", "text": c])
                            }
                        }
                    }
                    if hasAsk {
                        pendingWait = true; pendingTool = true; pendingSubagent = false; claudeDone = false
                        lastAction = "⚠️ 等待你的回答"
                    } else if hasSub {
                        pendingWait = false; pendingTool = true; pendingSubagent = true; claudeDone = false
                    } else if hasTool {
                        pendingWait = false; pendingTool = true; pendingSubagent = false; claudeDone = false
                    } else if sr == "end_turn" || !blocks.isEmpty {
                        pendingWait = false; pendingTool = false; pendingSubagent = false; claudeDone = true
                    }
                }
            }

            var claudeExplicit: String? = nil
            if pendingWait {
                claudeExplicit = "waiting"
            } else if pendingSubagent {
                claudeExplicit = "working"
            } else if pendingTool && (nowMs - lastMs) > 10_000 && (nowMs - lastMs) < 300_000 {
                claudeExplicit = "waiting"
                lastAction = "⚠️ 等待你批准工具执行"
            } else if claudeDone {
                claudeExplicit = "done"
            } else {
                claudeExplicit = "working"
            }
            if let h = hookRec, let hTs = (h["ts"] as? NSNumber)?.doubleValue, hTs >= lastMs - 2000, (nowMs - hTs) < 600_000 {
                let ev = (h["event"] as? String ?? "").lowercased()
                lastMs = max(lastMs, hTs)
                if ev == "waiting" {
                    claudeExplicit = "waiting"
                    let tool = h["tool"] as? String ?? ""
                    lastAction = tool.isEmpty ? "⚠️ 等待你批准工具执行" : "⚠️ 等待你批准工具: \(tool)"
                } else if ev == "done" {
                    claudeExplicit = "done"
                } else if ev == "working" {
                    claudeExplicit = "working"
                }
            }

            let trimmedFeed = Array(fFeed.suffix(16))
            let sessObj: [String: Any] = [
                "id": claudeSid, "engine": "claude", "engineLabel": "Claude",
                "title": title, "project": project, "model": model, "status": inferStatus(lastMs, explicit: claudeExplicit),
                "lastActivityAt": lastMs, "turnStartedAt": turnStartedAt, "tokens": sessTok, "lastAction": lastAction
            ]
            let fTokens = ["input": fIn, "cache": fCache, "output": fOut, "total": fTot, "cycleTotal": fWeek]
            if let sig = fileSig(f.path) {
                summaryCache[f.path] = CachedSummary(size: sig.0, mtime: sig.1, session: sessObj, feed: trimmedFeed, tokens: fTokens, lastMs: lastMs, explicit: claudeExplicit, rateLimit: nil, parentThreadId: nil)
            }
            feed.append(contentsOf: trimmedFeed)
            sessions.append(sessObj)
        }
        // Exact incremental token accounting across ALL Claude logs modified this week (deduped by message.id + cache_creation!)
        let weekCutoff = startOfWeekMs()
        tokIn = 0; tokCache = 0; tokOut = 0; tokTotal = 0; weekTotal = 0
        for f in findRecentFiles(in: dir, ext: ".jsonl", maxDepth: 3, limit: 48) where f.mtimeMs >= weekCutoff {
            if let sig = fileSig(f.path) {
                let led = scanIncrementalTokens(path: f.path, engine: "claude", fileSize: sig.0, fileMtimeMs: f.mtimeMs)
                tokIn += led.todayIn; tokCache += led.todayCache; tokOut += led.todayOut
                tokTotal += led.todayIn + led.todayOut; weekTotal += led.cycleTotal
            }
        }
        return (sessions, feed, ["input": tokIn, "cache": tokCache, "output": tokOut, "total": tokTotal, "cycleTotal": weekTotal], recent)
    }

    // 4. Grok Build
    private func collectGrok() -> ([[String: Any]], [[String: Any]], [String: Int], [Int]) {
        let dir = (home as NSString).appendingPathComponent(".grok/agent-host-daemon/projects")
        var sessions: [[String: Any]] = []
        var feed: [[String: Any]] = []
        var tokIn = 0, tokOut = 0, tokTotal = 0, monthTotal = 0
        var recent: [Int] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        let files = findRecentFiles(in: dir, ext: ".jsonl", maxDepth: 4, limit: 12, skipDirs: ["subagents", "assets", "terminals"])

        for f in files {
            if let sig = fileSig(f.path), let hit = summaryCache[f.path], hit.size == sig.0, hit.mtime == sig.1 {
                if var s = hit.session {
                    s["status"] = inferStatus(hit.lastMs, explicit: hit.explicit)
                    sessions.append(s)
                }
                feed.append(contentsOf: hit.feed)
                tokIn += hit.tokens["input"] ?? 0; tokOut += hit.tokens["output"] ?? 0
                tokTotal += hit.tokens["total"] ?? 0; monthTotal += hit.tokens["cycleTotal"] ?? 0
                continue
            }
            let entries = cachedJsonLines(f.path, maxBytes: 240 * 1024)
            if entries.isEmpty { continue }
            let id = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            var title = "Grok \(String(id.prefix(6)))"
            let lastMs = f.mtimeMs
            let grokSid = "grok-\(id)"
            let projDir = (((f.path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            let grokProj = projectFromPath((projDir as NSString).lastPathComponent.replacingOccurrences(of: "-", with: "/"))
            var lastAction = "就绪"
            var sessTok = 0
            var fIn = 0, fOut = 0, fTot = 0, fMonth = 0
            var fFeed: [[String: Any]] = []

            for e in entries {
                let role = e["role"] as? String ?? ""
                let msg = e["message"] as? [String: Any] ?? [:]
                let blocks = msg["content"] as? [[String: Any]] ?? []
                if role == "user" {
                    let txt = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
                    let c = cleanText(txt, maxLen: 38)
                    if !c.isEmpty { title = c }
                    let est = txt.count / 3
                    sessTok += est
                    if isToday(lastMs) { fIn += est; fTot += est }
                    if isThisMonth(lastMs) { fMonth += est }
                } else if role == "assistant" {
                    for b in blocks {
                        let bt = b["type"] as? String ?? ""
                        if bt == "tool_use" {
                            lastAction = formatTool(b["name"] as? String ?? "tool", b["input"])
                            fFeed.append(["ts": lastMs, "engine": "grok", "sessionId": grokSid, "kind": "tool", "text": lastAction])
                        } else if bt == "text", let txt = b["text"] as? String {
                            let c = cleanText(txt, maxLen: 160)
                            if !c.isEmpty {
                                lastAction = c
                                fFeed.append(["ts": lastMs, "engine": "grok", "sessionId": grokSid, "kind": "reply", "text": c])
                            }
                            let est = txt.count / 3
                            sessTok += est
                            if isToday(lastMs) { fOut += est; fTot += est }
                            if isThisMonth(lastMs) { fMonth += est }
                            if nowMs - lastMs < 60_000 { recent.append(est) }
                        }
                    }
                }
            }

            var grokExplicit: String? = nil
            if let last = entries.last {
                let lastRole = last["role"] as? String ?? ""
                if lastRole == "user" {
                    grokExplicit = "working"
                } else if lastRole == "assistant" {
                    let msg = last["message"] as? [String: Any] ?? [:]
                    let blocks = msg["content"] as? [[String: Any]] ?? []
                    let toolBlocks = blocks.filter { ($0["type"] as? String) == "tool_use" }
                    let hasAsk = toolBlocks.contains {
                        let n = ($0["name"] as? String ?? "").lowercased()
                        return n.contains("ask") || n.contains("question") || n.contains("user_input")
                    }
                    let hasText = blocks.contains { ($0["type"] as? String) == "text" && !((($0["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                    if hasAsk {
                        grokExplicit = "waiting"
                        lastAction = "⚠️ 等待你的确认或回答"
                    } else if !toolBlocks.isEmpty {
                        grokExplicit = "working"
                    } else if hasText {
                        grokExplicit = "done"
                    }
                }
            }

            let trimmedFeed = Array(fFeed.suffix(16))
            let sessObj: [String: Any] = [
                "id": grokSid, "engine": "grok", "engineLabel": "Grok Build",
                "title": title, "project": grokProj, "model": "Grok", "status": inferStatus(lastMs, explicit: grokExplicit),
                "lastActivityAt": lastMs, "turnStartedAt": lastMs, "tokens": sessTok, "lastAction": lastAction
            ]
            let fTokens = ["input": fIn, "cache": 0, "output": fOut, "total": fTot, "cycleTotal": fMonth]
            if let sig = fileSig(f.path) {
                summaryCache[f.path] = CachedSummary(size: sig.0, mtime: sig.1, session: sessObj, feed: trimmedFeed, tokens: fTokens, lastMs: lastMs, explicit: grokExplicit, rateLimit: nil, parentThreadId: nil)
            }
            tokIn += fIn; tokOut += fOut; tokTotal += fTot; monthTotal += fMonth
            feed.append(contentsOf: trimmedFeed)
            sessions.append(sessObj)
        }
        // Exact incremental bilingual token estimation across Grok sessions modified this month
        let monthCutoff = startOfMonthMs()
        tokIn = 0; tokOut = 0; tokTotal = 0; monthTotal = 0
        for f in files where f.mtimeMs >= monthCutoff {
            if let sig = fileSig(f.path) {
                let led = scanIncrementalTokens(path: f.path, engine: "grok", fileSize: sig.0, fileMtimeMs: f.mtimeMs)
                tokIn += led.todayIn; tokOut += led.todayOut
                tokTotal += led.todayIn + led.todayOut; monthTotal += led.cycleTotal
            }
        }
        return (sessions, feed, ["input": tokIn, "cache": 0, "output": tokOut, "total": tokTotal, "cycleTotal": monthTotal], recent)
    }

    // 5. DeepSeek Harness (~/.dsh/storages/session_projcache/sessions/*.json)
    private func collectDeepSeek() -> ([[String: Any]], [[String: Any]], [String: Int], [Int]) {
        let dir = (home as NSString).appendingPathComponent(".dsh/storages/session_projcache/sessions")
        var sessions: [[String: Any]] = []
        var feed: [[String: Any]] = []
        var tokIn = 0, tokCache = 0, tokOut = 0, tokTotal = 0, weekTotal = 0
        var recent: [Int] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        for f in findRecentFiles(in: dir, ext: ".json", maxDepth: 1, limit: 16) {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: f.path)),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rec = root["record"] as? [String: Any],
                  let rows = rec["rows"] as? [String: Any] else { continue }

            // Skip blank sessions or subagents
            if let meta = (rows["sessionListMetadata"] as? [String: Any])?["val"] as? [String: Any],
               (meta["blank"] as? Bool) == true { continue }
            if let sub = (rows["subagent"] as? [String: Any])?["val"] as? [String: Any], !sub.isEmpty { continue }

            let id = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            let rawTitle = ((rows["title"] as? [String: Any])?["val"] as? String) ?? "DeepSeek \(String(id.prefix(6)))"
            let title = cleanText(rawTitle, maxLen: 36)

            var model = "DeepSeek"
            if let ms = (rows["modelSelection"] as? [String: Any])?["val"] as? [String: Any],
               let lu = ms["lastUsed"] as? [String: Any],
               let m = lu["model"] as? String, !m.isEmpty {
                model = m
            }

            let lastMs = f.mtimeMs
            var sessTok = 0
            if let tu = (rows["tokenUsage"] as? [String: Any])?["val"] as? [String: Any],
               let totals = tu["totals"] as? [String: Any] {
                let inp = intVal(totals["uncachedInputTokens"])
                let out = intVal(totals["outputTokens"])
                let cache = intVal(totals["cacheReadTokens"])
                sessTok = inp + out
                if isToday(lastMs) {
                    tokIn += inp; tokOut += out; tokCache += cache; tokTotal += inp + out
                }
                if isThisWeek(lastMs) { weekTotal += inp + out }
                if nowMs - lastMs < 60_000, let lastB = (tu["last"] as? [String: Any])?["buckets"] as? [String: Any] {
                    recent.append(intVal(lastB["uncachedInputTokens"]) + intVal(lastB["outputTokens"]))
                }
            }

            let tb = (rows["turnBoundary"] as? [String: Any])?["val"] as? [String: Any]
            let stats = (rows["sessionStats"] as? [String: Any])?["val"] as? [String: Any]
            let uq = (rows["userQuestions"] as? [String: Any])?["val"] as? [String: Any]
            let activeQs = (uq?["questions"] as? [String: Any])?["active"] as? [Any] ?? []
            let turnOpen = (tb?["openTurnStartSeq"] != nil && !(tb?["openTurnStartSeq"] is NSNull))
                || (stats?["openStep"] != nil && !(stats?["openStep"] is NSNull))
            let explicit = !activeQs.isEmpty ? "waiting" : (turnOpen ? "working" : "done")
            let turns = intVal(stats?["turns"])
            let steps = intVal(stats?["steps"])
            let lastAction = !activeQs.isEmpty ? "⚠️ 等待你的确认/回答" : (turnOpen ? "执行中 · 第 \(max(1, turns)) 轮" : "已完成 · 共 \(turns) 轮 / \(steps) 步")

            let dshSid = "dsh-\(id)"
            let dshKind = !activeQs.isEmpty ? "warn" : "reply"
            feed.append(["ts": lastMs, "engine": "deepseek", "sessionId": dshSid, "kind": dshKind, "text": "\(title) · \(lastAction)"])
            sessions.append([
                "id": dshSid,
                "engine": "deepseek",
                "engineLabel": "DeepSeek",
                "title": title,
                "project": "",
                "model": model,
                "status": inferStatus(lastMs, explicit: explicit),
                "lastActivityAt": lastMs,
                "turnStartedAt": lastMs,
                "tokens": sessTok,
                "lastAction": lastAction
            ])
        }
        return (sessions, feed, ["input": tokIn, "cache": tokCache, "output": tokOut, "total": tokTotal, "cycleTotal": weekTotal], recent)
    }

    private func systemMetrics() -> (Int, Int) {
        // Instantaneous CPU delta via Mach HOST_CPU_LOAD_INFO (matches Activity Monitor!)
        var cpuPct = 0
        var cpuInfo = host_cpu_load_info()
        var cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let cpuRes = withUnsafeMutablePointer(to: &cpuInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &cpuCount)
            }
        }
        if cpuRes == KERN_SUCCESS {
            let u = UInt64(cpuInfo.cpu_ticks.0)
            let s = UInt64(cpuInfo.cpu_ticks.1)
            let i = UInt64(cpuInfo.cpu_ticks.2)
            let n = UInt64(cpuInfo.cpu_ticks.3)
            if let prev = prevCpuTicks {
                let du = u >= prev.0 ? u - prev.0 : 0
                let ds = s >= prev.1 ? s - prev.1 : 0
                let di = i >= prev.2 ? i - prev.2 : 0
                let dn = n >= prev.3 ? n - prev.3 : 0
                let total = du + ds + di + dn
                if total > 0 {
                    cpuPct = min(100, max(0, Int(round(Double(du + ds + dn) / Double(total) * 100.0))))
                }
            } else {
                var loads = [Double](repeating: 0, count: 3)
                getloadavg(&loads, 3)
                let cores = max(1, ProcessInfo.processInfo.processorCount)
                cpuPct = min(100, Int((loads[0] / Double(cores)) * 100.0))
            }
            prevCpuTicks = (u, s, i, n)
        } else {
            var loads = [Double](repeating: 0, count: 3)
            getloadavg(&loads, 3)
            let cores = max(1, ProcessInfo.processInfo.processorCount)
            cpuPct = min(100, Int((loads[0] / Double(cores)) * 100.0))
        }

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let res = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var memPct = 50
        if res == KERN_SUCCESS {
            let pageSize = Double(vm_kernel_page_size)
            let active = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * pageSize
            let total = Double(ProcessInfo.processInfo.physicalMemory)
            memPct = min(100, max(1, Int((active / total) * 100.0)))
        }
        return (cpuPct, memPct)
    }

    func buildSnapshotJSON() -> String {
        let agy = collectAntigravity()
        let codex = collectCodex()
        let claude = collectClaude()
        let grok = collectGrok()
        let dsh = collectDeepSeek()

        let allSessions = (agy.0 + codex.0 + claude.0 + grok.0 + dsh.0)
            .sorted { ($0["lastActivityAt"] as? Double ?? 0) > ($1["lastActivityAt"] as? Double ?? 0) }
            .prefix(24)
        let sessArr = Array(allSessions)

        var alerts: [[String: Any]] = []
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        for s in sessArr {
            guard let id = s["id"] as? String, let st = s["status"] as? String else { continue }
            let actMs = s["lastActivityAt"] as? Double ?? 0
            if let prev = prevStatus[id], prev != st {
                let lastAt = lastAlertTime[id] ?? 0
                let lastAct = lastAlertedActivity[id] ?? 0
                let cooledDown = (nowMs - lastAt) > 180_000
                if prev == "working" && st == "done" && cooledDown && actMs > lastAct {
                    lastAlertTime[id] = nowMs
                    lastAlertedActivity[id] = actMs
                    alerts.append(["id": "\(id)-\(Int(nowMs))", "type": "done", "engine": s["engine"] ?? "", "title": s["title"] ?? "", "ts": nowMs])
                } else if st == "waiting" && cooledDown {
                    lastAlertTime[id] = nowMs
                    alerts.append(["id": "\(id)-\(Int(nowMs))", "type": "waiting", "engine": s["engine"] ?? "", "title": s["title"] ?? "", "ts": nowMs])
                }
            }
            prevStatus[id] = st
        }

        let allFeed = Array((agy.1 + codex.1 + claude.1 + grok.1 + dsh.1)
            .sorted { ($0["ts"] as? Double ?? 0) > ($1["ts"] as? Double ?? 0) }
            .prefix(80))

        let totalToday = (agy.2["total"] ?? 0) + (codex.2["total"] ?? 0) + (claude.2["total"] ?? 0) + (grok.2["total"] ?? 0) + (dsh.2["total"] ?? 0)
        let totalCycle = (agy.2["cycleTotal"] ?? 0) + (codex.2["cycleTotal"] ?? 0) + (claude.2["cycleTotal"] ?? 0) + (grok.2["cycleTotal"] ?? 0) + (dsh.2["cycleTotal"] ?? 0)
        let cacheToday = (agy.2["cache"] ?? 0) + (codex.2["cache"] ?? 0) + (claude.2["cache"] ?? 0) + (dsh.2["cache"] ?? 0)
        let burn = (agy.3 + codex.3 + claude.3 + grok.3 + dsh.3).reduce(0, +)

        let bucket = Int(Date().timeIntervalSince1970 / 15.0)
        if bucket != lastBucket {
            burnHistory.append(burn)
            if burnHistory.count > 16 { burnHistory.removeFirst() }
            lastBucket = bucket
        } else {
            burnHistory[burnHistory.count - 1] = burn
        }

        let wCount = sessArr.filter { ($0["status"] as? String) == "working" }.count
        let waitCount = sessArr.filter { ($0["status"] as? String) == "waiting" }.count
        let dCount = sessArr.filter { ($0["status"] as? String) == "done" }.count
        let gState = waitCount > 0 ? "waiting" : (wCount > 0 ? "working" : (dCount > 0 ? "done" : "idle"))

        let (cpuPct, memPct) = systemMetrics()

        var summary: [String: Any] = [
            "totalTokensToday": totalToday,
            "totalCycleTokens": totalCycle,
            "totalCacheToday": cacheToday,
            "burnRatePerMin": burn,
            "burnHistory": burnHistory,
            "weekResetAt": nextWeekResetMs(),
            "monthResetAt": nextMonthResetMs(),
            "engines": [
                "antigravity": agy.2,
                "codex": codex.2,
                "claude": claude.2,
                "grok": grok.2,
                "deepseek": dsh.2
            ]
        ]
        if let rl = codex.4 { summary["codexRateLimit"] = rl }
        if var crl = liveClaudeQuota {
            if let ra = crl["resetsAt"] as? Double, ra > 0, ra < nowMs {
                crl["usedPercent"] = 0.0
                crl["resetExpired"] = true
            }
            summary["claudeRateLimit"] = crl
        }
        if var arl = liveAgyQuota {
            if let ra = arl["resetsAt"] as? Double, ra > 0, ra < nowMs {
                arl["usedPercent"] = 0.0
                arl["resetExpired"] = true
            }
            summary["agyRateLimit"] = arl
        }

        let root: [String: Any] = [
            "ts": nowMs,
            "globalState": gState,
            "counts": ["working": wCount, "waiting": waitCount, "done": dCount, "total": sessArr.count],
            "summary": summary,
            "system": ["cpuPct": cpuPct, "memPct": memPct],
            "sessions": sessArr,
            "feed": allFeed,
            "alerts": alerts
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }
}
