import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_DIR = path.join(__dirname, 'public');
const PORT = Number(process.env.PORT || 4747);
const HOME = os.homedir();

// Read only the last N bytes of a file so huge rollout JSONLs stay sub-millisecond
function readTailText(filePath, maxBytes = 256 * 1024) {
  let fd;
  try {
    const stat = fs.statSync(filePath);
    const size = stat.size;
    if (size === 0) return '';
    const start = Math.max(0, size - maxBytes);
    const len = size - start;
    const buf = Buffer.alloc(len);
    fd = fs.openSync(filePath, 'r');
    fs.readSync(fd, buf, 0, len, start);
    let text = buf.toString('utf8');
    if (start > 0) {
      const firstNl = text.indexOf('\n');
      if (firstNl !== -1) text = text.slice(firstNl + 1);
    }
    return text;
  } catch {
    return '';
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

function safeJsonLines(text) {
  const out = [];
  for (const line of text.split('\n')) {
    const trimmed = line.trim();
    if (!trimmed || !trimmed.startsWith('{')) continue;
    try {
      out.push(JSON.parse(trimmed));
    } catch {}
  }
  return out;
}

function cleanText(raw, maxLen = 110) {
  if (!raw || typeof raw !== 'string') return '';
  let s = raw
    .replace(/<USER_REQUEST>/gi, '')
    .replace(/<\/USER_REQUEST>/gi, '')
    .replace(/<user_query>/gi, '')
    .replace(/<\/user_query>/gi, '')
    .replace(/<timestamp>[\s\S]*?<\/timestamp>/gi, '')
    .replace(/<ADDITIONAL_METADATA>[\s\S]*?<\/ADDITIONAL_METADATA>/gi, '')
    .replace(/<SYSTEM_MESSAGE>[\s\S]*?<\/SYSTEM_MESSAGE>/gi, '')
    .replace(/<[^>]+>/g, ' ')
    .replace(/\*\*/g, '')
    .replace(/`+/g, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (s.length > maxLen) s = s.slice(0, maxLen - 1) + '…';
  return s;
}

function formatToolAction(name, inputRaw) {
  const n = String(name || 'tool').toLowerCase();
  const s = typeof inputRaw === 'string' ? inputRaw : JSON.stringify(inputRaw || '');
  if (n === 'wait') return '等待终端输出…';
  if (n === 'exec' || n === 'run_command' || n === 'bash') {
    const cleaned = cleanText(s.replace(/^\/\/\s*@exec:.*?}\s*/i, ''), 72);
    return `执行 ${cleaned || '命令'}`;
  }
  const cleaned = cleanText(s, 72);
  return `${name}${cleaned ? ' · ' + cleaned : ''}`;
}

function isToday(tsMs) {
  if (!tsMs) return false;
  const d = new Date(tsMs);
  const now = new Date();
  return (
    d.getFullYear() === now.getFullYear() &&
    d.getMonth() === now.getMonth() &&
    d.getDate() === now.getDate()
  );
}

function parseTs(val, fallback = 0) {
  if (!val) return fallback;
  const n = typeof val === 'number' ? val : Date.parse(val);
  return Number.isFinite(n) ? n : fallback;
}

function inferStatus(lastActivityMs, explicitState = null) {
  const ageSec = (Date.now() - lastActivityMs) / 1000;
  if (explicitState === 'waiting' && ageSec < 600) return 'waiting';
  if (explicitState === 'working' && ageSec < 25) return 'working';
  if (ageSec < 18) return 'working';
  if (ageSec < 120) return 'done';
  return 'idle';
}

// --- 1. Antigravity Collector ---
function collectAntigravity() {
  const brainDir = path.join(HOME, '.gemini', 'antigravity', 'brain');
  const sessions = [];
  const feed = [];
  const tokens = { input: 0, cache: 0, output: 0, total: 0 };
  const recentTokenSamples = [];

  let dirs = [];
  try {
    dirs = fs.readdirSync(brainDir)
      .map((name) => {
        const transcript = path.join(brainDir, name, '.system_generated', 'logs', 'transcript.jsonl');
        try {
          const st = fs.statSync(transcript);
          return { id: name, transcript, mtimeMs: st.mtimeMs };
        } catch {
          return null;
        }
      })
      .filter(Boolean)
      .sort((a, b) => b.mtimeMs - a.mtimeMs)
      .slice(0, 12);
  } catch {
    return { sessions, feed, tokens, recentTokenSamples };
  }

  for (const item of dirs) {
    const entries = safeJsonLines(readTailText(item.transcript, 320 * 1024));
    if (!entries.length) continue;

    let title = `Antigravity ${item.id.slice(0, 6)}`;
    let model = 'Gemini';
    let lastActivityMs = item.mtimeMs;
    let lastAction = '就绪';
    let explicitState = null;
    let sessionTokens = 0;

    for (const e of entries) {
      const ts = parseTs(e.created_at, item.mtimeMs);
      if (ts > lastActivityMs) lastActivityMs = ts;
      if (e.model) model = e.model;

      const inp = Number(e.input_tokens || 0);
      const cache = Number(e.cache_read_tokens || 0);
      const out = Number(e.output_tokens || 0);
      const stepTotal = inp + out;
      if (stepTotal > 0 || cache > 0) {
        sessionTokens += inp + out;
        if (isToday(ts)) {
          tokens.input += inp;
          tokens.cache += cache;
          tokens.output += out;
          tokens.total += inp + out;
        }
        if (Date.now() - ts < 60_000) {
          recentTokenSamples.push(inp + out);
        }
      }

      if (e.type === 'USER_INPUT' && e.content) {
        const c = cleanText(e.content, 36);
        if (c) title = c;
      }

      // Extract clean feed lines
      if (e.type === 'PLANNER_RESPONSE') {
        const resp = cleanText(e.response || e.content || e.thinking || '', 96);
        if (resp) {
          lastAction = resp;
          feed.push({
            ts,
            engine: 'antigravity',
            kind: e.response ? 'reply' : 'think',
            text: resp,
          });
        }
        if (e.status === 'RUNNING') explicitState = 'working';
      } else if (e.type === 'RUN_COMMAND' || e.type === 'COMMAND_STATUS') {
        const txt = cleanText(e.command || e.content || '执行终端命令', 96);
        if (txt) {
          lastAction = `⌘ ${txt}`;
          feed.push({ ts, engine: 'antigravity', kind: 'tool', text: `⌘ ${txt}` });
        }
      } else if (e.type === 'ASK_QUESTION' || String(e.type || '').includes('ASK')) {
        explicitState = 'waiting';
        lastAction = '等待你的选择/确认';
      }
    }

    const lastEntry = entries[entries.length - 1];
    if (lastEntry && lastEntry.status === 'RUNNING') explicitState = 'working';

    sessions.push({
      id: `agy-${item.id}`,
      engine: 'antigravity',
      engineLabel: 'Antigravity',
      title,
      model,
      status: inferStatus(lastActivityMs, explicitState),
      lastActivityAt: lastActivityMs,
      tokens: sessionTokens,
      lastAction,
    });
  }

  return { sessions, feed, tokens, recentTokenSamples };
}

// --- 2. Codex Collector ---
function loadCodexIndex() {
  const indexPath = path.join(HOME, '.codex', 'session_index.jsonl');
  const map = new Map();
  const lines = safeJsonLines(readTailText(indexPath, 256 * 1024));
  for (const row of lines) {
    if (row.id && row.thread_name) {
      map.set(row.id, row.thread_name);
    }
  }
  return map;
}

function findRecentFiles(dir, ext, maxDepth = 4, limit = 6) {
  const found = [];
  function walk(cur, depth) {
    if (depth > maxDepth) return;
    let list;
    try {
      list = fs.readdirSync(cur, { withFileTypes: true });
    } catch {
      return;
    }
    for (const d of list) {
      const full = path.join(cur, d.name);
      if (d.isDirectory()) {
        walk(full, depth + 1);
      } else if (d.isFile() && d.name.endsWith(ext)) {
        try {
          const st = fs.statSync(full);
          found.push({ path: full, mtimeMs: st.mtimeMs });
        } catch {}
      }
    }
  }
  walk(dir, 0);
  found.sort((a, b) => b.mtimeMs - a.mtimeMs);
  return found.slice(0, limit);
}

function collectCodex() {
  const sessionsDir = path.join(HOME, '.codex', 'sessions');
  const sessions = [];
  const feed = [];
  const tokens = { input: 0, cache: 0, output: 0, total: 0 };
  const recentTokenSamples = [];
  let rateLimit = null;

  const titleMap = loadCodexIndex();
  const files = findRecentFiles(sessionsDir, '.jsonl', 4, 12);

  for (const f of files) {
    const entries = safeJsonLines(readTailText(f.path, 380 * 1024));
    if (!entries.length) continue;

    // Extract UUID from filename if possible
    const uuidMatch = path.basename(f.path).match(/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/i);
    let threadId = uuidMatch ? uuidMatch[1] : path.basename(f.path, '.jsonl');
    let model = 'Codex';
    let lastActivityMs = f.mtimeMs;
    let lastAction = '运行中';
    let sessionTokens = 0;

    for (const e of entries) {
      const ts = parseTs(e.timestamp, f.mtimeMs);
      if (ts > lastActivityMs) lastActivityMs = ts;
      const p = e.payload || {};

      if (e.type === 'token_usage_record') {
        if (p.thread_id) threadId = p.thread_id;
        if (p.model) model = p.model;
        const u = p.usage || {};
        const inp = Number(u.input_tokens || 0);
        const cache = Number(u.cached_input_tokens || 0);
        const out = Number(u.output_tokens || 0);
        const nonCachedInp = Math.max(0, inp - cache);
        if (isToday(ts)) {
          tokens.input += nonCachedInp;
          tokens.cache += cache;
          tokens.output += out;
          tokens.total += nonCachedInp + out;
        }
        if (Date.now() - ts < 60_000) {
          recentTokenSamples.push(nonCachedInp + out);
        }
        if (p.thread_token_usage?.total_tokens) {
          sessionTokens = p.thread_token_usage.total_tokens;
        }
      } else if (e.type === 'event_msg' && p.type === 'token_count') {
        if (p.rate_limits?.primary) {
          const rl = p.rate_limits.primary;
          if (!rateLimit || ts > rateLimit.ts) {
            rateLimit = {
              ts,
              usedPercent: Number(rl.used_percent ?? 0),
              windowMinutes: Number(rl.window_minutes ?? 10080),
              resetsAt: rl.resets_at ? Number(rl.resets_at) * 1000 : null,
            };
          }
        }
      } else if (e.type === 'response_item') {
        if (p.type === 'custom_tool_call' || p.type === 'function_call') {
          const name = p.name || 'tool';
          lastAction = formatToolAction(name, p.input ?? p.arguments);
          feed.push({ ts, engine: 'codex', kind: 'tool', text: lastAction });
        } else if (p.type === 'message' && p.role === 'assistant') {
          const contentArr = Array.isArray(p.content) ? p.content : [];
          const textPart = contentArr.map((c) => c.text || '').join(' ');
          const cleaned = cleanText(textPart, 96);
          if (cleaned) {
            lastAction = cleaned;
            feed.push({ ts, engine: 'codex', kind: 'reply', text: cleaned });
          }
        }
      }
    }

    const title = titleMap.get(threadId) || `Codex ${threadId.slice(0, 8)}`;
    sessions.push({
      id: `codex-${threadId}`,
      engine: 'codex',
      engineLabel: 'Codex',
      title: cleanText(title, 36),
      model,
      status: inferStatus(lastActivityMs),
      lastActivityAt: lastActivityMs,
      tokens: sessionTokens,
      lastAction,
    });
  }

  return { sessions, feed, tokens, recentTokenSamples, rateLimit };
}

// --- 3. Claude Code Collector ---
function collectClaude() {
  const projDir = path.join(HOME, '.claude', 'projects');
  const sessions = [];
  const feed = [];
  const tokens = { input: 0, cache: 0, output: 0, total: 0 };
  const recentTokenSamples = [];

  const files = findRecentFiles(projDir, '.jsonl', 3, 12);

  for (const f of files) {
    const entries = safeJsonLines(readTailText(f.path, 256 * 1024));
    if (!entries.length) continue;

    const id = path.basename(f.path, '.jsonl');
    let title = `Claude ${id.slice(0, 6)}`;
    let model = 'Claude';
    let lastActivityMs = f.mtimeMs;
    let lastAction = '就绪';
    let sessionTokens = 0;

    for (const e of entries) {
      const ts = parseTs(e.timestamp, f.mtimeMs);
      if (ts > lastActivityMs) lastActivityMs = ts;

      if (e.type === 'user' && e.message?.content) {
        const raw = typeof e.message.content === 'string'
          ? e.message.content
          : Array.isArray(e.message.content)
            ? e.message.content.map((c) => c.text || '').join(' ')
            : '';
        const cleaned = cleanText(raw, 36);
        if (cleaned) title = cleaned;
      } else if (e.type === 'last-prompt' && e.lastPrompt) {
        const cleaned = cleanText(e.lastPrompt, 36);
        if (cleaned) title = cleaned;
      } else if (e.type === 'assistant' && e.message) {
        const m = e.message;
        if (m.model && m.model !== '<synthetic>') model = m.model;
        if (m.usage) {
          const inp = Number(m.usage.input_tokens || 0);
          const cache = Number(m.usage.cache_read_input_tokens || 0);
          const out = Number(m.usage.output_tokens || 0);
          sessionTokens += inp + out;
          if (isToday(ts)) {
            tokens.input += inp;
            tokens.cache += cache;
            tokens.output += out;
            tokens.total += inp + out;
          }
          if (Date.now() - ts < 60_000) {
            recentTokenSamples.push(inp + out);
          }
        }
        const blocks = Array.isArray(m.content) ? m.content : [];
        for (const b of blocks) {
          if (b.type === 'tool_use') {
            lastAction = `🔧 ${b.name || 'tool'}`;
            feed.push({ ts, engine: 'claude', kind: 'tool', text: lastAction });
          } else if (b.type === 'text' && b.text) {
            const cleaned = cleanText(b.text, 96);
            if (cleaned) {
              lastAction = cleaned;
              feed.push({ ts, engine: 'claude', kind: 'reply', text: cleaned });
            }
          }
        }
      }
    }

    sessions.push({
      id: `claude-${id}`,
      engine: 'claude',
      engineLabel: 'Claude',
      title,
      model,
      status: inferStatus(lastActivityMs),
      lastActivityAt: lastActivityMs,
      tokens: sessionTokens,
      lastAction,
    });
  }

  return { sessions, feed, tokens, recentTokenSamples };
}

// --- 4. Grok Build Collector ---
function collectGrok() {
  const projDir = path.join(HOME, '.grok', 'agent-host-daemon', 'projects');
  const sessions = [];
  const feed = [];
  const tokens = { input: 0, cache: 0, output: 0, total: 0 };
  const recentTokenSamples = [];

  const allFiles = findRecentFiles(projDir, '.jsonl', 4, 20)
    .filter((f) => !f.path.includes('/subagents/'))
    .slice(0, 12);

  for (const f of allFiles) {
    const entries = safeJsonLines(readTailText(f.path, 256 * 1024));
    if (!entries.length) continue;

    const id = path.basename(f.path, '.jsonl');
    let title = `Grok ${id.slice(0, 6)}`;
    let lastActivityMs = f.mtimeMs;
    let lastAction = '就绪';
    let sessionTokens = 0;

    for (const e of entries) {
      const blocks = Array.isArray(e.message?.content) ? e.message.content : [];
      let ts = f.mtimeMs;
      for (const b of blocks) {
        if (b.type === 'text' && typeof b.text === 'string') {
          const tsMatch = b.text.match(/<timestamp>(.*?)<\/timestamp>/i);
          if (tsMatch) {
            const parsed = Date.parse(tsMatch[1].replace(/\s*\(UTC[+-]\d+\)/i, ''));
            if (Number.isFinite(parsed)) ts = parsed;
          }
        }
      }
      if (ts > lastActivityMs) lastActivityMs = ts;

      if (e.role === 'user') {
        const txt = blocks.filter((b) => b.type === 'text').map((b) => b.text || '').join(' ');
        const cleaned = cleanText(txt, 38);
        if (cleaned) title = cleaned;
        const est = Math.ceil(txt.length / 3);
        sessionTokens += est;
        if (isToday(ts)) { tokens.input += est; tokens.total += est; }
      } else if (e.role === 'assistant') {
        for (const b of blocks) {
          if (b.type === 'tool_use') {
            lastAction = formatToolAction(b.name, b.input);
            feed.push({ ts, engine: 'grok', kind: 'tool', text: lastAction });
          } else if (b.type === 'text' && b.text) {
            const cleaned = cleanText(b.text, 96);
            if (cleaned) {
              lastAction = cleaned;
              feed.push({ ts, engine: 'grok', kind: 'reply', text: cleaned });
            }
            const est = Math.ceil(b.text.length / 3);
            sessionTokens += est;
            if (isToday(ts)) { tokens.output += est; tokens.total += est; }
            if (Date.now() - ts < 60_000) recentTokenSamples.push(est);
          }
        }
      }
    }

    sessions.push({
      id: `grok-${id}`,
      engine: 'grok',
      engineLabel: 'Grok Build',
      title,
      model: 'Grok',
      status: inferStatus(lastActivityMs),
      lastActivityAt: lastActivityMs,
      tokens: sessionTokens,
      lastAction,
    });
  }

  return { sessions, feed, tokens, recentTokenSamples };
}

// Track status transitions for completion/waiting chime alerts
const prevStatusMap = new Map();
let pendingAlerts = [];
const burnHistory = new Array(16).fill(0);
let lastBucketMin = Math.floor(Date.now() / 15000);

function buildSnapshot() {
  const agy = collectAntigravity();
  const codex = collectCodex();
  const claude = collectClaude();
  const grok = collectGrok();

  const allSessions = [...agy.sessions, ...codex.sessions, ...claude.sessions, ...grok.sessions]
    .sort((a, b) => b.lastActivityAt - a.lastActivityAt)
    .slice(0, 24);

  // Detect transitions (working -> done, or anything -> waiting)
  const newAlerts = [];
  for (const s of allSessions) {
    const prev = prevStatusMap.get(s.id);
    if (prev && prev !== s.status) {
      if (prev === 'working' && s.status === 'done') {
        newAlerts.push({
          id: `${s.id}-${Date.now()}`,
          type: 'done',
          engine: s.engine,
          title: s.title,
          ts: Date.now(),
        });
      } else if (s.status === 'waiting') {
        newAlerts.push({
          id: `${s.id}-${Date.now()}`,
          type: 'waiting',
          engine: s.engine,
          title: s.title,
          ts: Date.now(),
        });
      }
    }
    prevStatusMap.set(s.id, s.status);
  }
  if (pendingAlerts.length) {
    newAlerts.push(...pendingAlerts);
    pendingAlerts = [];
  }

  const allFeed = [...agy.feed, ...codex.feed, ...claude.feed, ...grok.feed]
    .sort((a, b) => b.ts - a.ts)
    .slice(0, 30);

  const totalTokensToday = agy.tokens.total + codex.tokens.total + claude.tokens.total + grok.tokens.total;
  const totalCacheToday = agy.tokens.cache + codex.tokens.cache + claude.tokens.cache + grok.tokens.cache;
  const burnRate = [
    ...agy.recentTokenSamples,
    ...codex.recentTokenSamples,
    ...claude.recentTokenSamples,
    ...grok.recentTokenSamples,
  ].reduce((a, b) => a + b, 0);

  const curBucket = Math.floor(Date.now() / 15000);
  if (curBucket !== lastBucketMin) {
    burnHistory.push(burnRate);
    if (burnHistory.length > 16) burnHistory.shift();
    lastBucketMin = curBucket;
  } else {
    burnHistory[burnHistory.length - 1] = burnRate;
  }

  const workingCount = allSessions.filter((s) => s.status === 'working').length;
  const waitingCount = allSessions.filter((s) => s.status === 'waiting').length;
  const doneCount = allSessions.filter((s) => s.status === 'done').length;

  let globalState = 'idle';
  if (waitingCount > 0) globalState = 'waiting';
  else if (workingCount > 0) globalState = 'working';
  else if (doneCount > 0) globalState = 'done';

  // Quick system metrics (zero external deps)
  const load1 = os.loadavg()[0] || 0;
  const cpuCount = os.cpus().length || 1;
  const cpuPct = Math.min(100, Math.round((load1 / cpuCount) * 100));
  const memPct = Math.round(((os.totalmem() - os.freemem()) / os.totalmem()) * 100);

  return {
    ts: Date.now(),
    globalState,
    counts: { working: workingCount, waiting: waitingCount, done: doneCount, total: allSessions.length },
    summary: {
      totalTokensToday,
      totalCacheToday,
      burnRatePerMin: burnRate,
      burnHistory: [...burnHistory],
      engines: {
        antigravity: agy.tokens,
        codex: codex.tokens,
        claude: claude.tokens,
        grok: grok.tokens,
      },
      codexRateLimit: codex.rateLimit,
    },
    system: { cpuPct, memPct },
    sessions: allSessions,
    feed: allFeed,
    alerts: newAlerts,
  };
}

// SSE clients
const clients = new Set();
let latestSnapshot = buildSnapshot();

setInterval(() => {
  try {
    latestSnapshot = buildSnapshot();
    const payload = `data: ${JSON.stringify(latestSnapshot)}\n\n`;
    for (const res of clients) {
      try {
        res.write(payload);
      } catch {
        clients.delete(res);
      }
    }
  } catch (err) {
    console.error('Snapshot error:', err.message);
  }
}, 2000);

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.json': 'application/json; charset=utf-8',
};

const LAUNCH_AGENT_PATH = path.join(HOME, 'Library', 'LaunchAgents', 'com.aicockpit.hud.plist');

function isAutoStartEnabled() {
  return fs.existsSync(LAUNCH_AGENT_PATH);
}

function setAutoStart(enabled) {
  const dir = path.dirname(LAUNCH_AGENT_PATH);
  if (enabled) {
    fs.mkdirSync(dir, { recursive: true });
    const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.aicockpit.hud</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/open</string>
    <string>-a</string>
    <string>/Applications/AI Cockpit.app</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
`;
    fs.writeFileSync(LAUNCH_AGENT_PATH, plist, 'utf8');
  } else {
    try { fs.unlinkSync(LAUNCH_AGENT_PATH); } catch {}
  }
  return isAutoStartEnabled();
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${PORT}`);

  if (url.pathname === '/api/settings') {
    if (req.method === 'POST') {
      let body = '';
      req.on('data', (c) => { body += c; });
      req.on('end', () => {
        try {
          const parsed = JSON.parse(body || '{}');
          if (typeof parsed.autoStart === 'boolean') {
            setAutoStart(parsed.autoStart);
          }
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: true, autoStart: isAutoStartEnabled() }));
        } catch (err) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: false, error: err.message }));
        }
      });
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ autoStart: isAutoStartEnabled() }));
    return;
  }

  if (url.pathname === '/api/stream') {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
    });
    res.write(`data: ${JSON.stringify(latestSnapshot)}\n\n`);
    clients.add(res);
    req.on('close', () => clients.delete(res));
    return;
  }

  if (url.pathname === '/api/snapshot') {
    res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(latestSnapshot));
    return;
  }

  if (url.pathname === '/api/test-alert') {
    const type = url.searchParams.get('type') === 'waiting' ? 'waiting' : 'done';
    pendingAlerts.push({
      id: `test-${Date.now()}`,
      type,
      engine: 'antigravity',
      title: type === 'waiting' ? '测试：等待你确认权限' : '测试：任务执行完成',
      ts: Date.now(),
    });
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ ok: true }));
    return;
  }

  // Static files
  let filePath = path.join(PUBLIC_DIR, url.pathname === '/' ? 'index.html' : url.pathname);
  if (!filePath.startsWith(PUBLIC_DIR)) {
    res.writeHead(403);
    res.end('Forbidden');
    return;
  }
  fs.readFile(filePath, (err, data) => {
    if (err) {
      res.writeHead(404);
      res.end('Not found');
      return;
    }
    const ext = path.extname(filePath);
    res.writeHead(200, { 'Content-Type': MIME[ext] || 'application/octet-stream' });
    res.end(data);
  });
});

server.listen(PORT, '127.0.0.1', () => {
  console.log(`AI HUD running at http://127.0.0.1:${PORT}`);
});
