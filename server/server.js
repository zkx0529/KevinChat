// KevinChat local queue service (v0.4.2)
// Runs on the user's PC, exposed through a NAT-traversal tunnel
// (e.g. SakuraFrp TCP tunnel). The desktop client logs in with
// server address + username + password. The agent side polls
// /bridge/* with a separate long-lived bridge token.
// No dependencies: Node.js built-ins only.
'use strict';
const http = require('http');
const https = require('https');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const ROOT = __dirname;
const CONFIG_PATH = path.join(ROOT, 'config.json');
const DATA_DIR = path.join(ROOT, 'data');
const DATA_PATH = path.join(DATA_DIR, 'messages.json');
const CLAIM_TTL_MS = 10 * 60 * 1000;
const SESSION_TTL_MS = 30 * 24 * 3600 * 1000;
const MAX_TEXT = 20000;
const MAX_FILE = 50 * 1024 * 1024;
const FILES_DIR = path.join(DATA_DIR, 'files');

function loadConfig() {
  if (fs.existsSync(CONFIG_PATH)) return JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
  const cfg = { port: 18787, bridgeToken: crypto.randomBytes(32).toString('hex'), user: null };
  fs.writeFileSync(CONFIG_PATH, JSON.stringify(cfg, null, 2));
  return cfg;
}
function saveConfig() { fs.writeFileSync(CONFIG_PATH, JSON.stringify(config, null, 2)); }
let config = loadConfig();
// Re-read config before auth so a password reset takes effect without
// needing the exact server process restarted.
function reloadConfig() { try { config = loadConfig(); } catch (_) {} }
const PORT = Number(process.env.KEVINCHAT_PORT || config.port || 18787);
const BRIDGE_TOKEN = process.env.KEVINCHAT_BRIDGE_TOKEN || config.bridgeToken;

