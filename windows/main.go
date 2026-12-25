package main

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

//go:embed public/index.html
var embeddedHTML []byte

const defaultPort = 4747

var (
	reMeta    = regexp.MustCompile(`(?is)<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>`)
	reSys     = regexp.MustCompile(`(?is)<SYSTEM_MESSAGE>.*?</SYSTEM_MESSAGE>`)
	reTsTag   = regexp.MustCompile(`(?is)<timestamp>.*?</timestamp>`)
	reTags    = regexp.MustCompile(`<[^>]+>`)
	reSpaces  = regexp.MustCompile(`\s+`)
	reUuid    = regexp.MustCompile(`(?i)([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})`)
	reExecPfx = regexp.MustCompile(`(?i)^//\s*@exec:.*?\}\s*`)
	rePct     = regexp.MustCompile(`(\d{1,3}(?:\.\d+)?)%`)
	reIsoTs   = regexp.MustCompile(`"(?:timestamp|created_at)"\s*:\s*"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))"`)
)

func readTail(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.Size() == 0 {
		return ""
	}
	start := int64(0)
	if st.Size() > maxBytes {
		start = st.Size() - maxBytes
	}
	if _, err := f.Seek(start, io.SeekStart); err != nil {
		return ""
	}
	b, err := io.ReadAll(f)
	if err != nil {
		return ""
	}
	s := string(b)
	if start > 0 {
		if idx := strings.IndexByte(s, '\n'); idx != -1 {
			s = s[idx+1:]
		}
	}
	return s
}

func parseJSONLines(text string) []map[string]any {
	var out []map[string]any
	for _, line := range strings.Split(text, "\n") {
		t := strings.TrimSpace(line)
		if !strings.HasPrefix(t, "{") {
			continue
		}
		var obj map[string]any
		if json.Unmarshal([]byte(t), &obj) == nil {
			out = append(out, obj)
		}
	}
	return out
}

func cleanText(raw string, maxLen int) string {
	if raw == "" {
		return ""
	}
	s := reMeta.ReplaceAllString(raw, " ")
	s = reSys.ReplaceAllString(s, " ")
	s = reTsTag.ReplaceAllString(s, " ")
	s = reTags.ReplaceAllString(s, " ")
	s = strings.ReplaceAll(s, "**", "")
	s = strings.ReplaceAll(s, "`", "")
	s = strings.TrimSpace(reSpaces.ReplaceAllString(s, " "))
	runes := []rune(s)
	if len(runes) > maxLen {
		return string(runes[:maxLen-1]) + "…"
	}
	return s
}

func formatTool(name string, input any) string {
	lower := strings.ToLower(name)
	if lower == "wait" {
		return "等待终端输出…"
	}
	var raw string
	switch v := input.(type) {
	case string:
		raw = v
	default:
		if b, err := json.Marshal(v); err == nil {
			raw = string(b)
		}
	}
	if lower == "exec" || lower == "run_command" || lower == "bash" || lower == "shell" {
		raw = reExecPfx.ReplaceAllString(raw, "")
		c := cleanText(raw, 72)
		if c == "" {
			return "执行命令"
		}
		return "执行 " + c
	}
	c := cleanText(raw, 72)
	if c == "" {
		return name
	}
	return name + " · " + c
}

func parseTsMs(v any, fallback int64) int64 {
	switch t := v.(type) {
	case float64:
		if t > 1e12 {
			return int64(t)
		}
		return int64(t * 1000)
	case string:
		if parsed, err := time.Parse(time.RFC3339Nano, t); err == nil {
			return parsed.UnixMilli()
		}
		if parsed, err := time.Parse(time.RFC3339, t); err == nil {
			return parsed.UnixMilli()
		}
	}
	return fallback
}

func isToday(ms int64) bool {
	t := time.UnixMilli(ms)
	now := time.Now()
	return t.Year() == now.Year() && t.YearDay() == now.YearDay()
}

func isThisWeek(ms int64) bool {
	t := time.UnixMilli(ms)
	y1, w1 := t.ISOWeek()
	y2, w2 := time.Now().ISOWeek()
	return y1 == y2 && w1 == w2
}

func isThisMonth(ms int64) bool {
	t := time.UnixMilli(ms)
	now := time.Now()
	return t.Year() == now.Year() && t.Month() == now.Month()
}

func nextWeekResetMs() int64 {
	now := time.Now()
	wd := int(now.Weekday())
	if wd == 0 {
		wd = 7
	}
	days := 8 - wd
	next := time.Date(now.Year(), now.Month(), now.Day()+days, 0, 0, 0, 0, now.Location())
	return next.UnixMilli()
}

func nextMonthResetMs() int64 {
	now := time.Now()
	next := time.Date(now.Year(), now.Month()+1, 1, 0, 0, 0, 0, now.Location())
	return next.UnixMilli()
}

func inferStatus(lastMs int64, explicit string) string {
	age := float64(time.Now().UnixMilli()-lastMs) / 1000.0
	if explicit == "waiting" && age < 600 {
		return "waiting"
	}
	if explicit == "done" {
		if age < 8 {
			return "working"
		}
		if age < 180 {
			return "done"
		}
		return "idle"
	}
	if explicit == "working" {
		if age < 600 {
			return "working"
		}
		return "idle"
	}
	if age < 45 {
		return "working"
	}
	if age < 180 {
		return "done"
	}
	return "idle"
}

func intVal(v any) int {
	if f, ok := v.(float64); ok {
		return int(f)
	}
	return 0
}

func strVal(v any) string {
	if s, ok := v.(string); ok {
		return s
	}
	return ""
}

