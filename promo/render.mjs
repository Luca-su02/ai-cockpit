import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FRAMES_DIR = path.join(__dirname, 'frames');
const DIRECTOR_URL = 'file://' + path.join(__dirname, 'director.html');
const PORT = 9333;
const FPS = 30;
const DURATION = 15;
const TOTAL_FRAMES = FPS * DURATION;

fs.rmSync(FRAMES_DIR, { recursive: true, force: true });
fs.mkdirSync(FRAMES_DIR, { recursive: true });

const chromeBin = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const chrome = spawn(chromeBin, [
  '--headless=new',
  `--remote-debugging-port=${PORT}`,
  '--window-size=1920,1080',
  '--force-device-scale-factor=1',
  '--hide-scrollbars',
  '--allow-file-access-from-files',
  '--disable-gpu-vsync',
  '--user-data-dir=/tmp/ai-cockpit-promo-chrome',
  DIRECTOR_URL,
], { stdio: 'ignore' });

async function waitForWsUrl() {
  for (let i = 0; i < 40; i++) {
    try {
      const res = await fetch(`http://127.0.0.1:${PORT}/json`);
      const list = await res.json();
      const page = list.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
      if (page) return page.webSocketDebuggerUrl;
    } catch {}
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error('Chrome CDP did not start');
}

const wsUrl = await waitForWsUrl();
const ws = new WebSocket(wsUrl);
await new Promise((resolve, reject) => {
  ws.onopen = resolve;
  ws.onerror = reject;
});

let msgId = 0;
const pending = new Map();
ws.onmessage = (ev) => {
  const data = JSON.parse(ev.data);
  if (data.id && pending.has(data.id)) {
    const { resolve, reject } = pending.get(data.id);
    pending.delete(data.id);
    if (data.error) reject(new Error(data.error.message));
    else resolve(data.result);
  }
};

function cdp(method, params = {}) {
  const id = ++msgId;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
}

await cdp('Emulation.setDeviceMetricsOverride', {
  width: 1920,
  height: 1080,
  deviceScaleFactor: 1,
  mobile: false,
});

// Wait for iframe + fonts to settle
await new Promise((r) => setTimeout(r, 1500));

console.log(`Rendering ${TOTAL_FRAMES} frames at 1920x1080 (${FPS}fps)...`);
for (let i = 0; i < TOTAL_FRAMES; i++) {
  const t = (i / FPS).toFixed(4);
  await cdp('Runtime.evaluate', { expression: `window.setPromoTime(${t});` });
  // Give canvas 1 tiny tick to paint the updated frame
  await cdp('Runtime.evaluate', {
    expression: 'new Promise(r => requestAnimationFrame(() => r()))',
    awaitPromise: true,
  });
  const { data } = await cdp('Page.captureScreenshot', { format: 'jpeg', quality: 92 });
  const fname = path.join(FRAMES_DIR, `frame_${String(i).padStart(4, '0')}.jpg`);
  fs.writeFileSync(fname, Buffer.from(data, 'base64'));
  if (i % 90 === 0) console.log(`  progress: ${Math.round((i / TOTAL_FRAMES) * 100)}% (${i}/${TOTAL_FRAMES})`);
}

ws.close();
chrome.kill('SIGTERM');
console.log('ALL_FRAMES_RENDERED');