fs.mkdirSync(FILES_DIR, { recursive: true });
let store = { seq: 0, messages: [], sessions: {}, lastBridgeSeen: null };
if (fs.existsSync(DATA_PATH)) {
  try { store = Object.assign(store, JSON.parse(fs.readFileSync(DATA_PATH, 'utf8'))); } catch (e) { /* fresh */ }
}
function save() {
  const tmp = DATA_PATH + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(store, null, 2));
  fs.renameSync(tmp, DATA_PATH);
}
function nowIso() { return new Date().toISOString(); }
function sha256(s) { return crypto.createHash('sha256').update(s).digest('hex'); }
// Fullwidth IME input (１２３ａｂｃ！) counts the same as halfwidth,
// so the password does not depend on the input method state.
function normalizePassword(password) {
  return String(password).replace(/[\uFF01-\uFF5E]/g,
    (c) => String.fromCharCode(c.charCodeAt(0) - 0xFEE0)).replace(/\u3000/g, ' ');
}
function hashPassword(password, salt) {
  return crypto.scryptSync(normalizePassword(password), salt, 64).toString('hex');
}
function addMessage(role, text, replyTo, file, meta) {
  const msg = {
    id: ++store.seq, role, text, reply_to: replyTo || null,
    kind: file ? (file.mime.startsWith('image/') ? 'image' : 'file') : 'text',
    file: file || null,
    provider: (meta && meta.provider) || (role === 'user' ? 'kevin' : role),
    model: (meta && meta.model) || null,
    ts: nowIso(), claimed_at: null, answered: role !== 'user',
  };
  store.messages.push(msg);
  if (store.messages.length > 2000) store.messages = store.messages.slice(-2000);
  save();
  return msg;
}
function isLoopback(req) {
  const ip = req.socket.remoteAddress || '';
  return ip === '127.0.0.1' || ip === '::1' || ip === '::ffff:127.0.0.1';
}
function bearer(req) {
  const auth = req.headers['authorization'] || '';
  return auth.startsWith('Bearer ') ? auth.slice(7) : '';
}
function bridgeAuthed(req) {
  const given = bearer(req);
  if (!given || given.length !== BRIDGE_TOKEN.length) return false;
  return crypto.timingSafeEqual(Buffer.from(given), Buffer.from(BRIDGE_TOKEN));
}
function sessionAuthed(req) {
  const token = bearer(req);
  if (!token) return false;
  const sess = store.sessions[sha256(token)];
  return !!sess && Date.now() < sess.expires;
}
const loginAttempts = new Map(); // ip -> [timestamps]
function loginRateLimited(req) {
  const ip = req.socket.remoteAddress || '?';
  const now = Date.now();
  const list = (loginAttempts.get(ip) || []).filter((t) => now - t < 60000);
  list.push(now);
  loginAttempts.set(ip, list);
  return list.length > 10;
}
function sendJson(res, code, obj) {
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(obj));
}
function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => { size += c.length; if (size > 1024 * 1024) reject(new Error('too large')); else chunks.push(c); });
    req.on('end', () => {
      try { resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {}); }
      catch (e) { reject(e); }
    });
    req.on('error', reject);
  });
}
function publicMsg(m) {
  return { id: m.id, role: m.role, text: m.text, reply_to: m.reply_to,
           kind: m.kind || 'text', file: m.file || null, ts: m.ts, answered: m.answered,
           provider: m.provider || null, model: m.model || null };
}
function readRawBody(req, limit) {
  return new Promise((resolve, reject) => {
    let size = 0; const chunks = [];
    req.on('data', (c) => { size += c.length; if (size > limit) reject(new Error('file too large (max 50MB)')); else chunks.push(c); });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}
async function handleUpload(req, res, role, replyTo) {
  const rawName = req.headers['x-filename'] || 'file';
  let name = 'file';
  try { name = decodeURIComponent(String(rawName)); } catch (e) { name = String(rawName); }
  name = path.basename(name).slice(0, 200) || 'file';
  const mime = String(req.headers['content-type'] || 'application/octet-stream').split(';')[0];
  const data = await readRawBody(req, MAX_FILE);
  if (!data.length) return sendJson(res, 400, { error: 'empty file' });
  const fileId = crypto.randomBytes(12).toString('hex');
  fs.writeFileSync(path.join(FILES_DIR, fileId), data);
  const file = { id: fileId, name, size: data.length, mime };
  const msg = addMessage(role, '', replyTo, file);
  if (role === 'kevin' && replyTo) {
    const orig = store.messages.find((m) => m.id === replyTo);
    if (orig) { orig.answered = true; save(); }
  }
  return sendJson(res, 201, { ok: true, message: publicMsg(msg) });
}
function handleDownload(req, res, fileId) {
  const msg = store.messages.find((m) => m.file && m.file.id === fileId);
  const filePath = path.join(FILES_DIR, fileId);
  if (!msg || !/^[a-f0-9]{24}$/.test(fileId) || !fs.existsSync(filePath)) {
    return sendJson(res, 404, { error: 'file not found' });
  }
  res.writeHead(200, {
    'Content-Type': msg.file.mime,
    'Content-Length': fs.statSync(filePath).size,
    'Content-Disposition': "attachment; filename*=UTF-8''" + encodeURIComponent(msg.file.name),
  });
  fs.createReadStream(filePath).pipe(res);
}

// ---- DeepSeek (optional second provider) ----
// Configure server-side only: deepseek.json next to server.js,
// { "apiKey": "sk-...", "baseUrl": "https://api.deepseek.com" }.
// The key never reaches the client.
const DEEPSEEK_PATH = path.join(ROOT, 'deepseek.json');
const DEEPSEEK_MODELS = ['deepseek-flash', 'deepseek-v4-pro'];
function deepseekConfig() {
  try {
    const j = JSON.parse(fs.readFileSync(DEEPSEEK_PATH, 'utf8'));
    if (j.apiKey) return { apiKey: String(j.apiKey),
      baseUrl: String(j.baseUrl || 'https://api.deepseek.com').replace(/\/$/, '') };
  } catch (e) { /* not configured */ }
  return null;
}
function deepseekReply(userMsg, opts) {
  const cfg = deepseekConfig();
  const finish = (text) => {
    addMessage('deepseek', text, userMsg.id, null, { provider: 'deepseek', model: opts.model });
    userMsg.answered = true; save();
  };
  if (!cfg) return finish('DeepSeek 还没配置：在服务器 server 文件夹里建 deepseek.json，填入 {"apiKey":"你的 DeepSeek API Key"} 后重启服务。');
  // Context: newest text messages within the chosen budget (chars ~ tokens).
  const budget = Math.max(1000, Math.min(1000000, Number(opts.contextTokens) || 16000));
  const picked = [];
  let used = 0;
  for (let i = store.messages.length - 1; i >= 0; i--) {
    const m = store.messages[i];
    if (m.kind !== 'text' || !m.text) continue;
    if (used + m.text.length > budget && picked.length) break;
    used += m.text.length;
    picked.unshift({ role: m.role === 'user' ? 'user' : 'assistant', content: m.text });
  }
  const effort = { low: 'low', medium: 'high', high: 'high', max: 'max' }[opts.effort] || 'high';
  const web = !!opts.webSearch;
  // Web tools require deepseek-flash (DeepSeek docs); thinking on = deep search.
  const reqBody = {
    model: web ? 'deepseek-flash'
      : (DEEPSEEK_MODELS.includes(opts.model) ? opts.model : 'deepseek-flash'),
    messages: picked,
    reasoning_effort: effort,
    max_tokens: { low: 4096, high: 16384, max: 65536 }[effort],
    stream: false,
  };
  if (web) {
    reqBody.thinking = { type: 'enabled' };
    reqBody.tools = [
      { type: 'deepseek_web_search', name: 'deepseek_web_search' },
      { type: 'deepseek_read_url', name: 'deepseek_read_url' },
    ];
  }
  const payload = JSON.stringify(reqBody);
  const u = new URL(cfg.baseUrl + '/chat/completions');
  const req = https.request({
    hostname: u.hostname, port: u.port || 443, path: u.pathname, method: 'POST',
    headers: { 'Content-Type': 'application/json',
      Authorization: 'Bearer ' + cfg.apiKey,
      'Content-Length': Buffer.byteLength(payload) },
    timeout: 180000,
  }, (resp) => {
    const chunks = [];
    resp.on('data', (c) => chunks.push(c));
    resp.on('end', () => {
      try {
        const j = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        const msg = j.choices && j.choices[0] ? j.choices[0].message : null;
        let text = msg ? String(msg.content || '').trim() : '';
        if (text && msg.annotations && msg.annotations.length) {
          const seen = new Set(); const lines = [];
          for (const a of msg.annotations) {
            const c = a.url_citation || {};
            if (c.url && !seen.has(c.url)) {
              seen.add(c.url);
              lines.push('- [' + (c.title || c.url) + '](' + c.url + ')');
            }
          }
          if (lines.length) text += '\n\n参考来源：\n' + lines.join('\n');
        }
        finish(text || ('DeepSeek 返回异常：' + JSON.stringify(j).slice(0, 300)));
      } catch (e) { finish('DeepSeek 响应解析失败：' + e.message); }
    });
  });
  req.on('timeout', () => req.destroy(new Error('timeout')));
  req.on('error', (e) => finish('DeepSeek 请求失败：' + e.message));
  req.end(payload);
}

const handler = async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  try {
    if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/index.html')) {
      const page = path.join(ROOT, 'web', 'index.html');
      if (fs.existsSync(page)) {
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-cache' });
        return fs.createReadStream(page).pipe(res);
      }
      return sendJson(res, 404, { error: 'web client not installed' });
    }
    if (req.method === 'GET' && url.pathname === '/health') {
      return sendJson(res, 200, { ok: true, app: 'kevinchat', version: '0.4.2' });
    }
    if (req.method === 'GET' && url.pathname === '/api/status') {
      return sendJson(res, 200, { setupRequired: !config.user, lastBridgeSeen: store.lastBridgeSeen });
    }
    // First-run account creation: loopback only, so it cannot be done
    // through the public tunnel by a stranger.
    if (req.method === 'POST' && url.pathname === '/api/setup') {
      if (!isLoopback(req)) return sendJson(res, 403, { error: 'setup is local only' });
      if (config.user) return sendJson(res, 409, { error: 'already set up' });
      const body = await readBody(req);
      const username = String(body.username || '').trim();
      const password = String(body.password || '');
      if (username.length < 2 || password.length < 8) {
        return sendJson(res, 400, { error: 'username >= 2 chars, password >= 8 chars' });
      }
      const salt = crypto.randomBytes(16).toString('hex');
      config.user = { username, salt, passwordHash: hashPassword(password, salt) };
      saveConfig();
      return sendJson(res, 201, { ok: true });
    }
    if (req.method === 'POST' && url.pathname === '/api/login') {
      reloadConfig();
      if (loginRateLimited(req)) return sendJson(res, 429, { error: 'too many attempts, wait a minute' });
      if (!config.user) return sendJson(res, 409, { error: 'not set up yet' });
      const body = await readBody(req);
      const username = String(body.username || '').trim();
      const password = String(body.password || '');
      const ok = username === config.user.username &&
        crypto.timingSafeEqual(
          Buffer.from(hashPassword(password, config.user.salt)),
          Buffer.from(config.user.passwordHash));
      if (!ok) return sendJson(res, 401, { error: 'bad username or password' });
      const token = crypto.randomBytes(32).toString('hex');
      store.sessions[sha256(token)] = { username, expires: Date.now() + SESSION_TTL_MS };
      save();
      return sendJson(res, 200, { ok: true, token });
    }
    if (url.pathname.startsWith('/api/')) {
      if (!sessionAuthed(req)) return sendJson(res, 401, { error: 'login required' });
      if (req.method === 'GET' && url.pathname === '/api/models') {
        return sendJson(res, 200, {
          deepseekConfigured: !!deepseekConfig(), models: DEEPSEEK_MODELS });
      }
      if (req.method === 'GET' && url.pathname === '/api/messages') {
        const after = Number(url.searchParams.get('after') || 0);
        return sendJson(res, 200, {
          messages: store.messages.filter((m) => m.id > after).map(publicMsg),
          lastBridgeSeen: store.lastBridgeSeen,
        });
      }
      if (req.method === 'POST' && url.pathname === '/api/messages') {
        const body = await readBody(req);
        const text = String(body.text || '').trim();
        if (!text) return sendJson(res, 400, { error: 'empty text' });
        if (text.length > MAX_TEXT) return sendJson(res, 400, { error: 'text too long' });
        const provider = body.provider === 'deepseek' ? 'deepseek' : 'kevin';
        const msg = addMessage('user', text, null, null,
          { provider, model: body.model || null });
        if (provider === 'deepseek') {
          deepseekReply(msg, { model: body.model, effort: body.effort,
            contextTokens: body.contextTokens, webSearch: !!body.webSearch });
        }
        return sendJson(res, 201, { message: publicMsg(msg) });
      }
      if (req.method === 'POST' && url.pathname === '/api/upload') {
        return handleUpload(req, res, 'user', null);
      }
      const dl = url.pathname.match(/^\/api\/files\/([a-f0-9]{24})$/);
      if (req.method === 'GET' && dl) return handleDownload(req, res, dl[1]);
      return sendJson(res, 404, { error: 'not found' });
    }
    if (url.pathname.startsWith('/bridge/')) {
      if (!bridgeAuthed(req)) return sendJson(res, 401, { error: 'bad token' });
      store.lastBridgeSeen = nowIso();
      if (req.method === 'GET' && url.pathname === '/bridge/pending') {
        const now = Date.now();
        const pending = store.messages.filter((m) =>
          m.role === 'user' && m.provider !== 'deepseek' && !m.answered &&
          (!m.claimed_at || now - Date.parse(m.claimed_at) > CLAIM_TTL_MS));
        for (const m of pending) m.claimed_at = nowIso();
        save();
        return sendJson(res, 200, {
          pending: pending.map(publicMsg),
          history: store.messages.slice(-20).map(publicMsg),
        });
      }
      if (req.method === 'POST' && url.pathname === '/bridge/reply') {
        const body = await readBody(req);
        const text = String(body.text || '').trim();
        if (!text) return sendJson(res, 400, { error: 'empty text' });
        const replyTo = body.reply_to ? Number(body.reply_to) : null;
        if (replyTo && store.messages.some((m) => m.role === 'kevin' && m.reply_to === replyTo)) {
          return sendJson(res, 200, { ok: true, deduped: true });
        }
        const msg = addMessage('kevin', text.slice(0, MAX_TEXT), replyTo);
        if (replyTo) {
          const orig = store.messages.find((m) => m.id === replyTo);
          if (orig) { orig.answered = true; save(); }
        }
        return sendJson(res, 201, { ok: true, message: publicMsg(msg) });
      }
      if (req.method === 'POST' && url.pathname === '/bridge/upload') {
        const replyTo = req.headers['x-reply-to'] ? Number(req.headers['x-reply-to']) : null;
        return handleUpload(req, res, 'kevin', replyTo);
      }
      const bdl = url.pathname.match(/^\/bridge\/files\/([a-f0-9]{24})$/);
      if (req.method === 'GET' && bdl) return handleDownload(req, res, bdl[1]);
      return sendJson(res, 404, { error: 'not found' });
    }
    return sendJson(res, 404, { error: 'not found' });
  } catch (e) {
    return sendJson(res, 500, { error: String((e && e.message) || e) });
  }
};

// If cert.pem/key.pem sit next to server.js, serve HTTPS directly so the
// tunnel can stay plain TCP and TLS runs end-to-end to this PC.
const CERT_PATH = path.join(ROOT, 'cert.pem');
const KEY_PATH = path.join(ROOT, 'key.pem');
let server;
if (fs.existsSync(CERT_PATH) && fs.existsSync(KEY_PATH)) {
  server = https.createServer(
    { cert: fs.readFileSync(CERT_PATH), key: fs.readFileSync(KEY_PATH) }, handler);
} else {
  server = http.createServer(handler);
}
server.listen(PORT, '0.0.0.0', () => {
  console.log(`KevinChat service listening on port ${PORT}`);
});