func projectFromPath(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.TrimRight(s, `/\`)
	if s == "" {
		return ""
	}
	// handle both / and \ regardless of host OS
	idx := strings.LastIndexAny(s, `/\`)
	base := s
	if idx >= 0 && idx+1 < len(s) {
		base = s[idx+1:]
	}
	if base == "" || base == "~" {
		return ""
	}
	return cleanText(base, 18)
}

type fileRec struct {
	path    string
	mtimeMs int64
	size    int64
}

func liveFileSize(path string, fallback int64) int64 {
	f, err := os.Open(path)
	if err != nil {
		return fallback
	}
	defer f.Close()
	if end, err := f.Seek(0, io.SeekEnd); err == nil {
		return end
	}
	return fallback
}

func (c *Collector) findRecentFiles(root, ext string, maxDepth, limit int, skipDirs map[string]bool) []fileRec {
	var found []fileRec
	rootClean := filepath.Clean(root)
	baseSep := strings.Count(rootClean, string(os.PathSeparator))
	nowMs := time.Now().UnixMilli()

	_ = filepath.WalkDir(rootClean, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		depth := strings.Count(p, string(os.PathSeparator)) - baseSep
		if d.IsDir() {
			if depth > maxDepth || (skipDirs != nil && skipDirs[d.Name()]) {
				return filepath.SkipDir
			}
			return nil
		}
		if strings.HasSuffix(d.Name(), ext) {
			if info, err := d.Info(); err == nil {
				mt := info.ModTime().UnixMilli()
				// On Windows NTFS, FindNextFile caches both ModTime and Size while a file handle is open.
				// Seeking directly on the opened handle reads the true live FCB byte length immediately!
				sz := liveFileSize(p, info.Size())
				if prevSz, ok := c.fileSizes[p]; ok && sz != prevSz {
					c.fileWriteAt[p] = nowMs
				}
				c.fileSizes[p] = sz
				if wAt := c.fileWriteAt[p]; wAt > mt {
					mt = wAt
				}
				found = append(found, fileRec{path: p, mtimeMs: mt, size: sz})
			}
		}
		return nil
	})
	sort.Slice(found, func(i, j int) bool { return found[i].mtimeMs > found[j].mtimeMs })
	if len(found) > limit {
		found = found[:limit]
	}
	return found
}

type engineResult struct {
	sessions  []map[string]any
	feed      []map[string]any
	tokens    map[string]int
	recent    []int
	rateLimit map[string]any
}

type claudeMsgRec struct {
	inp, cache, out int
	isToday, isWeek bool
}

type tokenLedger struct {
	dayKey     string
	offset     int64
	todayIn    int
	todayCache int
	todayOut   int
	cycleTotal int
	claudeSeen map[string]claudeMsgRec
}

type Collector struct {
	home                string
	prevStatus          map[string]string
	lastAlertTime       map[string]int64
	lastAlertedActivity map[string]int64
	fileSizes           map[string]int64
	fileWriteAt         map[string]int64
	tokenLedgers        map[string]*tokenLedger
	burnHist            []int
	lastBucket          int64
	quotaMu             sync.RWMutex
	liveCodexQuota      map[string]any
	lastQuotaFetch      int64
	fetchingQuota       bool
	liveClaudeQuota     map[string]any
	lastClaudeFetch     int64
	fetchingClaude      bool
	liveAgyQuota        map[string]any
	lastAgyFetch        int64
	fetchingAgy         bool
}

func parseFlexibleQuota(obj map[string]any) map[string]any {
	// 1. Official Antigravity CLI v1.6+ schema: command.data.groups[].buckets[].remaining_fraction
	if cmd, ok := obj["command"].(map[string]any); ok {
		if data, ok := cmd["data"].(map[string]any); ok {
			if groups, ok := data["groups"].([]any); ok && len(groups) > 0 {
				var target map[string]any
				for _, gi := range groups {
					if g, ok := gi.(map[string]any); ok {
						if target == nil {
							target = g
						}
						if strings.Contains(strings.ToLower(strVal(g["name"])), "gemini") {
							target = g
							break
						}
					}
				}
				if target != nil {
					if buckets, ok := target["buckets"].([]any); ok {
						var wk, sh, firstB map[string]any
						for _, bi := range buckets {
							if b, ok := bi.(map[string]any); ok {
								if firstB == nil {
									firstB = b
								}
								w := strings.ToLower(strVal(b["window"]))
								if strings.Contains(w, "week") {
									wk = b
								} else if strings.Contains(w, "5h") {
									sh = b
								}
							}
						}
						mainB := wk
						if mainB == nil {
							mainB = sh
						}
						if mainB == nil {
							mainB = firstB
						}
						if mainB != nil {
							if remFrac, ok := mainB["remaining_fraction"].(float64); ok {
								usedPct := (1.0 - remFrac) * 100.0
								if usedPct < 0 {
									usedPct = 0
								}
								if usedPct > 100 {
									usedPct = 100
								}
								out := map[string]any{
									"usedPercent":  usedPct,
									"limitReached": usedPct >= 100.0,
									"source":       "live",
								}
								if ms := parseTsMs(mainB["reset_time"], 0); ms > 0 {
									out["resetsAt"] = ms
								}
								if wk != nil && sh != nil {
									if sRem, ok := sh["remaining_fraction"].(float64); ok {
										sp := (1.0 - sRem) * 100.0
										if sp < 0 {
											sp = 0
										}
										if sp > 100 {
											sp = 100
										}
										out["shortUsedPercent"] = sp
										out["shortWindowHours"] = 5
										if ms := parseTsMs(sh["reset_time"], 0); ms > 0 {
											out["shortResetsAt"] = ms
										}
									}
								}
								return out
							}
						}
					}
				}
			}
		}
	}

	root := obj
	if rl, ok := obj["rate_limit"].(map[string]any); ok {
		root = rl
	} else if u, ok := obj["usage"].(map[string]any); ok {
		root = u
	}
	var wk, sh map[string]any
	for _, k := range []string{"seven_day", "secondary_window", "weekly"} {
		if m, ok := root[k].(map[string]any); ok {
			wk = m
			break
		}
	}
	for _, k := range []string{"five_hour", "primary_window", "short"} {
		if m, ok := root[k].(map[string]any); ok {
			sh = m
			break
		}
	}
	mainWin := wk
	if mainWin == nil {
		mainWin = sh
	}
	if mainWin == nil {
		mainWin = root
	}
	pctOf := func(m map[string]any) (float64, bool) {
		for _, k := range []string{"used_percent", "usedPercent", "utilization"} {
			if f, ok := m[k].(float64); ok {
				return f, true
			}
		}
		for _, k := range []string{"remaining_percent", "remainingPercent"} {
			if f, ok := m[k].(float64); ok {
				v := 100.0 - f
				if v < 0 {
					v = 0
				}
				if v > 100 {
					v = 100
				}
				return v, true
			}
		}
		return 0, false
	}
	mainPct, ok := pctOf(mainWin)
	if !ok {
		return nil
	}
	lr, _ := root["limit_reached"].(bool)
	out := map[string]any{
		"usedPercent":  mainPct,
		"limitReached": lr || mainPct >= 100.0,
		"source":       "live",
	}
	for _, k := range []string{"resets_at", "reset_at", "resetsAt"} {
		if v, exists := mainWin[k]; exists && v != nil {
			if ms := parseTsMs(v, 0); ms > 0 {
				out["resetsAt"] = ms
				break
			}
		}
	}
	if wk != nil && sh != nil {
		if sp, ok := pctOf(sh); ok {
			out["shortUsedPercent"] = sp
			hrs := 5
			if s := intVal(sh["limit_window_seconds"]); s > 0 {
				hrs = max(1, s/3600)
			}
			out["shortWindowHours"] = hrs
			for _, k := range []string{"resets_at", "reset_at", "resetsAt"} {
				if v, exists := sh[k]; exists && v != nil {
					if ms := parseTsMs(v, 0); ms > 0 {
						out["shortResetsAt"] = ms
						break
					}
				}
			}
		}
	}
	return out
}

func (c *Collector) maybeRefreshClaudeQuota() {
	now := time.Now().Unix()
	c.quotaMu.Lock()
	if c.fetchingClaude || now-c.lastClaudeFetch < 180 {
		c.quotaMu.Unlock()
		return
	}
	c.fetchingClaude = true
	c.lastClaudeFetch = now
	c.quotaMu.Unlock()

	go func() {
		defer func() {
			c.quotaMu.Lock()
			c.fetchingClaude = false
			c.quotaMu.Unlock()
		}()
		credPath := filepath.Join(c.home, ".claude", ".credentials.json")
		raw, err := os.ReadFile(credPath)
		if err != nil {
			return
		}
		var root map[string]any
		if json.Unmarshal(raw, &root) != nil {
			return
		}
		oauth, _ := root["claudeAiOauth"].(map[string]any)
		token := strVal(oauth["accessToken"])
		if token == "" {
			return
		}
		req, err := http.NewRequest("GET", "https://api.anthropic.com/api/oauth/usage", nil)
		if err != nil {
			return
		}
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("anthropic-beta", "oauth-2025-04-20")
		req.Header.Set("Accept", "application/json")
		req.Header.Set("User-Agent", "AI-Cockpit/1.0.6")
		client := &http.Client{Timeout: 8 * time.Second}
		resp, err := client.Do(req)
		if err != nil {
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			return
		}
		var body map[string]any
		if json.NewDecoder(resp.Body).Decode(&body) != nil {
			return
		}
		if parsed := parseFlexibleQuota(body); parsed != nil {
			c.quotaMu.Lock()
			c.liveClaudeQuota = parsed
			c.quotaMu.Unlock()
		}
	}()
}

func (c *Collector) maybeRefreshAgyQuota() {
	now := time.Now().Unix()
	c.quotaMu.Lock()
	if c.fetchingAgy || now-c.lastAgyFetch < 180 {
		c.quotaMu.Unlock()
		return
	}
	c.fetchingAgy = true
	c.lastAgyFetch = now
	c.quotaMu.Unlock()

	go func() {
		defer func() {
			c.quotaMu.Lock()
			c.fetchingAgy = false
			c.quotaMu.Unlock()
		}()
		agyBin, err := exec.LookPath("agy")
		if err != nil {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(ctx, agyBin, "usage", "--json").Output(); err == nil {
			var body map[string]any
			if json.Unmarshal(out, &body) == nil {
				if parsed := parseFlexibleQuota(body); parsed != nil {
					c.quotaMu.Lock()
					c.liveAgyQuota = parsed
					c.quotaMu.Unlock()
					return
				}
			}
		}
		// Fallback: Orca-style `agy -p /usage` text parsing
		ctx2, cancel2 := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel2()
		if out2, err := exec.CommandContext(ctx2, agyBin, "-p", "/usage").Output(); err == nil {
			txt := string(out2)
			if m := rePct.FindStringSubmatch(txt); len(m) > 1 {
				if val, err := strconv.ParseFloat(m[1], 64); err == nil {
					lower := strings.ToLower(txt)
					used := val
					if strings.Contains(lower, "remaining") || strings.Contains(lower, "left") {
						used = 100.0 - val
					}
					if used < 0 {
						used = 0
					}
					if used > 100 {
						used = 100
					}
					c.quotaMu.Lock()
					c.liveAgyQuota = map[string]any{"usedPercent": used, "limitReached": used >= 100.0, "source": "live"}
					c.quotaMu.Unlock()
				}
			}
		}
	}()
}

func (c *Collector) readClaudeHookEvents() map[string]map[string]any {
	p := filepath.Join(c.home, ".ai-cockpit", "claude-hooks.json")
	raw, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	var out map[string]map[string]any
	if json.Unmarshal(raw, &out) != nil {
		return nil
	}
	return out
}

const winClaudeHookTag = "ai-cockpit-claude-hook.ps1"

func isWinClaudeHookEnabled(home string) bool {
	p := filepath.Join(home, ".claude", "settings.json")
	raw, err := os.ReadFile(p)
	if err != nil {
		return false
	}
	return strings.Contains(string(raw), winClaudeHookTag)
}

func setWinClaudeHook(home string, enabled bool) bool {
	settingsPath := filepath.Join(home, ".claude", "settings.json")
	cockpitDir := filepath.Join(home, ".ai-cockpit")
	scriptPath := filepath.Join(cockpitDir, winClaudeHookTag)
	statePath := filepath.Join(cockpitDir, "claude-hooks.json")

	root := map[string]any{}
	if raw, err := os.ReadFile(settingsPath); err == nil {
		_ = json.Unmarshal(raw, &root)
	}
	hooks, _ := root["hooks"].(map[string]any)
	if hooks == nil {
		hooks = map[string]any{}
	}
	events := []string{"PermissionRequest", "Stop", "PostToolUse", "UserPromptSubmit"}
	for _, ev := range events {
		if arr, ok := hooks[ev].([]any); ok {
			var kept []any
			for _, item := range arr {
				m, _ := item.(map[string]any)
				sub, _ := m["hooks"].([]any)
				ours := false
				for _, s := range sub {
					if sm, ok := s.(map[string]any); ok && strings.Contains(strVal(sm["command"]), winClaudeHookTag) {
						ours = true
					}
				}
				if !ours {
					kept = append(kept, item)
				}
			}
			if len(kept) == 0 {
				delete(hooks, ev)
			} else {
				hooks[ev] = kept
			}
		}
	}

	if enabled {
		_ = os.MkdirAll(cockpitDir, 0755)
		ps := `param($evName)
$raw = [Console]::In.ReadToEnd()
try { $d = $raw | ConvertFrom-Json } catch { $d = @{} }
$sid = $d.session_id
if (-not $sid) { exit 0 }
$en = if ($d.hook_event_name) { $d.hook_event_name } else { $evName }
$ev = switch ($en) { "PermissionRequest" { "waiting" } "Stop" { "done" } default { "working" } }
$p = Join-Path $HOME ".ai-cockpit\claude-hooks.json"
$st = @{}
if (Test-Path $p) {
  try {
    $obj = Get-Content $p -Raw | ConvertFrom-Json
    $obj.PSObject.Properties | ForEach-Object { $st[$_.Name] = $_.Value }
  } catch {}
}
$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$st[$sid] = @{ event = $ev; tool = ($d.tool_name + ""); ts = $nowMs }
$st | ConvertTo-Json -Depth 4 -Compress | Set-Content -Path $p -Encoding UTF8
`
		_ = os.WriteFile(scriptPath, []byte(ps), 0644)
		for _, ev := range events {
			var list []any
			if cur, ok := hooks[ev].([]any); ok {
				list = cur
			}
			list = append(list, map[string]any{
				"matcher": "",
				"hooks": []any{map[string]any{
					"type":    "command",
					"command": fmt.Sprintf(`powershell -NoProfile -ExecutionPolicy Bypass -File "%s" %s`, scriptPath, ev),
				}},
			})
			hooks[ev] = list
		}
		root["hooks"] = hooks
	} else {
		if len(hooks) == 0 {
			delete(root, "hooks")
		} else {
			root["hooks"] = hooks
		}
		_ = os.Remove(scriptPath)
		_ = os.Remove(statePath)
	}

	_ = os.MkdirAll(filepath.Dir(settingsPath), 0755)
	if out, err := json.MarshalIndent(root, "", "  "); err == nil {
		_ = os.WriteFile(settingsPath, out, 0644)
	}
	return isWinClaudeHookEnabled(home)
}

func (c *Collector) maybeRefreshCodexQuota() {
	now := time.Now().Unix()
	c.quotaMu.Lock()
	if c.fetchingQuota || now-c.lastQuotaFetch < 60 {
		c.quotaMu.Unlock()
		return
	}
	c.fetchingQuota = true
	c.lastQuotaFetch = now
	c.quotaMu.Unlock()

	go func() {
		defer func() {
			c.quotaMu.Lock()
			c.fetchingQuota = false
			c.quotaMu.Unlock()
		}()
		authPath := filepath.Join(c.home, ".codex", "auth.json")
		raw, err := os.ReadFile(authPath)
		if err != nil {
			return
		}
		var auth map[string]any
		if json.Unmarshal(raw, &auth) != nil {
			return
		}
		tokens, _ := auth["tokens"].(map[string]any)
		accessToken := strVal(tokens["access_token"])
		if accessToken == "" {
			return
		}
		req, err := http.NewRequest("GET", "https://chatgpt.com/backend-api/wham/usage", nil)
		if err != nil {
			return
		}
		req.Header.Set("Authorization", "Bearer "+accessToken)
		req.Header.Set("Accept", "application/json")
		req.Header.Set("User-Agent", "AI-Cockpit/1.0.6")
		if acct := strVal(tokens["account_id"]); acct != "" {
			req.Header.Set("ChatGPT-Account-Id", acct)
		}
		client := &http.Client{Timeout: 8 * time.Second}
		resp, err := client.Do(req)
		if err != nil {
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != 200 {
			return
		}
		var body map[string]any
		if json.NewDecoder(resp.Body).Decode(&body) != nil {
			return
		}
		rl, _ := body["rate_limit"].(map[string]any)
		if rl == nil {
			return
		}
		pri, _ := rl["primary_window"].(map[string]any)
		sec, _ := rl["secondary_window"].(map[string]any)
		mainWin := sec
		if mainWin == nil {
			mainWin = pri
		}
		if mainWin == nil {
			return
		}
		out := map[string]any{
			"usedPercent":   mainWin["used_percent"],
			"windowMinutes": intVal(mainWin["limit_window_seconds"]) / 60,
			"limitReached":  rl["limit_reached"],
			"source":        "live",
		}
		if ra, ok := mainWin["reset_at"].(float64); ok {
			out["resetsAt"] = int64(ra * 1000)
		}
		if sec != nil && pri != nil {
			out["shortUsedPercent"] = pri["used_percent"]
			out["shortWindowHours"] = max(1, intVal(pri["limit_window_seconds"])/3600)
			if sra, ok := pri["reset_at"].(float64); ok {
				out["shortResetsAt"] = int64(sra * 1000)
			}
		}
		c.quotaMu.Lock()
		c.liveCodexQuota = out
		c.quotaMu.Unlock()
	}()
}

func currentDayKey() string {
	return time.Now().Format("2006-01-02")
}

func startOfTodayMs() int64 {
	now := time.Now()
	return time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, now.Location()).UnixMilli()
}

func startOfWeekMs() int64 {
	now := time.Now()
	wd := int(now.Weekday())
	if wd == 0 {
		wd = 7
	}
	return time.Date(now.Year(), now.Month(), now.Day()-(wd-1), 0, 0, 0, 0, now.Location()).UnixMilli()
}

func startOfMonthMs() int64 {
	now := time.Now()
	return time.Date(now.Year(), now.Month(), 1, 0, 0, 0, 0, now.Location()).UnixMilli()
}

func estimateBilingualTokens(text string) int {
	cjk, other := 0, 0
	for _, r := range text {
		if (r >= 0x4E00 && r <= 0x9FFF) || (r >= 0x3400 && r <= 0x4DBF) || (r >= 0x3000 && r <= 0x303F) || (r >= 0xFF00 && r <= 0xFFEF) {
			cjk++
		} else {
			other++
		}
	}
	return int(math.Round(float64(cjk)/1.5 + float64(other)/4.0))
}

func binarySearchOffset(f *os.File, fileSize, targetMs int64, tsKey string) int64 {
	lo, hi := int64(0), fileSize
	buf := make([]byte, 256*1024)
	for i := 0; i < 24 && hi > lo+int64(len(buf)); i++ {
		mid := lo + (hi-lo)/2
		if _, err := f.Seek(mid, io.SeekStart); err != nil {
			break
		}
		n, _ := f.Read(buf)
		if n == 0 {
			hi = mid
			continue
		}
		var foundTs int64
		if m := reIsoTs.FindSubmatch(buf[:n]); len(m) > 1 {
			foundTs = parseTsMs(string(m[1]), 0)
		}
		if foundTs > 0 {
			if foundTs < targetMs {
				lo = mid
			} else {
				hi = mid
			}
		} else {
			lo = mid
		}
	}
	if lo > 0 {
		start := lo - 4096
		if start < 0 {
			start = 0
		}
		if start > 0 {
			if _, err := f.Seek(start, io.SeekStart); err == nil {
				probe := make([]byte, 16384)
				n, _ := f.Read(probe)
				if nl := bytes.IndexByte(probe[:n], '\n'); nl != -1 {
					return start + int64(nl+1)
				}
			}
		}
		return start
	}
	return 0
}

func (c *Collector) scanIncrementalTokens(path, engine string, fileSize, fileMtimeMs int64) *tokenLedger {
	dk := currentDayKey()
	if ex, ok := c.tokenLedgers[path]; ok && ex.dayKey == dk && ex.offset == fileSize {
		return ex
	}
	var led *tokenLedger
	if ex, ok := c.tokenLedgers[path]; ok && ex.dayKey == dk && ex.offset < fileSize {
		led = ex
	} else {
		led = &tokenLedger{dayKey: dk, claudeSeen: map[string]claudeMsgRec{}}
		c.tokenLedgers[path] = led
	}
	if fileSize <= 0 {
		return led
	}
	f, err := os.Open(path)
	if err != nil {
		return led
	}
	defer f.Close()

	isFirst := led.offset == 0
	if isFirst && fileSize > 4*1024*1024 {
		var targetMs int64
		tsKey := "timestamp"
		switch engine {
		case "codex":
			targetMs = startOfTodayMs()
		case "antigravity":
			targetMs = startOfWeekMs()
			tsKey = "created_at"
		case "claude":
			targetMs = startOfWeekMs()
		}
		if targetMs > 0 {
			led.offset = binarySearchOffset(f, fileSize, targetMs, tsKey)
		}
	}
	if _, err := f.Seek(led.offset, io.SeekStart); err != nil {
		return led
	}
	chunk := make([]byte, 256*1024)
	var carry []byte
	var consumed int64
	for {
		n, err := f.Read(chunk)
		if n > 0 {
			buf := append(carry, chunk[:n]...)
			lastNl := bytes.LastIndexByte(buf, '\n')
			if lastNl == -1 {
				if len(buf) > 1024*1024 {
					carry = nil
				} else {
					carry = buf
				}
			} else {
				complete := buf[:lastNl+1]
				carry = append([]byte(nil), buf[lastNl+1:]...)
				consumed += int64(len(complete))
				for _, line := range strings.Split(string(complete), "\n") {
					if line != "" && len(line) <= 512*1024 {
						processTokenLine(line, engine, fileMtimeMs, !isFirst, led)
					}
				}
			}
		}
		if err != nil {
			break
		}
	}
	led.offset = fileSize
	return led
}

func processTokenLine(line, engine string, fileMtimeMs int64, isAppend bool, led *tokenLedger) {
	switch engine {
	case "codex":
		if !strings.Contains(line, `"token_usage_record"`) {
			return
		}
		var obj map[string]any
		if json.Unmarshal([]byte(line), &obj) != nil || strVal(obj["type"]) != "token_usage_record" {
			return
		}
		p, _ := obj["payload"].(map[string]any)
		u, _ := p["usage"].(map[string]any)
		if u == nil {
			return
		}
		ts := parseTsMs(obj["timestamp"], fileMtimeMs)
		inp := intVal(u["input_tokens"])
		cache := intVal(u["cached_input_tokens"])
		out := intVal(u["output_tokens"])
		nonCached := max(0, inp-cache)
		if isToday(ts) {
			led.todayIn += nonCached
			led.todayCache += cache
			led.todayOut += out
		}
		if isThisWeek(ts) {
			led.cycleTotal += nonCached + out
		}
	case "antigravity":
		if !strings.Contains(line, `"input_tokens"`) && !strings.Contains(line, `"output_tokens"`) {
			return
		}
		var obj map[string]any
		if json.Unmarshal([]byte(line), &obj) != nil {
			return
		}
		inp := intVal(obj["input_tokens"])
		cache := intVal(obj["cache_read_tokens"])
		out := intVal(obj["output_tokens"])
		if inp+out == 0 && cache == 0 {
			return
		}
		ts := parseTsMs(obj["created_at"], fileMtimeMs)
		if isToday(ts) {
			led.todayIn += inp
			led.todayCache += cache
			led.todayOut += out
		}
		if isThisWeek(ts) {
			led.cycleTotal += inp + out
		}
	case "claude":
		if !strings.Contains(line, `"usage"`) {
			return
		}
		var obj map[string]any
		if json.Unmarshal([]byte(line), &obj) != nil || strVal(obj["type"]) != "assistant" {
			return
		}
		m, _ := obj["message"].(map[string]any)
		u, _ := m["usage"].(map[string]any)
		if u == nil {
			return
		}
		ts := parseTsMs(obj["timestamp"], fileMtimeMs)
		inp := intVal(u["input_tokens"]) + intVal(u["cache_creation_input_tokens"])
		cache := intVal(u["cache_read_input_tokens"])
		out := intVal(u["output_tokens"])
		tod, wk := isToday(ts), isThisWeek(ts)
		mid := strVal(m["id"])
		if mid == "" {
			mid = strVal(obj["requestId"])
		}
		if mid == "" {
			mid = fmt.Sprintf("%d-%d-%d", ts, inp, out)
		}
		if prev, ok := led.claudeSeen[mid]; ok {
			if prev.isToday {
				led.todayIn -= prev.inp
				led.todayCache -= prev.cache
				led.todayOut -= prev.out
			}
			if prev.isWeek {
				led.cycleTotal -= (prev.inp + prev.out)
			}
		}
		led.claudeSeen[mid] = claudeMsgRec{inp, cache, out, tod, wk}
		if tod {
			led.todayIn += inp
			led.todayCache += cache
			led.todayOut += out
		}
		if wk {
			led.cycleTotal += inp + out
		}
	case "grok":
		if !strings.Contains(line, `"text"`) {
			return
		}
		var obj map[string]any
		if json.Unmarshal([]byte(line), &obj) != nil {
			return
		}
		role := strVal(obj["role"])
		msg, _ := obj["message"].(map[string]any)
		blocks, _ := msg["content"].([]any)
		var sb strings.Builder
		for _, bi := range blocks {
			if b, ok := bi.(map[string]any); ok {
				if t := strVal(b["text"]); t != "" {
					sb.WriteString(t)
					sb.WriteByte(' ')
				}
			}
		}
		if sb.Len() == 0 {
			return
		}
		est := estimateBilingualTokens(sb.String())
		effTs := fileMtimeMs
		if isAppend {
			effTs = time.Now().UnixMilli()
		}
		if isToday(effTs) {
			if role == "user" {
				led.todayIn += est
			} else if role == "assistant" {
				led.todayOut += est
			}
		}
		if isThisMonth(effTs) {
			led.cycleTotal += est
		}
	}
}

func newCollector() *Collector {
	h, _ := os.UserHomeDir()
	return &Collector{
		home:                h,
		prevStatus:          map[string]string{},
		lastAlertTime:       map[string]int64{},
		lastAlertedActivity: map[string]int64{},
		fileSizes:           map[string]int64{},
		fileWriteAt:         map[string]int64{},
		tokenLedgers:        map[string]*tokenLedger{},
		burnHist:            make([]int, 16),
		lastBucket:          time.Now().Unix() / 15,
	}
}

func (c *Collector) collectAntigravity() engineResult {
	c.maybeRefreshAgyQuota()
	res := engineResult{tokens: map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0}}
	brainDir := filepath.Join(c.home, ".gemini", "antigravity", "brain")
	dirs, err := os.ReadDir(brainDir)
	if err != nil {
		return res
	}
	var items []struct {
		id      string
		path    string
		mtimeMs int64
	}
	for _, d := range dirs {
		if !d.IsDir() {
			continue
		}
		p := filepath.Join(brainDir, d.Name(), ".system_generated", "logs", "transcript.jsonl")
		if st, err := os.Stat(p); err == nil {
			items = append(items, struct {
				id      string
				path    string
				mtimeMs int64
			}{d.Name(), p, st.ModTime().UnixMilli()})
		}
	}
	sort.Slice(items, func(i, j int) bool { return items[i].mtimeMs > items[j].mtimeMs })
	if len(items) > 12 {
		items = items[:12]
	}
	nowMs := time.Now().UnixMilli()

	for _, it := range items {
		entries := parseJSONLines(readTail(it.path, 300*1024))
		if len(entries) == 0 {
			continue
		}
		title := "Antigravity " + it.id[:min(6, len(it.id))]
		model := "Gemini"
		lastMs := it.mtimeMs
		turnStartedAt := it.mtimeMs
		project := ""
		agySid := "agy-" + it.id
		lastAction := "就绪"
		explicit := ""
		pendingWait := false
		agyDone := false
		turnOpen := false
		activeBgTasks := 0
		sessTok := 0

		for _, e := range entries {
			ts := parseTsMs(e["created_at"], it.mtimeMs)
			if ts > lastMs {
				lastMs = ts
			}
			if m := strVal(e["model"]); m != "" {
				model = m
			}
			if project == "" {
				if cwd := strVal(e["cwd"]); cwd != "" {
					project = projectFromPath(cwd)
				}
			}
			inp := intVal(e["input_tokens"])
			cache := intVal(e["cache_read_tokens"])
			out := intVal(e["output_tokens"])
			if inp+out > 0 || cache > 0 {
				sessTok += inp + out
				if isToday(ts) {
					res.tokens["input"] += inp
					res.tokens["cache"] += cache
					res.tokens["output"] += out
					res.tokens["total"] += inp + out
				}
				if isThisWeek(ts) {
					res.tokens["cycleTotal"] += inp + out
				}
				if nowMs-ts < 60_000 {
					res.recent = append(res.recent, inp+out)
				}
			}
			tp := strVal(e["type"])
			stUpper := strings.ToUpper(strVal(e["status"]))
			switch {
			case tp == "USER_INPUT":
				pendingWait = false
				agyDone = false
				turnOpen = true
				turnStartedAt = ts
				activeBgTasks = 0
				if ct := cleanText(strVal(e["content"]), 36); ct != "" {
					title = ct
				}
			case tp == "SYSTEM_MESSAGE":
				sysTxt := strings.ToLower(strVal(e["content"]))
				if strings.Contains(sysTxt, "stopped due to server restart") {
					activeBgTasks = 0
				} else if activeBgTasks > 0 {
					activeBgTasks--
				}
				agyDone = false
				turnOpen = true
			case tp == "PLANNER_RESPONSE":
				tcs, _ := e["tool_calls"].([]any)
				hasAsk := false
				bgCalls := 0
				for _, tci := range tcs {
					if tc, ok := tci.(map[string]any); ok {
						nm := strings.ToLower(strVal(tc["name"]))
						if strings.Contains(nm, "ask_question") || strings.Contains(nm, "request_feedback") {
							hasAsk = true
						}
						if nm == "invoke_subagent" || nm == "run_workflow" || nm == "schedule" {
							bgCalls++
						}
					}
				}
				if bgCalls > 0 {
					activeBgTasks += bgCalls
				}
				if hasAsk {
					pendingWait = true
					agyDone = false
					turnOpen = true
					lastAction = "⚠️ 等待你的选择/确认"
				} else if len(tcs) > 0 {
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
				raw := strVal(e["response"])
				if raw == "" {
					raw = strVal(e["content"])
				}
				if raw == "" {
					raw = strVal(e["thinking"])
				}
				if ct := cleanText(raw, 160); ct != "" {
					if !pendingWait {
						lastAction = ct
					}
					res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "reply", "text": ct})
				}
			case tp == "GENERIC":
				gTxt := strings.ToLower(strVal(e["content"]))
				if stUpper == "RUNNING" || strings.Contains(gTxt, "running as a background task") {
					activeBgTasks++
					agyDone = false
					turnOpen = true
					pendingWait = false
				} else if stUpper == "DONE" {
					pendingWait = false
				} else if stUpper == "WAITING" || stUpper == "PENDING_APPROVAL" {
					pendingWait = true
					turnOpen = true
					lastAction = "⚠️ 等待你的确认"
				}
			case tp == "RUN_COMMAND" || tp == "COMMAND_STATUS":
				agyDone = false
				turnOpen = true
				if stUpper == "WAITING" || stUpper == "PENDING_APPROVAL" {
					pendingWait = true
					lastAction = "⚠️ 等待你批准终端命令"
				} else {
					pendingWait = false
					raw := strVal(e["command"])
					if raw == "" {
						raw = strVal(e["content"])
					}
					if ct := cleanText(raw, 140); ct != "" {
						lastAction = "⌘ " + ct
						res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "antigravity", "sessionId": agySid, "kind": "tool", "text": lastAction})
					}
				}
			case strings.Contains(strings.ToUpper(tp), "ASK"):
				pendingWait = (stUpper != "DONE")
				if pendingWait {
					turnOpen = true
					lastAction = "⚠️ 等待你的选择/确认"
				}
			}
		}
		if pendingWait {
			explicit = "waiting"
		} else if activeBgTasks > 0 {
			explicit = "working"
		} else if agyDone {
			explicit = "done"
		} else if turnOpen || strings.ToUpper(strVal(entries[len(entries)-1]["status"])) == "RUNNING" {
			explicit = "working"
		}
		res.sessions = append(res.sessions, map[string]any{
			"id": agySid, "engine": "antigravity", "engineLabel": "Antigravity",
			"title": title, "project": project, "model": model, "status": inferStatus(lastMs, explicit),
			"lastActivityAt": lastMs, "turnStartedAt": turnStartedAt, "tokens": sessTok, "lastAction": lastAction,
		})
	}
	weekCutoff := startOfWeekMs()
	res.tokens = map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0, "cycleTotal": 0}
	for _, it := range items {
		if it.mtimeMs >= weekCutoff {
			sz := liveFileSize(it.path, 0)
			led := c.scanIncrementalTokens(it.path, "antigravity", sz, it.mtimeMs)
			res.tokens["input"] += led.todayIn
			res.tokens["cache"] += led.todayCache
			res.tokens["output"] += led.todayOut
			res.tokens["total"] += led.todayIn + led.todayOut
			res.tokens["cycleTotal"] += led.cycleTotal
		}
	}
	return res
}

func readFirstJSONLine(path string) map[string]any {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	buf := make([]byte, 8192)
	n, _ := f.Read(buf)
	if n <= 0 {
		return nil
	}
	s := string(buf[:n])
	if idx := strings.IndexByte(s, '\n'); idx != -1 {
		s = s[:idx]
	}
	var obj map[string]any
	if json.Unmarshal([]byte(strings.TrimSpace(s)), &obj) == nil {
		return obj
	}
	return nil
}

func (c *Collector) collectCodex() engineResult {
	c.maybeRefreshCodexQuota()
	res := engineResult{tokens: map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0}}
	titleMap := map[string]string{}
	idxPath := filepath.Join(c.home, ".codex", "session_index.jsonl")
	for _, row := range parseJSONLines(readTail(idxPath, 256*1024)) {
		if id, name := strVal(row["id"]), strVal(row["thread_name"]); id != "" && name != "" {
			titleMap[id] = name
		}
	}

	dir := filepath.Join(c.home, ".codex", "sessions")
	nowMs := time.Now().UnixMilli()
	var rlTs int64
	seenThread := map[string]bool{}
	activeChildParents := map[string]int64{}

	for _, f := range c.findRecentFiles(dir, ".jsonl", 4, 32, nil) {
		entries := parseJSONLines(readTail(f.path, 340*1024))
		if len(entries) == 0 {
			continue
		}
		isSubagent := false
		parentThreadId := ""
		project := ""
		if meta := readFirstJSONLine(f.path); strVal(meta["type"]) == "session_meta" {
			if mp, ok := meta["payload"].(map[string]any); ok {
				if cwd := strVal(mp["cwd"]); cwd != "" {
					project = projectFromPath(cwd)
				}
				if pt := strVal(mp["parent_thread_id"]); pt != "" {
					isSubagent = true
					parentThreadId = pt
				}
				if mid, sid := strVal(mp["id"]), strVal(mp["session_id"]); mid != "" && sid != "" && mid != sid {
					isSubagent = true
				}
				if strings.Contains(strings.ToLower(strVal(mp["source"])), "subagent") {
					isSubagent = true
				}
				if sm, ok := mp["source"].(map[string]any); ok && sm["subagent"] != nil {
					isSubagent = true
					if sub, ok := sm["subagent"].(map[string]any); ok {
						if ts, ok := sub["thread_spawn"].(map[string]any); ok {
							if pt := strVal(ts["parent_thread_id"]); pt != "" {
								parentThreadId = pt
							}
						}
					}
				}
			}
		}

		base := strings.TrimSuffix(filepath.Base(f.path), ".jsonl")
		if strings.Contains(base, "_") {
			isSubagent = true
			if parentThreadId == "" {
				prefix := strings.SplitN(base, "_", 2)[0]
				if m := reUuid.FindStringSubmatch(prefix); len(m) > 1 {
					parentThreadId = m[1]
				}
			}
		}
		threadId := base
		if m := reUuid.FindStringSubmatch(base); len(m) > 1 {
			threadId = m[1]
		}
		model := "Codex"
		var lastMs int64 = 0
		var turnStartedAt int64 = 0
		codexSid := "codex-" + threadId
		lastAction := "运行中"
		sessTok := 0
		pendingWait := false
		taskDone := false
		turnOpen := false

		for _, e := range entries {
			ts := parseTsMs(e["timestamp"], f.mtimeMs)
			tp := strVal(e["type"])
			p, _ := e["payload"].(map[string]any)
			isMetaOnly := tp == "session_meta" || tp == "turn_context" || tp == "world_state" || (tp == "event_msg" && p != nil && strVal(p["type"]) == "thread_settings_applied")
			if !isMetaOnly && ts > lastMs {
				lastMs = ts
			}
			if p == nil {
				continue
			}
			switch tp {
			case "token_usage_record":
				if tid := strVal(p["thread_id"]); tid != "" {
					threadId = tid
				}
				if m := strVal(p["model"]); m != "" {
					model = m
				}
				if u, ok := p["usage"].(map[string]any); ok {
					inp := intVal(u["input_tokens"])
					cache := intVal(u["cached_input_tokens"])
					out := intVal(u["output_tokens"])
					nonCached := max(0, inp-cache)
					if isToday(ts) {
						res.tokens["input"] += nonCached
						res.tokens["cache"] += cache
						res.tokens["output"] += out
						res.tokens["total"] += nonCached + out
					}
					if nowMs-ts < 60_000 {
						res.recent = append(res.recent, nonCached+out)
					}
				}
				if ttu, ok := p["thread_token_usage"].(map[string]any); ok {
					sessTok = intVal(ttu["total_tokens"])
				}
			case "event_msg":
				pt := strVal(p["type"])
				if pt == "token_count" {
					if rls, ok := p["rate_limits"].(map[string]any); ok {
						if pri, ok := rls["primary"].(map[string]any); ok && ts >= rlTs {
							rlTs = ts
							rl := map[string]any{
								"usedPercent":   pri["used_percent"],
								"windowMinutes": intVal(pri["window_minutes"]),
							}
							if ra, ok := pri["resets_at"].(float64); ok {
								rl["resetsAt"] = int64(ra * 1000)
							}
							res.rateLimit = rl
						}
					}
				} else if pt == "task_started" || pt == "item_completed" {
					if pt == "task_started" {
						pendingWait = false
						turnStartedAt = ts
					}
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
				}
			case "world_state":
				if st, ok := p["state"].(map[string]any); ok {
					if cs, ok := st["command_sessions"].(map[string]any); ok {
						if sessMap, ok := cs["sessions"].(map[string]any); ok {
							for _, v := range sessMap {
								if d, ok := v.(map[string]any); ok && strings.EqualFold(strVal(d["status"]), "running") {
									taskDone = false
									turnOpen = true
									break
								}
							}
						}
					}
				}
			case "response_item":
				if isSubagent {
					continue
				}
				pt := strVal(p["type"])
				if pt == "custom_tool_call" || pt == "function_call" {
					nm := strVal(p["name"])
					lowerNm := strings.ToLower(nm)
					taskDone = false
					turnOpen = true
					if strings.Contains(lowerNm, "user_input") || strings.Contains(lowerNm, "ask_user") {
						pendingWait = true
						lastAction = "⚠️ 等待你选择/确认"
						res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "warn", "text": lastAction})
					} else if lowerNm == "sleep" || lowerNm == "wait" {
						// keep pendingWait intact while Codex sleeps
					} else {
						pendingWait = false
						inp := p["input"]
						if inp == nil {
							inp = p["arguments"]
						}
						lastAction = formatTool(nm, inp)
						res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "tool", "text": lastAction})
					}
				} else if pt == "custom_tool_call_output" || pt == "function_call_output" || pt == "reasoning" {
					taskDone = false
					turnOpen = true
				} else if pt == "message" {
					role := strVal(p["role"])
					if role == "user" {
						pendingWait = false
						taskDone = false
						turnOpen = true
					} else if role == "assistant" {
						if arr, ok := p["content"].([]any); ok {
							var sb strings.Builder
							for _, item := range arr {
								if m, ok := item.(map[string]any); ok {
									sb.WriteString(strVal(m["text"]))
									sb.WriteByte(' ')
								}
							}
							if ct := cleanText(sb.String(), 160); ct != "" {
								if !pendingWait {
									lastAction = ct
								}
								res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "codex", "sessionId": codexSid, "kind": "reply", "text": ct})
							}
						}
					}
				}
			}
		}

		if lastMs == 0 {
			lastMs = f.mtimeMs
		}
		codexExplicit := ""
		if pendingWait {
			codexExplicit = "waiting"
		} else if taskDone {
			codexExplicit = "done"
		} else if turnOpen {
			codexExplicit = "working"
		}

		if isSubagent {
			if parentThreadId != "" {
				subSt := inferStatus(lastMs, codexExplicit)
				if subSt == "working" || subSt == "waiting" {
					if lastMs > activeChildParents[parentThreadId] {
						activeChildParents[parentThreadId] = lastMs
					}
				}
			}
			continue
		}
		if seenThread[threadId] {
			continue
		}
		title := titleMap[threadId]
		if title == "" {
			continue
		}
		seenThread[threadId] = true

		if turnStartedAt == 0 {
			turnStartedAt = lastMs
		}
		res.sessions = append(res.sessions, map[string]any{
			"id": codexSid, "engine": "codex", "engineLabel": "Codex",
			"title": cleanText(title, 36), "project": project, "model": model, "status": inferStatus(lastMs, codexExplicit),
			"lastActivityAt": lastMs, "turnStartedAt": turnStartedAt, "tokens": sessTok, "lastAction": lastAction,
		})
	}
	if len(activeChildParents) > 0 {
		for _, s := range res.sessions {
			sid := strVal(s["id"])
			if strings.HasPrefix(sid, "codex-") {
				tid := strings.TrimPrefix(sid, "codex-")
				if childMs, ok := activeChildParents[tid]; ok {
					if strVal(s["status"]) != "waiting" {
						s["status"] = "working"
					}
					if curMs, ok := s["lastActivityAt"].(int64); ok && childMs > curMs {
						s["lastActivityAt"] = childMs
					}
				}
			}
		}
	}
	c.quotaMu.RLock()
	liveRL := c.liveCodexQuota
	c.quotaMu.RUnlock()
	if liveRL != nil {
		res.rateLimit = liveRL
	}
	if res.rateLimit != nil {
		if ra, ok := res.rateLimit["resetsAt"].(int64); ok && ra > 0 && ra < nowMs {
			res.rateLimit["usedPercent"] = 0.0
			res.rateLimit["resetExpired"] = true
		}
	}
	todayCutoff := startOfTodayMs()
	res.tokens = map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0, "cycleTotal": 0}
	for _, f := range c.findRecentFiles(dir, ".jsonl", 4, 64, nil) {
		if f.mtimeMs >= todayCutoff {
			led := c.scanIncrementalTokens(f.path, "codex", f.size, f.mtimeMs)
			res.tokens["input"] += led.todayIn
			res.tokens["cache"] += led.todayCache
			res.tokens["output"] += led.todayOut
			res.tokens["total"] += led.todayIn + led.todayOut
			res.tokens["cycleTotal"] += led.cycleTotal
		}
	}
	return res
}

func (c *Collector) collectClaude() engineResult {
	c.maybeRefreshClaudeQuota()
	hookEvents := c.readClaudeHookEvents()
	res := engineResult{tokens: map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0}}
	dir := filepath.Join(c.home, ".claude", "projects")
	nowMs := time.Now().UnixMilli()

	for _, f := range c.findRecentFiles(dir, ".jsonl", 3, 12, nil) {
		entries := parseJSONLines(readTail(f.path, 240*1024))
		if len(entries) == 0 {
			continue
		}
		id := strings.TrimSuffix(filepath.Base(f.path), ".jsonl")
		claudeSid := "claude-" + id
		project := ""
		turnStartedAt := f.mtimeMs
		title := "Claude " + id[:min(6, len(id))]
		model := "Claude"
		lastMs := f.mtimeMs
		lastAction := "就绪"
		sessTok := 0
		pendingWait := false
		pendingTool := false
		pendingSubagent := false
		claudeDone := false

		for _, e := range entries {
			ts := parseTsMs(e["timestamp"], f.mtimeMs)
			if ts > lastMs {
				lastMs = ts
			}
			if project == "" {
				if cwd := strVal(e["cwd"]); cwd != "" {
					project = projectFromPath(cwd)
				}
			}
			tp := strVal(e["type"])
			if tp == "user" {
				pendingWait = false
				pendingTool = false
				pendingSubagent = false
				claudeDone = false
				turnStartedAt = ts
				if msg, ok := e["message"].(map[string]any); ok {
					var raw string
					if s, ok := msg["content"].(string); ok {
						raw = s
					} else if arr, ok := msg["content"].([]any); ok {
						var sb strings.Builder
						for _, it := range arr {
							if m, ok := it.(map[string]any); ok {
								sb.WriteString(strVal(m["text"]) + " ")
							}
						}
						raw = sb.String()
					}
					if ct := cleanText(raw, 36); ct != "" {
						title = ct
					}
				}
			} else if tp == "last-prompt" {
				pendingWait = false
				pendingTool = false
				pendingSubagent = false
				claudeDone = true
				if ct := cleanText(strVal(e["lastPrompt"]), 36); ct != "" {
					title = ct
				}
			} else if tp == "assistant" {
				if m, ok := e["message"].(map[string]any); ok {
					if mod := strVal(m["model"]); mod != "" && mod != "<synthetic>" {
						model = mod
					}
					if u, ok := m["usage"].(map[string]any); ok {
						inp := intVal(u["input_tokens"])
						cache := intVal(u["cache_read_input_tokens"])
						out := intVal(u["output_tokens"])
						sessTok += inp + out
						if isToday(ts) {
							res.tokens["input"] += inp
							res.tokens["cache"] += cache
							res.tokens["output"] += out
							res.tokens["total"] += inp + out
						}
						if isThisWeek(ts) {
							res.tokens["cycleTotal"] += inp + out
						}
						if nowMs-ts < 60_000 {
							res.recent = append(res.recent, inp+out)
						}
					}
					blocks, _ := m["content"].([]any)
					hasTool, hasAsk, hasSub := false, false, false
					for _, bi := range blocks {
						b, _ := bi.(map[string]any)
						bt := strVal(b["type"])
						if bt == "tool_use" {
							hasTool = true
							nm := strings.ToLower(strVal(b["name"]))
							if strings.Contains(nm, "ask") || strings.Contains(nm, "question") {
								hasAsk = true
							}
							if nm == "task" || nm == "agent" || strings.Contains(nm, "subagent") {
								hasSub = true
							}
							lastAction = formatTool(strVal(b["name"]), b["input"])
							res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "claude", "sessionId": claudeSid, "kind": "tool", "text": lastAction})
						} else if bt == "text" {
							if ct := cleanText(strVal(b["text"]), 160); ct != "" {
								lastAction = ct
								res.feed = append(res.feed, map[string]any{"ts": ts, "engine": "claude", "sessionId": claudeSid, "kind": "reply", "text": ct})
							}
						}
					}
					if hasAsk {
						pendingWait, pendingTool, pendingSubagent, claudeDone = true, true, false, false
						lastAction = "⚠️ 等待你的回答"
					} else if hasSub {
						pendingWait, pendingTool, pendingSubagent, claudeDone = false, true, true, false
					} else if hasTool {
						pendingWait, pendingTool, pendingSubagent, claudeDone = false, true, false, false
					} else if strVal(m["stop_reason"]) == "end_turn" || len(blocks) > 0 {
						pendingWait, pendingTool, pendingSubagent, claudeDone = false, false, false, true
					}
				}
			}
		}

		claudeExplicit := ""
		if pendingWait {
			claudeExplicit = "waiting"
		} else if pendingSubagent {
			claudeExplicit = "working"
		} else if pendingTool && (nowMs-lastMs) > 10_000 && (nowMs-lastMs) < 300_000 {
			claudeExplicit = "waiting"
			lastAction = "⚠️ 等待你批准工具执行"
		} else if claudeDone {
			claudeExplicit = "done"
		} else {
			claudeExplicit = "working"
		}
		if hookEvents != nil {
			if h, ok := hookEvents[id]; ok {
				hTs := parseTsMs(h["ts"], 0)
				if hTs >= lastMs-2000 && (nowMs-hTs) < 600_000 {
					ev := strings.ToLower(strVal(h["event"]))
					if hTs > lastMs {
						lastMs = hTs
					}
					switch ev {
					case "waiting":
						claudeExplicit = "waiting"
						if tool := strVal(h["tool"]); tool != "" {
							lastAction = "⚠️ 等待你批准工具: " + tool
						} else {
							lastAction = "⚠️ 等待你批准工具执行"
						}
					case "done":
						claudeExplicit = "done"
					case "working":
						claudeExplicit = "working"
					}
				}
			}
		}

		res.sessions = append(res.sessions, map[string]any{
			"id": claudeSid, "engine": "claude", "engineLabel": "Claude",
			"title": title, "project": project, "model": model, "status": inferStatus(lastMs, claudeExplicit),
			"lastActivityAt": lastMs, "turnStartedAt": turnStartedAt, "tokens": sessTok, "lastAction": lastAction,
		})
	}
	weekCutoff := startOfWeekMs()
	res.tokens = map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0, "cycleTotal": 0}
	for _, f := range c.findRecentFiles(dir, ".jsonl", 3, 48, nil) {
		if f.mtimeMs >= weekCutoff {
			led := c.scanIncrementalTokens(f.path, "claude", f.size, f.mtimeMs)
			res.tokens["input"] += led.todayIn
			res.tokens["cache"] += led.todayCache
			res.tokens["output"] += led.todayOut
			res.tokens["total"] += led.todayIn + led.todayOut
			res.tokens["cycleTotal"] += led.cycleTotal
		}
	}
	return res
}

func (c *Collector) collectGrok() engineResult {
	res := engineResult{tokens: map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0}}
	dir := filepath.Join(c.home, ".grok", "agent-host-daemon", "projects")
	nowMs := time.Now().UnixMilli()
	skipGrokDirs := map[string]bool{"subagents": true, "assets": true, "terminals": true}
	files := c.findRecentFiles(dir, ".jsonl", 4, 12, skipGrokDirs)

	for _, f := range files {
		entries := parseJSONLines(readTail(f.path, 240*1024))
		if len(entries) == 0 {
			continue
		}
		id := strings.TrimSuffix(filepath.Base(f.path), ".jsonl")
		grokSid := "grok-" + id
		grokProj := projectFromPath(strings.ReplaceAll(filepath.Base(filepath.Dir(filepath.Dir(filepath.Dir(f.path)))), "-", "/"))
		title := "Grok " + id[:min(6, len(id))]
		lastMs := f.mtimeMs
		lastAction := "就绪"
		sessTok := 0

		for _, e := range entries {
			role := strVal(e["role"])
			msg, _ := e["message"].(map[string]any)
			blocks, _ := msg["content"].([]any)
			if role == "user" {
				var sb strings.Builder
				for _, bi := range blocks {
					if b, ok := bi.(map[string]any); ok {
						sb.WriteString(strVal(b["text"]) + " ")
					}
				}
				txt := sb.String()
				if ct := cleanText(txt, 38); ct != "" {
					title = ct
				}
				est := len(txt) / 3
				sessTok += est
				if isToday(lastMs) {
					res.tokens["input"] += est
					res.tokens["total"] += est
				}
				if isThisMonth(lastMs) {
					res.tokens["cycleTotal"] += est
				}
			} else if role == "assistant" {
				for _, bi := range blocks {
					b, _ := bi.(map[string]any)
					bt := strVal(b["type"])
					if bt == "tool_use" {
						lastAction = formatTool(strVal(b["name"]), b["input"])
						res.feed = append(res.feed, map[string]any{"ts": lastMs, "engine": "grok", "sessionId": grokSid, "kind": "tool", "text": lastAction})
					} else if bt == "text" {
						txt := strVal(b["text"])
						if ct := cleanText(txt, 160); ct != "" {
							lastAction = ct
							res.feed = append(res.feed, map[string]any{"ts": lastMs, "engine": "grok", "sessionId": grokSid, "kind": "reply", "text": ct})
						}
						est := len(txt) / 3
						sessTok += est
						if isToday(lastMs) {
							res.tokens["output"] += est
							res.tokens["total"] += est
						}
						if isThisMonth(lastMs) {
							res.tokens["cycleTotal"] += est
						}
						if nowMs-lastMs < 60_000 {
							res.recent = append(res.recent, est)
						}
					}
				}
			}
		}

		grokExplicit := ""
		last := entries[len(entries)-1]
		lastRole := strVal(last["role"])
		if lastRole == "user" {
			grokExplicit = "working"
		} else if lastRole == "assistant" {
			msg, _ := last["message"].(map[string]any)
			blocks, _ := msg["content"].([]any)
			hasTool, hasText, hasAsk := false, false, false
			for _, bi := range blocks {
				if b, ok := bi.(map[string]any); ok {
					bt := strVal(b["type"])
					if bt == "tool_use" {
						hasTool = true
						nm := strings.ToLower(strVal(b["name"]))
						if strings.Contains(nm, "ask") || strings.Contains(nm, "question") || strings.Contains(nm, "user_input") {
							hasAsk = true
						}
					} else if bt == "text" && strings.TrimSpace(strVal(b["text"])) != "" {
						hasText = true
					}
				}
			}
			if hasAsk {
				grokExplicit = "waiting"
				lastAction = "⚠️ 等待你的确认或回答"
			} else if hasTool {
				grokExplicit = "working"
			} else if hasText {
				grokExplicit = "done"
			}
		}

		res.sessions = append(res.sessions, map[string]any{
			"id": grokSid, "engine": "grok", "engineLabel": "Grok Build",
			"title": title, "project": grokProj, "model": "Grok", "status": inferStatus(lastMs, grokExplicit),
			"lastActivityAt": lastMs, "turnStartedAt": lastMs, "tokens": sessTok, "lastAction": lastAction,
		})
	}
	monthCutoff := startOfMonthMs()
	res.tokens = map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0, "cycleTotal": 0}
	for _, f := range files {
		if f.mtimeMs >= monthCutoff {
			led := c.scanIncrementalTokens(f.path, "grok", f.size, f.mtimeMs)
			res.tokens["input"] += led.todayIn
			res.tokens["output"] += led.todayOut
			res.tokens["total"] += led.todayIn + led.todayOut
			res.tokens["cycleTotal"] += led.cycleTotal
		}
	}
	return res
}

func (c *Collector) collectDeepSeek() engineResult {
	res := engineResult{tokens: map[string]int{"input": 0, "cache": 0, "output": 0, "total": 0}}
	dir := filepath.Join(c.home, ".dsh", "storages", "session_projcache", "sessions")
	nowMs := time.Now().UnixMilli()

	for _, f := range c.findRecentFiles(dir, ".json", 1, 16, nil) {
		raw, err := os.ReadFile(f.path)
		if err != nil {
			continue
		}
		var root map[string]any
		if json.Unmarshal(raw, &root) != nil {
			continue
		}
		rec, _ := root["record"].(map[string]any)
		rows, _ := rec["rows"].(map[string]any)
		if rows == nil {
			continue
		}
		getRowVal := func(k string) any {
			if r, ok := rows[k].(map[string]any); ok {
				return r["val"]
			}
			return nil
		}
		if meta, ok := getRowVal("sessionListMetadata").(map[string]any); ok {
			if b, ok := meta["blank"].(bool); ok && b {
				continue
			}
		}
		if sub, ok := getRowVal("subagent").(map[string]any); ok && len(sub) > 0 {
			continue
		}

		id := strings.TrimSuffix(filepath.Base(f.path), ".json")
		title := cleanText(strVal(getRowVal("title")), 36)
		if title == "" {
			title = "DeepSeek " + id[:min(6, len(id))]
		}
		model := "DeepSeek"
		if ms, ok := getRowVal("modelSelection").(map[string]any); ok {
			if lu, ok := ms["lastUsed"].(map[string]any); ok {
				if m := strVal(lu["model"]); m != "" {
					model = m
				}
			}
		}

		lastMs := f.mtimeMs
		sessTok := 0
		if tu, ok := getRowVal("tokenUsage").(map[string]any); ok {
			if totals, ok := tu["totals"].(map[string]any); ok {
				inp := intVal(totals["uncachedInputTokens"])
				out := intVal(totals["outputTokens"])
				cache := intVal(totals["cacheReadTokens"])
				sessTok = inp + out
				if isToday(lastMs) {
					res.tokens["input"] += inp
					res.tokens["output"] += out
					res.tokens["cache"] += cache
					res.tokens["total"] += inp + out
				}
				if isThisWeek(lastMs) {
					res.tokens["cycleTotal"] += inp + out
				}
			}
			if nowMs-lastMs < 60_000 {
				if last, ok := tu["last"].(map[string]any); ok {
					if b, ok := last["buckets"].(map[string]any); ok {
						res.recent = append(res.recent, intVal(b["uncachedInputTokens"])+intVal(b["outputTokens"]))
					}
				}
			}
		}

		tb, _ := getRowVal("turnBoundary").(map[string]any)
		stats, _ := getRowVal("sessionStats").(map[string]any)
		hasActiveQ := false
		if uq, ok := getRowVal("userQuestions").(map[string]any); ok {
			if qs, ok := uq["questions"].(map[string]any); ok {
				if act, ok := qs["active"].([]any); ok && len(act) > 0 {
					hasActiveQ = true
				}
			}
		}
		turnOpen := (tb != nil && tb["openTurnStartSeq"] != nil) || (stats != nil && stats["openStep"] != nil)
		explicit := "done"
		if hasActiveQ {
			explicit = "waiting"
		} else if turnOpen {
			explicit = "working"
		}
		turns := intVal(stats["turns"])
		steps := intVal(stats["steps"])
		lastAction := fmt.Sprintf("已完成 · 共 %d 轮 / %d 步", turns, steps)
		if hasActiveQ {
			lastAction = "⚠️ 等待你的确认/回答"
		} else if turnOpen {
			lastAction = fmt.Sprintf("执行中 · 第 %d 轮", max(1, turns))
		}

		dshSid := "dsh-" + id
		dshKind := "reply"
		if hasActiveQ {
			dshKind = "warn"
		}
		res.feed = append(res.feed, map[string]any{"ts": lastMs, "engine": "deepseek", "sessionId": dshSid, "kind": dshKind, "text": title + " · " + lastAction})
		res.sessions = append(res.sessions, map[string]any{
			"id": dshSid, "engine": "deepseek", "engineLabel": "DeepSeek",
			"title": title, "project": "", "model": model, "status": inferStatus(lastMs, explicit),
			"lastActivityAt": lastMs, "turnStartedAt": lastMs, "tokens": sessTok, "lastAction": lastAction,
		})
	}
	return res
}

func (c *Collector) buildSnapshot() []byte {
	agy := c.collectAntigravity()
	cdx := c.collectCodex()
	cld := c.collectClaude()
	grk := c.collectGrok()
	dsh := c.collectDeepSeek()

	allSess := append(append(append(append(agy.sessions, cdx.sessions...), cld.sessions...), grk.sessions...), dsh.sessions...)
	sort.Slice(allSess, func(i, j int) bool {
		return allSess[i]["lastActivityAt"].(int64) > allSess[j]["lastActivityAt"].(int64)
	})
	if len(allSess) > 24 {
		allSess = allSess[:24]
	}

	var alerts []map[string]any
	nowMs := time.Now().UnixMilli()
	for _, s := range allSess {
		id := strVal(s["id"])
		st := strVal(s["status"])
		actMs, _ := s["lastActivityAt"].(int64)
		if prev, ok := c.prevStatus[id]; ok && prev != st {
			cooledDown := (nowMs - c.lastAlertTime[id]) > 180_000
			if prev == "working" && st == "done" && cooledDown && actMs > c.lastAlertedActivity[id] {
				c.lastAlertTime[id] = nowMs
				c.lastAlertedActivity[id] = actMs
				alerts = append(alerts, map[string]any{"id": fmt.Sprintf("%s-%d", id, nowMs), "type": "done", "engine": s["engine"], "title": s["title"], "ts": nowMs})
			} else if st == "waiting" && cooledDown {
				c.lastAlertTime[id] = nowMs
				alerts = append(alerts, map[string]any{"id": fmt.Sprintf("%s-%d", id, nowMs), "type": "waiting", "engine": s["engine"], "title": s["title"], "ts": nowMs})
			}
		}
		c.prevStatus[id] = st
	}

	allFeed := append(append(append(append(agy.feed, cdx.feed...), cld.feed...), grk.feed...), dsh.feed...)
	sort.Slice(allFeed, func(i, j int) bool {
		return allFeed[i]["ts"].(int64) > allFeed[j]["ts"].(int64)
	})
	if len(allFeed) > 80 {
		allFeed = allFeed[:80]
	}

	totalToday := agy.tokens["total"] + cdx.tokens["total"] + cld.tokens["total"] + grk.tokens["total"] + dsh.tokens["total"]
	totalCycle := agy.tokens["cycleTotal"] + cdx.tokens["cycleTotal"] + cld.tokens["cycleTotal"] + grk.tokens["cycleTotal"] + dsh.tokens["cycleTotal"]
	cacheToday := agy.tokens["cache"] + cdx.tokens["cache"] + cld.tokens["cache"] + dsh.tokens["cache"]
	burn := 0
	for _, v := range append(append(append(append(agy.recent, cdx.recent...), cld.recent...), grk.recent...), dsh.recent...) {
		burn += v
	}

	bucket := time.Now().Unix() / 15
	if bucket != c.lastBucket {
		c.burnHist = append(c.burnHist[1:], burn)
		c.lastBucket = bucket
	} else {
		c.burnHist[len(c.burnHist)-1] = burn
	}

	wCount, waitCount, dCount := 0, 0, 0
	for _, s := range allSess {
		switch strVal(s["status"]) {
		case "working":
			wCount++
		case "waiting":
			waitCount++
		case "done":
			dCount++
		}
	}
	gState := "idle"
	if waitCount > 0 {
		gState = "waiting"
	} else if wCount > 0 {
		gState = "working"
	} else if dCount > 0 {
		gState = "done"
	}

	cpuPct, memPct := getWinSystemMetrics()
	summary := map[string]any{
		"totalTokensToday": totalToday,
		"totalCycleTokens": totalCycle,
		"totalCacheToday":  cacheToday,
		"burnRatePerMin":   burn,
		"burnHistory":      c.burnHist,
		"weekResetAt":      nextWeekResetMs(),
		"monthResetAt":     nextMonthResetMs(),
		"engines": map[string]any{
			"antigravity": agy.tokens,
			"codex":       cdx.tokens,
			"claude":      cld.tokens,
			"grok":        grk.tokens,
			"deepseek":    dsh.tokens,
		},
	}
	if cdx.rateLimit != nil {
		summary["codexRateLimit"] = cdx.rateLimit
	}
	c.quotaMu.RLock()
	crl := c.liveClaudeQuota
	arl := c.liveAgyQuota
	c.quotaMu.RUnlock()
	if crl != nil {
		if ra, ok := crl["resetsAt"].(int64); ok && ra > 0 && ra < nowMs {
			crl["usedPercent"] = 0.0
			crl["resetExpired"] = true
		}
		summary["claudeRateLimit"] = crl
	}
	if arl != nil {
		if ra, ok := arl["resetsAt"].(int64); ok && ra > 0 && ra < nowMs {
			arl["usedPercent"] = 0.0
			arl["resetExpired"] = true
		}
		summary["agyRateLimit"] = arl
	}

	root := map[string]any{
		"ts":          nowMs,
		"globalState": gState,
		"counts":      map[string]any{"working": wCount, "waiting": waitCount, "done": dCount, "total": len(allSess)},
		"summary":     summary,
		"system":      map[string]any{"cpuPct": cpuPct, "memPct": memPct},
		"sessions":    allSess,
		"feed":        allFeed,
		"alerts":      alerts,
	}
	b, _ := json.Marshal(root)
	return b
}

func main() {
	addr := fmt.Sprintf("127.0.0.1:%d", defaultPort)
	url := fmt.Sprintf("http://%s/", addr)

	// Single-instance check: if already running, just open the frameless window and exit
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		launchFramelessWindow(url)
		return
	}

	collector := newCollector()
	var mu sync.RWMutex
	latest := collector.buildSnapshot()
	clients := map[chan []byte]struct{}{}

	go func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		for range ticker.C {
			snap := collector.buildSnapshot()
			mu.Lock()
			latest = snap
			for ch := range clients {
				select {
				case ch <- snap:
				default:
				}
			}
			mu.Unlock()
		}
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write(embeddedHTML)
	})
	mux.HandleFunc("/api/snapshot", func(w http.ResponseWriter, r *http.Request) {
		mu.RLock()
		b := latest
		mu.RUnlock()
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_, _ = w.Write(b)
	})
	mux.HandleFunc("/api/stream", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("Connection", "keep-alive")
		flusher, ok := w.(http.Flusher)
		if !ok {
			return
		}
		ch := make(chan []byte, 4)
		mu.Lock()
		initData := latest
		clients[ch] = struct{}{}
		mu.Unlock()
		defer func() {
			mu.Lock()
			delete(clients, ch)
			mu.Unlock()
		}()

		_, _ = fmt.Fprintf(w, "data: %s\n\n", initData)
		flusher.Flush()

		for {
			select {
			case <-r.Context().Done():
				return
			case msg := <-ch:
				_, _ = fmt.Fprintf(w, "data: %s\n\n", msg)
				flusher.Flush()
			}
		}
	})
	mux.HandleFunc("/api/settings", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			var body struct {
				AutoStart  *bool `json:"autoStart"`
				ClaudeHook *bool `json:"claudeHook"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body.AutoStart != nil {
				setWinAutoStart(*body.AutoStart)
			}
			if body.ClaudeHook != nil {
				setWinClaudeHook(collector.home, *body.ClaudeHook)
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"autoStart":  isWinAutoStartEnabled(),
			"claudeHook": isWinClaudeHookEnabled(collector.home),
		})
	})
	mux.HandleFunc("/api/focus", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Engine string `json:"engine"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body.Engine != "" {
			focusWinEngine(body.Engine)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	mux.HandleFunc("/api/quit", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
		go func() {
			time.Sleep(150 * time.Millisecond)
			os.Exit(0)
		}()
	})

	go func() {
		time.Sleep(250 * time.Millisecond)
		launchFramelessWindow(url)
	}()

	_ = http.Serve(ln, mux)
}
