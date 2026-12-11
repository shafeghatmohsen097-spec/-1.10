'use strict';

const FEEDS = [
  {
    name: 'ProxyScrape',
    url: 'https://cdn.jsdelivr.net/gh/ProxyScrape/free-proxy-list@main/proxies/all/data.json',
    format: 'json'
  },
  {
    name: 'Dahono JSON',
    url: 'https://raw.githubusercontent.com/Dahono-com/free-proxy-list/main/proxies/proxies.json',
    format: 'json'
  },
  {
    name: 'Dahono HTTP',
    url: 'https://raw.githubusercontent.com/Dahono-com/free-proxy-list/main/proxies/http.txt',
    format: 'text', defaultProtocol: 'http'
  },
  {
    name: 'Dahono HTTPS',
    url: 'https://raw.githubusercontent.com/Dahono-com/free-proxy-list/main/proxies/https.txt',
    format: 'text', defaultProtocol: 'https'
  },
  {
    name: 'Dahono SOCKS4',
    url: 'https://raw.githubusercontent.com/Dahono-com/free-proxy-list/main/proxies/socks4.txt',
    format: 'text', defaultProtocol: 'socks4'
  },
  {
    name: 'Dahono SOCKS5',
    url: 'https://raw.githubusercontent.com/Dahono-com/free-proxy-list/main/proxies/socks5.txt',
    format: 'text', defaultProtocol: 'socks5'
  },
  {
    name: 'HProxy',
    url: 'https://raw.githubusercontent.com/hproxy-com/free-proxy-list/main/live.txt',
    format: 'text', defaultProtocol: 'http'
  }
];

const PROBES = {
  youtube: 'https://www.youtube.com/generate_204',
  qwen: 'https://chat.qwen.ai/',
  sora2: 'https://sora2.run/',
  ip: 'https://api.ipify.org?format=json'
};
const SPEED_DOWN = 'https://speed.cloudflare.com/__down?bytes=2000000';
const SPEED_UP = 'https://speed.cloudflare.com/__up';
const MAX_CANDIDATES = 30;
const MAX_TESTS = 8;
const PROBE_TIMEOUT = 5000;
const SPEED_SAMPLE_BYTES = 1024 * 1024;
const SPEED_SAMPLE_TIMEOUT = 5000;
const FEED_TIMEOUT = 5000;
const FEED_CACHE_TTL = 10 * 60 * 1000;
const FAILED_TTL = 30 * 60 * 1000;
const HEALTH_ALARM = 'rahgozar-health-check';
const PROXY_ERROR_RX = /PROXY|TUNNEL|SOCKS|CONNECTION|CERTIFICATE|AUTH/i;
let scanPromise = null;
let failoverPromise = null;
let recentProxyErrors = [];

const DEFAULT_PREFS = {
  country: '',
  autoConnectOnStartup: false,
  autoConnectBridge: false,
  autoFailover: true,
  killSwitch: false,
  protectWebRTC: true,
  disableDnsPrefetch: false
};

function storageGet(keys) {
  return new Promise((resolve, reject) => {
    chrome.storage.local.get(keys, result => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve(result);
    });
  });
}
function storageSet(values) {
  return new Promise((resolve, reject) => {
    chrome.storage.local.set(values, () => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve();
    });
  });
}
function sessionGet(keys) {
  return new Promise((resolve, reject) => {
    if (!chrome.storage.session) return resolve({});
    chrome.storage.session.get(keys, result => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve(result);
    });
  });
}
function sessionSet(values) {
  return new Promise((resolve, reject) => {
    if (!chrome.storage.session) return reject(new Error('این نسخهٔ مرورگر از ذخیره‌سازی نشست پشتیبانی نمی‌کند.'));
    chrome.storage.session.set(values, () => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve();
    });
  });
}
function sessionRemove(keys) {
  return new Promise(resolve => {
    if (!chrome.storage.session) return resolve();
    chrome.storage.session.remove(keys, () => resolve());
  });
}
function chromeSettingGet(setting) {
  return new Promise((resolve, reject) => {
    if (!setting) return reject(new Error('تنظیم حریم خصوصی در این مرورگر موجود نیست.'));
    setting.get({}, result => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve(result);
    });
  });
}
function chromeSettingSet(setting, value) {
  return new Promise((resolve, reject) => {
    if (!setting) return reject(new Error('تنظیم حریم خصوصی در این مرورگر موجود نیست.'));
    setting.set({ value, scope: 'regular' }, () => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve();
    });
  });
}
async function applyPrivacyProtection(enabled, prefs = {}) {
  const network = chrome.privacy?.network;
  if (!network) return { supported: false, message: 'API حریم خصوصی شبکه در این مرورگر در دسترس نیست.' };
  const dnsSetting = network.networkPredictionEnabled;
  const rtcSetting = network.webRTCIPHandlingPolicy;
  const saved = await storageGet(['privacySnapshot']);
  const snapshot = saved.privacySnapshot && typeof saved.privacySnapshot === 'object'
    ? { ...saved.privacySnapshot } : {};

  if (!enabled) {
    if (Object.prototype.hasOwnProperty.call(snapshot, 'dns')) {
      try { await chromeSettingSet(dnsSetting, snapshot.dns); } catch (_) {}
    }
    if (Object.prototype.hasOwnProperty.call(snapshot, 'rtc')) {
      try { await chromeSettingSet(rtcSetting, snapshot.rtc); } catch (_) {}
    }
    await storageSet({ privacySnapshot: null });
    return { supported: true, message: 'تنظیمات قبلی DNS/WebRTC بازیابی شد.' };
  }

  const results = [];
  // Save original values once so individual privacy controls can be toggled safely.
  if (!Object.prototype.hasOwnProperty.call(snapshot, 'dns')) {
    try { snapshot.dns = (await chromeSettingGet(dnsSetting)).value; } catch (_) {}
  }
  if (!Object.prototype.hasOwnProperty.call(snapshot, 'rtc')) {
    try { snapshot.rtc = (await chromeSettingGet(rtcSetting)).value; } catch (_) {}
  }

  if (prefs.disableDnsPrefetch) {
    try { await chromeSettingSet(dnsSetting, false); results.push('پیش‌واکشی DNS خاموش است'); }
    catch (e) { results.push(`DNS: ${e.message}`); }
  } else if (Object.prototype.hasOwnProperty.call(snapshot, 'dns')) {
    try { await chromeSettingSet(dnsSetting, snapshot.dns); results.push('پیش‌واکشی DNS روشن/بازیابی شد'); }
    catch (e) { results.push(`DNS: ${e.message}`); }
  }

  if (prefs.protectWebRTC) {
    try { await chromeSettingSet(rtcSetting, 'disable_non_proxied_udp'); results.push('UDP مستقیم WebRTC محدود شد'); }
    catch (e) { results.push(`WebRTC: ${e.message}`); }
  } else if (Object.prototype.hasOwnProperty.call(snapshot, 'rtc')) {
    try { await chromeSettingSet(rtcSetting, snapshot.rtc); results.push('WebRTC به تنظیم قبلی برگشت'); }
    catch (e) { results.push(`WebRTC: ${e.message}`); }
  }

  if (prefs.protectWebRTC || prefs.disableDnsPrefetch) {
    await storageSet({ privacySnapshot: snapshot });
  } else {
    await storageSet({ privacySnapshot: null });
  }
  return { supported: results.some(x => !x.includes(':')), message: results.join('؛ ') || 'تنظیم خاصی فعال نیست.' };
}
function getProxySettings() {
  return new Promise((resolve, reject) => {
    chrome.proxy.settings.get({ incognito: false }, result => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve(result);
    });
  });
}
function setProxySettings(value) {
  return new Promise((resolve, reject) => {
    chrome.proxy.settings.set({ value, scope: 'regular' }, () => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message)); else resolve();
    });
  });
}
async function getPrefs() {
  const { prefs } = await storageGet(['prefs']);
  return { ...DEFAULT_PREFS, ...(prefs || {}) };
}
function isValidHost(host, allowPrivate = false) {
  const value = String(host || '').trim();
  if (!value || value.length > 253 || /[\s/@\\]/.test(value) || value.includes('://')) return false;
  if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(value)) {
    const parts = value.split('.').map(Number);
    if (parts.some(n => n < 0 || n > 255)) return false;
    if (parts[0] === 0 || parts[0] >= 224) return false;
    if (allowPrivate) return true;
    if (parts[0] === 10 || parts[0] === 127) return false;
    if (parts[0] === 169 && parts[1] === 254) return false;
    if (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31) return false;
    if (parts[0] === 192 && parts[1] === 168) return false;
    return true;
  }
  return /^[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?$/.test(value);
}
function normalizeProtocol(protocol) {
  const p = String(protocol || 'http').toLowerCase().replace(/^socks$/, 'socks4');
  return ['http', 'https', 'socks4', 'socks5'].includes(p) ? p : '';
}
function normalizeCandidate(host, port, meta = {}) {
  const cleanHost = String(host || '').trim().replace(/^\[|\]$/g, '');
  const cleanPort = Number(port);
  const protocol = normalizeProtocol(meta.protocol || meta.type || meta.scheme || 'http');
  if (!protocol || !isValidHost(cleanHost) || !Number.isInteger(cleanPort) || cleanPort < 1 || cleanPort > 65535) return null;
  const countryCode = String(meta.country_code || meta.countryCode || meta.cc || '').trim().toUpperCase();
  return {
    host: cleanHost,
    port: cleanPort,
    type: protocol,
    country: String(meta.country || meta.country_name || meta.countryName || '').trim().slice(0, 48),
    countryCode: /^[A-Z]{2}$/.test(countryCode) ? countryCode : '',
    city: String(meta.city || '').trim().slice(0, 48),
    source: String(meta.source || 'Public list').slice(0, 32),
    sourceLatency: Number.isFinite(Number(meta.latency_ms ?? meta.latency)) && Number(meta.latency_ms ?? meta.latency) > 0
      ? Number(meta.latency_ms ?? meta.latency) : null,
    uptime: Number.isFinite(Number(meta.uptime_percent ?? meta.uptime)) ? Number(meta.uptime_percent ?? meta.uptime) : null,
    ssl: Boolean(meta.ssl || meta.https)
  };
}
function extractRows(payload) {
  if (Array.isArray(payload)) return payload;
  if (!payload || typeof payload !== 'object') return [];
  for (const key of ['proxies', 'data', 'results', 'items', 'proxyList']) {
    if (Array.isArray(payload[key])) return payload[key];
  }
  return [];
}
function parseJsonFeed(payload, source) {
  const output = [];
  const nowSeconds = Date.now() / 1000;
  for (const row of extractRows(payload)) {
    if (!row || typeof row !== 'object') continue;
    const protocol = normalizeProtocol(row.protocol || row.type || row.scheme || 'http');
    if (!protocol) continue;
    const checked = Number(row.last_checked || row.lastChecked || 0);
    if (checked > 0 && checked < 1e12 && nowSeconds - checked > 72 * 60 * 60) continue;
    const uptime = Number(row.uptime_percent ?? row.uptime ?? 100);
    if (Number.isFinite(uptime) && uptime < 20) continue;
    const candidate = normalizeCandidate(row.ip || row.host || row.address, row.port, {
      protocol,
      country: row.country || row.country_name,
      country_code: row.country_code || row.countryCode,
      city: row.city,
      latency_ms: row.latency_ms ?? row.latency,
      uptime_percent: row.uptime_percent ?? row.uptime,
      ssl: row.ssl,
      source
    });
    if (candidate) output.push(candidate);
  }
  return output;
}
function parseTextFeed(text, source, defaultProtocol = 'http') {
  const output = [];
  for (const raw of String(text || '').split(/\r?\n/).slice(0, 8000)) {
    let line = raw.trim();
    if (!line || line.startsWith('#') || line.startsWith('//')) continue;
    line = line.split(/[?#]/)[0].trim();
    const match = line.match(/^(?:(https?|socks4|socks5):\/\/)?\[?([a-zA-Z0-9.:-]+)\]?:([0-9]{1,5})$/i);
    if (!match) continue;
    const protocol = normalizeProtocol(match[1] || defaultProtocol);
    const candidate = normalizeCandidate(match[2], match[3], { protocol, source });
    if (candidate) output.push(candidate);
  }
  return output;
}
async function fetchFeed(feed) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), FEED_TIMEOUT);
  try {
    const response = await fetch(feed.url, {
      cache: 'no-store',
      signal: controller.signal,
      headers: { Accept: feed.format === 'json' ? 'application/json' : 'text/plain' }
    });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    return feed.format === 'json'
      ? parseJsonFeed(await response.json(), feed.name)
      : parseTextFeed(await response.text(), feed.name, feed.defaultProtocol);
  } finally {
    clearTimeout(timer);
  }
}
async function loadCandidates(countryCode = '') {
  // Reuse a recent feed snapshot; do not download several public lists on every click.
  const cachedState = await storageGet(['proxyFeedCache']);
  const cached = cachedState.proxyFeedCache;
  const filterSort = rows => {
    const map = new Map();
    for (const candidate of rows || []) {
      if (countryCode && candidate.countryCode !== countryCode) continue;
      const key = `${candidate.type}|${candidate.host}|${candidate.port}`;
      const old = map.get(key);
      if (!old || (candidate.sourceLatency ?? 99999) < (old.sourceLatency ?? 99999)) map.set(key, candidate);
    }
    return [...map.values()].sort((a, b) => {
      const latencyDiff = (a.sourceLatency ?? 99999) - (b.sourceLatency ?? 99999);
      if (latencyDiff) return latencyDiff;
      return (b.uptime ?? 0) - (a.uptime ?? 0);
    }).slice(0, MAX_CANDIDATES);
  };
  if (cached && Array.isArray(cached.candidates) && Date.now() - Number(cached.savedAt || 0) < FEED_CACHE_TTL) {
    const candidates = filterSort(cached.candidates);
    if (candidates.length) return { candidates, errors: [], cached: true };
  }

  // Primary sources first. Secondary feeds are only contacted if the primary set
  // has no candidate for the requested country, reducing startup wait and traffic.
  const primaryFeeds = FEEDS.slice(0, 3);
  const errors = [];
  const combined = [];
  const pull = async feeds => {
    const results = await Promise.allSettled(feeds.map(fetchFeed));
    results.forEach((result, index) => {
      if (result.status === 'fulfilled') combined.push(...result.value);
      else errors.push(`${feeds[index].name}: ${result.reason?.message || 'failed'}`);
    });
  };
  await pull(primaryFeeds);
  let candidates = filterSort(combined);
  if (!candidates.length) {
    await pull(FEEDS.slice(primaryFeeds.length));
    candidates = filterSort(combined);
  }
  if (combined.length) {
    await storageSet({ proxyFeedCache: { savedAt: Date.now(), candidates: combined.slice(0, 500) } }).catch(() => {});
  }
  return { candidates, errors, cached: false };
}
async function ensureSessionSaved() {
  const state = await storageGet(['sessionActive', 'previousProxy']);
  if (state.sessionActive && state.previousProxy) return;
  const current = await getProxySettings();
  if (['controlled_by_other_extensions', 'not_controllable'].includes(current.levelOfControl)) {
    throw new Error('تنظیم پروکسی در اختیار مرورگر، سیاست سازمانی یا افزونهٔ دیگری است.');
  }
  await storageSet({ previousProxy: current.value || { mode: 'system' }, sessionActive: true });
}
async function restoreOriginal() {
  const { previousProxy, sessionActive } = await storageGet(['previousProxy', 'sessionActive']);
  if (sessionActive && previousProxy) await setProxySettings(previousProxy);
  await applyPrivacyProtection(false).catch(() => {});
  await sessionRemove(['activeProxyAuth']);
  await storageSet({
    connected: false,
    sessionActive: false,
    activeCandidate: null,
    proxyConfig: null,
    candidatePool: [],
    scanState: 'idle',
    lastHealthFailure: 0
  });
}
function pacValue(candidate) {
  const directive = candidate.type === 'https' ? 'HTTPS'
    : candidate.type === 'socks5' ? 'SOCKS5'
    : candidate.type === 'socks4' ? 'SOCKS'
    : 'PROXY';
  const proxy = `${directive} ${candidate.host}:${candidate.port}`;
  // Intentionally no DIRECT fallback. This is a best-effort fail-closed policy,
  // not a system firewall or a guarantee against every Chromium network fallback.
  return {
    mode: 'pac_script',
    pacScript: {
      mandatory: true,
      data: `function FindProxyForURL(url, host) { return ${JSON.stringify(proxy)}; }`
    }
  };
}
async function applyCandidate(candidate) {
  const prefs = await getPrefs();
  if (candidate.auth && ['http', 'https'].includes(candidate.type)) {
    await sessionSet({ activeProxyAuth: { host: candidate.host.toLowerCase(), port: Number(candidate.port), username: String(candidate.auth.username || ''), password: String(candidate.auth.password || '') } });
  } else {
    const currentAuth = await sessionGet(['activeProxyAuth']);
    const sameServer = currentAuth.activeProxyAuth &&
      currentAuth.activeProxyAuth.host === String(candidate.host || '').toLowerCase() &&
      Number(currentAuth.activeProxyAuth.port) === Number(candidate.port);
    if (!sameServer) await sessionRemove(['activeProxyAuth']);
  }
  if (prefs.protectWebRTC || prefs.disableDnsPrefetch) await applyPrivacyProtection(true, prefs).catch(() => {});
  if (prefs.killSwitch) {
    await setProxySettings(pacValue(candidate));
  } else {
    await setProxySettings({
      mode: 'fixed_servers',
      rules: { singleProxy: { scheme: candidate.type, host: candidate.host, port: candidate.port } }
    });
  }
}
async function installBlockProxy() {
  // Emergency best-effort browser-level block while a replacement is tested.
  await setProxySettings({
    mode: 'fixed_servers',
    rules: { singleProxy: { scheme: 'http', host: '127.0.0.1', port: 9 } }
  });
}
async function timedFetch(url, timeoutMs = PROBE_TIMEOUT, method = 'GET', body = undefined) {
  const controller = new AbortController();
  const start = performance.now();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetch(`${url}${url.includes('?') ? '&' : '?'}_rg=${Date.now()}-${Math.random().toString(16).slice(2)}`, {
      method,
      body,
      cache: 'no-store',
      redirect: 'follow',
      credentials: 'omit',
      signal: controller.signal
    });
    const latencyMs = Math.round(performance.now() - start);
    let text = '';
    if (url.startsWith(PROBES.ip)) text = await response.text();
    else if (method === 'GET') {
      try { await response.body?.cancel(); } catch (_) { /* ignore */ }
    } else {
      try { await response.text(); } catch (_) { /* ignore */ }
    }
    const ok = response.ok;
    let ip = '';
    if (text) {
      try { ip = String(JSON.parse(text).ip || ''); } catch (_) { /* ignore */ }
    }
    return { ok, status: response.status, latencyMs, ip };
  } catch (error) {
    return { ok: false, status: 0, latencyMs: Math.round(performance.now() - start), error: error?.name === 'AbortError' ? 'timeout' : (error?.message || 'network error') };
  } finally {
    clearTimeout(timer);
  }
}
async function getBaselineIp() {
  const result = await timedFetch(PROBES.ip, 5000);
  return result.ok ? result.ip : '';
}
async function quickThroughputProbe() {
  // Measure download throughput through the currently selected proxy.
  // Read up to 1 MiB and keep partial bytes if a slow proxy hits the timeout.
  const controller = new AbortController();
  const startedAt = performance.now();
  let receivedBytes = 0;
  let reader = null;
  const timer = setTimeout(() => controller.abort(), SPEED_SAMPLE_TIMEOUT);
  try {
    const url = `${SPEED_DOWN.replace('2000000', String(SPEED_SAMPLE_BYTES))}&_rg=${Date.now()}-${Math.random().toString(16).slice(2)}`;
    const response = await fetch(url, {
      cache: 'no-store',
      credentials: 'omit',
      signal: controller.signal
    });
    if (!response.ok) throw new Error(`speed endpoint HTTP ${response.status}`);
    if (!response.body?.getReader) {
      const data = await response.arrayBuffer();
      receivedBytes = Math.min(data.byteLength, SPEED_SAMPLE_BYTES);
    } else {
      reader = response.body.getReader();
      while (receivedBytes < SPEED_SAMPLE_BYTES) {
        const { done, value } = await reader.read();
        if (done) break;
        receivedBytes += value?.byteLength || 0;
      }
    }
  } catch (_) {
    // A proxy may be usable even when the Cloudflare speed endpoint is blocked.
    // In that case its site latency is still kept as a fallback ranking signal.
  } finally {
    clearTimeout(timer);
    if (reader) {
      try { await reader.cancel(); } catch (_) { /* stream may already be closed */ }
    }
  }
  const elapsedSeconds = Math.max((performance.now() - startedAt) / 1000, 0.001);
  if (receivedBytes < 32 * 1024) return { downloadMbps: null, sampleBytes: receivedBytes };
  return {
    downloadMbps: Number((receivedBytes * 8 / elapsedSeconds / 1_000_000).toFixed(2)),
    sampleBytes: receivedBytes
  };
}
function compareCandidatesByQuality(a, b) {
  // Prefer servers that pass at least one target; among those, download speed
  // is the primary ranking signal, followed by target coverage and latency.
  const aHasTarget = Number((a.siteScore || 0) > 0);
  const bHasTarget = Number((b.siteScore || 0) > 0);
  if (aHasTarget !== bHasTarget) return bHasTarget - aHasTarget;
  const aSpeed = Number.isFinite(a.downloadMbps) ? a.downloadMbps : -1;
  const bSpeed = Number.isFinite(b.downloadMbps) ? b.downloadMbps : -1;
  if (aSpeed !== bSpeed) return bSpeed - aSpeed;
  const siteDifference = Number(b.siteScore || 0) - Number(a.siteScore || 0);
  if (siteDifference) return siteDifference;
  return (a.latencyMs ?? 99999) - (b.latencyMs ?? 99999);
}
async function testCandidate(candidate, baselineIp = '') {
  await applyCandidate(candidate);
  // Give Chromium a short moment to apply the new proxy route before probing.
  await new Promise(resolve => setTimeout(resolve, 350));
  // Probe actual HTTPS destinations and an IP endpoint through the candidate.
  const [sora2, youtube, qwen, ip] = await Promise.all([
    timedFetch(PROBES.sora2, 6000),
    timedFetch(PROBES.youtube, 5500),
    timedFetch(PROBES.qwen, 5500),
    timedFetch(PROBES.ip, 6500)
  ]);
  const soraReachable = sora2.status > 0 && sora2.status !== 407;
  const youtubeReachable = youtube.status > 0 && youtube.status !== 407;
  const qwenReachable = qwen.status > 0 && qwen.status !== 407;
  const siteScore = Number(soraReachable) * 4 + Number(youtubeReachable) * 2 + Number(qwenReachable);
  const validExitIp = ip.ok && /^\d{1,3}(?:\.\d{1,3}){3}$/.test(ip.ip || '');
  const ipChanged = Boolean(validExitIp && baselineIp && ip.ip !== baselineIp);
  const accepted = siteScore > 0 || validExitIp;
  let throughput = { downloadMbps: null, sampleBytes: 0 };
  if (accepted) throughput = await quickThroughputProbe();
  const latencyValues = [
    soraReachable ? sora2.latencyMs : null,
    youtubeReachable ? youtube.latencyMs : null,
    qwenReachable ? qwen.latencyMs : null,
    ip.ok ? ip.latencyMs : null
  ].filter(Number.isFinite);
  return {
    ...candidate,
    accepted,
    siteScore,
    latencyMs: latencyValues.length ? Math.round(latencyValues.reduce((a, b) => a + b, 0) / latencyValues.length) : null,
    downloadMbps: throughput.downloadMbps,
    uploadMbps: null,
    speedSampleBytes: throughput.sampleBytes,
    youtube: { ok: youtube.ok, reachable: youtubeReachable, status: youtube.status, latencyMs: youtube.latencyMs },
    qwen: { ok: qwen.ok, reachable: qwenReachable, status: qwen.status, latencyMs: qwen.latencyMs },
    sora2: { ok: sora2.ok, reachable: soraReachable, status: sora2.status, latencyMs: sora2.latencyMs, error: sora2.error || '' },
    exitIp: validExitIp ? ip.ip : '',
    ipChanged,
    baselineIp: baselineIp || '',
    diagnostic: accepted
      ? (siteScore > 0 ? 'target-site-response' : (ipChanged ? 'exit-ip-changed' : 'ip-endpoint-response'))
      : [sora2.error, youtube.error, qwen.error, ip.error].filter(Boolean).join(' | ') || 'no-usable-https-response'
  };
}
function broadcast(event, details = {}) {
  try { chrome.runtime.sendMessage({ event, ...details }, () => void chrome.runtime.lastError); }
  catch (_) { /* popup closed */ }
}
async function runScan(options = {}) {
  const isFailover = Boolean(options.failover);
  const prefs = await getPrefs();
  await ensureSessionSaved();
  await storageSet({ scanState: 'loading', scanProgress: { current: 0, total: 0, message: 'دریافت فهرست سرورها…' } });
  broadcast('SCAN_PROGRESS', { current: 0, total: 0, message: 'دریافت فهرست سرورها…' });

  let candidates = Array.isArray(options.candidates) ? options.candidates : [];
  let feedErrors = [];
  if (!candidates.length) {
    const loaded = await loadCandidates(prefs.country);
    candidates = loaded.candidates;
    feedErrors = loaded.errors;
    if (!candidates.length) {
      const cached = await storageGet(['candidatePool']);
      const pool = Array.isArray(cached.candidatePool) ? cached.candidatePool : [];
      candidates = prefs.country ? pool.filter(item => item.countryCode === prefs.country) : pool;
    }
  }
  const state = await storageGet(['failedProxies', 'activeCandidate']);
  const now = Date.now();
  const failed = state.failedProxies && typeof state.failedProxies === 'object' ? state.failedProxies : {};
  for (const [key, time] of Object.entries(failed)) if (!Number.isFinite(Number(time)) || now - Number(time) > FAILED_TTL) delete failed[key];
  const activeKey = state.activeCandidate ? `${state.activeCandidate.type}|${state.activeCandidate.host}:${state.activeCandidate.port}` : '';
  candidates = candidates.filter(candidate => {
    const key = `${candidate.type}|${candidate.host}:${candidate.port}`;
    return key !== activeKey && !failed[key];
  });
  if (!candidates.length) {
    await storageSet({ failedProxies: failed });
    if (prefs.killSwitch) {
      await installBlockProxy().catch(() => {});
      await storageSet({ connected: false, proxyConfig: null, activeCandidate: null, candidatePool: [], scanState: 'blocked', scanProgress: null });
    } else await restoreOriginal();
    const detail = feedErrors.length ? ` (${feedErrors.join('؛ ')})` : '';
    throw new Error(`سرور تازه‌ای با فیلتر انتخاب‌شده پیدا نشد${detail}. کشور را روی «همه کشورها» بگذار یا بعداً دوباره تلاش کن.`);
  }

  const baselineIp = await getBaselineIp();
  const count = Math.min(MAX_TESTS, candidates.length);
  await storageSet({ candidatePool: candidates, scanState: 'testing', scanProgress: { current: 0, total: count, working: 0, message: 'آزمایش سایت‌ها و مقایسه سرعت دانلود…' } });
  const healthy = [];
  let testedCount = 0;
  for (let i = 0; i < count; i++) {
    testedCount = i + 1;
    const candidate = candidates[i];
    const progress = { current: i + 1, total: count, working: healthy.length, message: `آزمایش اتصال و سرعت ${candidate.type.toUpperCase()} ${candidate.host}:${candidate.port}` };
    await storageSet({ scanProgress: progress });
    broadcast('SCAN_PROGRESS', progress);
    let result;
    try { result = await testCandidate(candidate, baselineIp); }
    catch (error) { result = { ...candidate, accepted: false, error: error?.message || 'test failed', diagnostic: error?.message || 'test failed' }; }
    if (result.accepted) healthy.push(result);
    else failed[`${candidate.type}|${candidate.host}:${candidate.port}`] = Date.now();
    const interim = {
      current: i + 1,
      total: count,
      working: healthy.length,
      message: result.accepted
        ? `پاسخ گرفت: ${candidate.countryCode || 'کشور نامشخص'} · ${result.downloadMbps != null ? `${result.downloadMbps} Mbps دانلود` : `${result.latencyMs ?? '—'} ms`}`
        : `این سرور پاسخ نداد: ${candidate.host}:${candidate.port}`
    };
    await storageSet({ scanProgress: interim, failedProxies: failed, lastProxyTest: {
      host: candidate.host, port: candidate.port, type: candidate.type,
      accepted: Boolean(result.accepted), diagnostic: result.diagnostic || result.error || '',
      testedAt: Date.now(), youtube: result.youtube || null, qwen: result.qwen || null,
      sora2: result.sora2 || null, exitIp: result.exitIp || ''
    }});
    broadcast('SCAN_PROGRESS', interim);
    // Keep comparing until the small candidate batch is exhausted.
  }
  if (!healthy.length) {
    if (prefs.killSwitch) {
      await installBlockProxy().catch(() => {});
      await storageSet({ failedProxies: failed, connected: false, proxyConfig: null, activeCandidate: null, candidatePool: candidates.slice(count), scanState: 'blocked', scanProgress: null });
    } else {
      await storageSet({ failedProxies: failed, candidatePool: candidates.slice(count) });
      await restoreOriginal();
    }
    throw new Error('هیچ‌کدام از ۸ سرور آزمایش‌شده تونل HTTPS قابل‌استفاده نداشتند. سرورها کنار گذاشته شدند و تنظیمات پروکسی قبلی بازیابی شد. چند دقیقه بعد دوباره تلاش کن.');
  }
  healthy.sort(compareCandidatesByQuality);
  const best = healthy[0];
  await applyCandidate(best);
  const attempted = new Set(candidates.slice(0, testedCount).map(x => `${x.type}|${x.host}:${x.port}`));
  const remaining = candidates.filter(x => !attempted.has(`${x.type}|${x.host}:${x.port}`));
  const proxyConfig = {
    type: best.type,
    host: best.host,
    port: best.port,
    country: best.country,
    countryCode: best.countryCode,
    city: best.city,
    source: best.source,
    latencyMs: best.latencyMs,
    sampleDownloadMbps: best.downloadMbps,
    sampleUploadMbps: best.uploadMbps,
    youtube: best.youtube,
    qwen: best.qwen,
    sora2: best.sora2,
    exitIp: best.exitIp,
    checkedAt: Date.now()
  };
  await storageSet({
    connected: true,
    sessionActive: true,
    proxyConfig,
    activeCandidate: best,
    candidatePool: remaining,
    scanState: 'connected',
    failedProxies: failed,
    lastHealthFailure: 0,
    lastScanSummary: { tested: testedCount, working: healthy.length, failed: testedCount - healthy.length }
  });
  broadcast('SCAN_DONE', { connected: true, proxyConfig, tested: testedCount, working: healthy.length, failover: isFailover });
  return {
    connected: true,
    proxyConfig,
    tested: testedCount,
    working: healthy.length,
    message: best.downloadMbps != null
      ? `سریع‌ترین سرورِ آزمایش‌شده انتخاب شد: ${best.downloadMbps} Mbps دانلود · ${best.host}:${best.port}`
      : `سرور پاسخ‌گو انتخاب شد؛ سنجش سرعت در دسترس نبود · ${best.host}:${best.port}`
  };
}
async function testSoraCurrent() {
  const state = await storageGet(['connected', 'activeCandidate', 'prefs']);
  if (!state.connected || !state.activeCandidate) throw new Error('ابتدا به یک سرور وصل شو.');
  const result = await timedFetch(PROBES.sora2, 8000);
  const reachable = result.status > 0;
  const sora2 = { ok: result.ok, reachable, status: result.status, latencyMs: result.latencyMs, error: result.error || '' };
  if (reachable) {
    return {
      sora2,
      reachable: true,
      message: result.ok
        ? `تونل Sora2.run برقرار است · HTTP ${result.status} · ${result.latencyMs}ms`
        : `تونل برقرار شد، اما خود سایت HTTP ${result.status} برگرداند؛ ممکن است صفحهٔ ضدربات یا محدودیت سایت باشد.`
    };
  }
  const prefs = state.prefs || await getPrefs();
  if (prefs.autoFailover) {
    await automaticFailover('Sora2.run tunnel test failed');
    return { sora2, reachable: false, failoverAttempted: true, message: 'تونل Sora2.run باز نشد؛ تعویض خودکار سرور اجرا شد. وضعیت سرور جدید را دوباره آزمایش کن.' };
  }
  return { sora2, reachable: false, message: 'پروکسی نتوانست تونل HTTPS به Sora2.run بسازد. تعویض خودکار خاموش است.' };
}

async function autoConnect() {
  if (scanPromise) return scanPromise;
  if (failoverPromise) return failoverPromise;
  scanPromise = runScan({}).finally(() => { scanPromise = null; });
  return scanPromise;
}
async function automaticFailover(reason = 'proxy error') {
  if (scanPromise || failoverPromise) return;
  failoverPromise = (async () => {
    const prefs = await getPrefs();
    const state = await storageGet(['connected', 'candidatePool', 'activeCandidate', 'failedProxies']);
    if (!state.connected || !prefs.autoFailover) return;
    broadcast('AUTO_FAILOVER', { message: 'خطای اتصال تشخیص داده شد؛ سرور جایگزین در حال آزمایش است…' });
    let pool = Array.isArray(state.candidatePool) ? state.candidatePool : [];
    // Fetch a fresh list before applying the emergency block, because the block itself
    // intentionally prevents public-list downloads from leaving the browser directly.
    if (!pool.length) {
      try { pool = (await loadCandidates(prefs.country)).candidates; } catch (_) { pool = []; }
    }
    const failed = state.failedProxies && typeof state.failedProxies === 'object' ? state.failedProxies : {};
    if (state.activeCandidate) {
      const key = `${state.activeCandidate.type}|${state.activeCandidate.host}:${state.activeCandidate.port}`;
      failed[key] = Date.now();
      await storageSet({ failedProxies: failed });
    }
    if (prefs.killSwitch) await installBlockProxy().catch(() => {});
    try {
      if (!pool.length) throw new Error('فهرست جایگزین در دسترس نیست؛ سرور قبلی قطع شده است.');
      await runScan({ candidates: pool, failover: true });
    } catch (error) {
      if (prefs.killSwitch) {
        await installBlockProxy().catch(() => {});
        await storageSet({ connected: false, proxyConfig: null, activeCandidate: null, scanState: 'blocked', scanProgress: null });
      } else await restoreOriginal().catch(() => {});
      broadcast('AUTO_FAILOVER_FAILED', { message: error?.message || 'سرور جایگزین پیدا نشد.' });
    }
  })().finally(() => { failoverPromise = null; });
  return failoverPromise;
}
async function connectManual(config) {
  const host = String(config?.host || '').trim();
  const port = Number(config?.port);
  const type = normalizeProtocol(config?.type || 'http');
  const username = String(config?.username || '');
  const password = String(config?.password || '');
  if (!isValidHost(host, true)) throw new Error('آدرس سرور معتبر نیست.');
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('پورت باید بین 1 تا 65535 باشد.');
  if (!type) throw new Error('نوع پروکسی معتبر نیست.');
  if (username.length > 255 || password.length > 255) throw new Error('نام کاربری و رمز باید حداکثر ۲۵۵ نویسه باشند.');
  if (type === 'socks5' && (username || password)) throw new Error('کروم احراز هویت SOCKS5 را مستقیماً پشتیبانی نمی‌کند؛ از برنامهٔ همراه ویندوز استفاده کن و سپس به 127.0.0.1:17890 وصل شو.');
  await ensureSessionSaved();
  const candidate = { host, port, type, source: 'Manual', country: '', countryCode: '', auth: (username || password) && ['http', 'https'].includes(type) ? { username, password } : null };
  await applyCandidate(candidate);
  const visibleCandidate = { host, port, type, source: 'Manual', country: '', countryCode: '', authenticated: Boolean(username || password) };
  await storageSet({ connected: true, sessionActive: true, proxyConfig: visibleCandidate, activeCandidate: visibleCandidate, candidatePool: [], scanState: 'manual' });
  return { connected: true, proxyConfig: visibleCandidate, message: 'تنظیم سرور اعمال شد. اطلاعات ورود فقط تا پایان نشست مرورگر نگه داشته می‌شود؛ برای تأیید، تست اتصال را اجرا کن.' };
}
async function bridgeApi(path, method = 'GET', body = undefined) {
  const base = 'http://127.0.0.1:17891';
  const healthResponse = await fetch(`${base}/health`, { cache: 'no-store' });
  if (!healthResponse.ok) throw new Error(`برنامهٔ همراه در دسترس نیست (HTTP ${healthResponse.status}).`);
  const health = await healthResponse.json();
  const options = { method, cache: 'no-store' };
  if (body !== undefined) {
    options.headers = { 'Content-Type': 'application/json', 'X-Rahgozar-Token': health.controlToken || '' };
    options.body = JSON.stringify(body);
  }
  const response = await fetch(`${base}${path}`, options);
  const data = await response.json().catch(() => ({}));
  if (!response.ok || data.ok === false) throw new Error(data.error || `درخواست برنامهٔ همراه ناموفق بود (HTTP ${response.status}).`);
  return data;
}
async function wireGuardStatus() {
  const status = await bridgeApi('/api/wg/status');
  return { wireGuard: status };
}
async function wireGuardImport(config) {
  const text = String(config || '');
  if (!text || text.length > 64 * 1024) throw new Error('فایل پیکربندی خالی است یا بیش از ۶۴ کیلوبایت است.');
  const result = await bridgeApi('/api/wg/import', 'POST', { config: text });
  return { ...result, wireGuard: (await wireGuardStatus()).wireGuard };
}
async function wireGuardStart() {
  const result = await bridgeApi('/api/wg/start', 'POST', {});
  if (result.running) {
    const browserState = await storageGet(['sessionActive']);
    if (browserState.sessionActive) await restoreOriginal(); // use the system VPN as the single active route
  }
  return { ...result, wireGuard: (await wireGuardStatus()).wireGuard };
}
async function wireGuardStop() {
  const result = await bridgeApi('/api/wg/stop', 'POST', {});
  return { ...result, wireGuard: (await wireGuardStatus()).wireGuard };
}
function parseMtprotoLink(link) {
  let url;
  try { url = new URL(String(link || '').trim()); }
  catch (_) { throw new Error('لینک معتبر نیست.'); }
  const tgLink = url.protocol === 'tg:' && url.hostname === 'proxy';
  const webLink = url.protocol === 'https:' && ['t.me', 'telegram.me'].includes(url.hostname) && url.pathname.replace(/\/+$/, '') === '/proxy';
  if (!tgLink && !webLink) throw new Error('فقط tg://proxy یا https://t.me/proxy پشتیبانی می‌شود.');
  const server = url.searchParams.get('server') || '';
  const port = Number(url.searchParams.get('port'));
  const secret = url.searchParams.get('secret') || '';
  if (!isValidHost(server) || !Number.isInteger(port) || port < 1 || port > 65535 || !/^(?:[a-f0-9]{32}|dd[a-f0-9]{32}|ee[a-f0-9]{32,})$/i.test(secret)) {
    throw new Error('پارامترهای server، port یا secret معتبر نیستند.');
  }
  const telegramUrl = `https://t.me/proxy?${new URLSearchParams({ server, port: String(port), secret }).toString()}`;
  return { server, port, secretLength: secret.length, telegramUrl, message: 'لینک معتبر است. دکمهٔ بازکردن در تلگرام، پروکسی را به برنامهٔ Telegram می‌فرستد؛ این MTProto برای مرور وب یا YouTube نیست.' };
}

async function connectBridge() {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 2500);
  try {
    const response = await fetch('http://127.0.0.1:17891/health', { cache: 'no-store', signal: controller.signal });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const data = await response.json();
    if (!data.configured) throw new Error('برنامهٔ همراه اجراست اما سرور بالادستی در پنل آن تنظیم نشده است.');
  } catch (e) {
    throw new Error(`برنامهٔ همراه راه‌گذر در دسترس نیست یا هنوز پروکسی بالادستی تنظیم نشده؛ پنل http://127.0.0.1:17891 را باز کن. ${e.name === 'AbortError' ? 'مهلت اتصال تمام شد.' : (e.message || '')}`);
  } finally { clearTimeout(timeout); }
  return connectManual({ type: 'http', host: '127.0.0.1', port: 17890 });
}
async function saveProfile(profile) {
  const name = String(profile?.name || '').trim().slice(0, 40);
  if (!name) throw new Error('برای پروفایل یک نام وارد کن.');
  const type = normalizeProtocol(profile?.type || 'http');
  const host = String(profile?.host || '').trim();
  const port = Number(profile?.port);
  if (!type || !isValidHost(host, true) || !Number.isInteger(port) || port < 1 || port > 65535) throw new Error('مشخصات سرور معتبر نیست.');
  const profilesData = await storageGet(['serverProfiles']);
  const profiles = Array.isArray(profilesData.serverProfiles) ? profilesData.serverProfiles : [];
  const keepPassword = Boolean(profile?.savePassword);
  const item = { id: `${Date.now()}-${Math.random().toString(16).slice(2, 8)}`, name, type, host, port, username: String(profile?.username || ''), password: keepPassword ? String(profile?.password || '') : '', savePassword: keepPassword, updatedAt: Date.now() };
  const idx = profiles.findIndex(x => x.name.toLowerCase() === name.toLowerCase());
  if (idx >= 0) profiles[idx] = item; else profiles.unshift(item);
  await storageSet({ serverProfiles: profiles.slice(0, 20) });
  return { profiles: profiles.slice(0, 20), message: keepPassword ? 'پروفایل ذخیره شد. توجه: رمز در حافظهٔ محلی افزونه به شکل متن ذخیره می‌شود.' : 'پروفایل ذخیره شد؛ رمز ذخیره نشده است.' };
}
async function listProfiles() {
  const data = await storageGet(['serverProfiles']);
  return { profiles: Array.isArray(data.serverProfiles) ? data.serverProfiles : [] };
}
async function deleteProfile(id) {
  const data = await storageGet(['serverProfiles']);
  const profiles = (Array.isArray(data.serverProfiles) ? data.serverProfiles : []).filter(x => x.id !== id);
  await storageSet({ serverProfiles: profiles });
  return { profiles, message: 'پروفایل حذف شد.' };
}
async function disconnect() {
  const state = await storageGet(['sessionActive']);
  if (!state.sessionActive) {
    await applyPrivacyProtection(false).catch(() => {});
    await sessionRemove(['activeProxyAuth']);
    return { connected: false, message: 'اتصال پروکسی فعال نبود؛ تنظیمات حریم خصوصی قبلی بازیابی شد.' };
  }
  await restoreOriginal();
  recentProxyErrors = [];
  return { connected: false, message: 'اتصال قطع شد و تنظیمات قبلی مرورگر برگشت.' };
}
async function savePrefs(input) {
  const oldPrefs = await getPrefs();
  const prefs = { ...DEFAULT_PREFS, ...oldPrefs, ...(input || {}) };
  prefs.country = /^[A-Z]{2}$/.test(String(prefs.country || '')) ? prefs.country : '';
  prefs.autoConnectOnStartup = Boolean(prefs.autoConnectOnStartup);
  prefs.autoConnectBridge = Boolean(prefs.autoConnectBridge);
  prefs.autoFailover = Boolean(prefs.autoFailover);
  prefs.killSwitch = Boolean(prefs.killSwitch);
  prefs.protectWebRTC = prefs.protectWebRTC !== false;
  prefs.disableDnsPrefetch = Boolean(prefs.disableDnsPrefetch);
  await storageSet({ prefs });
  const state = await storageGet(['connected', 'activeCandidate', 'sessionActive', 'scanState']);
  if (state.sessionActive || state.connected) {
    if (prefs.protectWebRTC || prefs.disableDnsPrefetch) await applyPrivacyProtection(true, prefs).catch(() => {});
    else await applyPrivacyProtection(false).catch(() => {});
  }
  if (state.connected && state.activeCandidate && oldPrefs.killSwitch !== prefs.killSwitch) {
    await applyCandidate(state.activeCandidate);
  } else if (state.sessionActive && state.scanState === 'blocked' && oldPrefs.killSwitch && !prefs.killSwitch) {
    await restoreOriginal();
  }
  return { prefs, message: 'تنظیمات ذخیره شد.' };
}
async function getStatus() {
  const data = await storageGet(['connected', 'proxyConfig', 'scanState', 'scanProgress', 'lastScanSummary', 'prefs', 'sessionActive']);
  const settings = await getProxySettings();
  return {
    connected: Boolean(data.connected),
    proxyConfig: data.proxyConfig || null,
    scanState: data.scanState || 'idle',
    scanProgress: data.scanProgress || null,
    lastScanSummary: data.lastScanSummary || null,
    prefs: { ...DEFAULT_PREFS, ...(data.prefs || {}) },
    sessionActive: Boolean(data.sessionActive),
    levelOfControl: settings.levelOfControl || 'unknown',
    currentMode: settings.value?.mode || 'unknown',
    privacySupported: Boolean(chrome.privacy?.network?.webRTCIPHandlingPolicy && chrome.privacy?.network?.networkPredictionEnabled)
  };
}
async function speedTest() {
  const downloadBytes = 2 * 1024 * 1024;
  const uploadBytes = 1 * 1024 * 1024;
  const downController = new AbortController();
  const downTimer = setTimeout(() => downController.abort(), 30000);
  let downloadMbps = null;
  let uploadMbps = null;
  try {
    const start = performance.now();
    const response = await fetch(`${SPEED_DOWN}&_rg=${Date.now()}`, { cache: 'no-store', credentials: 'omit', signal: downController.signal });
    if (!response.ok) throw new Error(`Download HTTP ${response.status}`);
    const data = await response.arrayBuffer();
    const seconds = Math.max((performance.now() - start) / 1000, 0.001);
    downloadMbps = Number((data.byteLength * 8 / seconds / 1000000).toFixed(2));
  } finally { clearTimeout(downTimer); }
  const upController = new AbortController();
  const upTimer = setTimeout(() => upController.abort(), 30000);
  try {
    const payload = new Uint8Array(uploadBytes);
    const start = performance.now();
    const response = await fetch(`${SPEED_UP}?_rg=${Date.now()}`, {
      method: 'POST',
      body: payload,
      headers: { 'Content-Type': 'application/octet-stream' },
      cache: 'no-store',
      credentials: 'omit',
      signal: upController.signal
    });
    if (!response.ok) throw new Error(`Upload HTTP ${response.status}`);
    try { await response.arrayBuffer(); } catch (_) { /* timing already includes transfer */ }
    const seconds = Math.max((performance.now() - start) / 1000, 0.001);
    uploadMbps = Number((uploadBytes * 8 / seconds / 1000000).toFixed(2));
  } finally { clearTimeout(upTimer); }
  const ping = await timedFetch('https://speed.cloudflare.com/__down?bytes=0', 8000);
  return { downloadMbps, uploadMbps, pingMs: ping.ok ? ping.latencyMs : null, message: 'آزمون کامل دانلود و آپلود از مسیر فعلی مرورگر انجام شد.' };
}
chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  (async () => {
    try {
      let result;
      switch (message?.type) {
        case 'STATUS': result = await getStatus(); break;
        case 'AUTO_CONNECT': result = await autoConnect(); break;
        case 'DISCONNECT': result = await disconnect(); break;
        case 'CONNECT_MANUAL': result = await connectManual(message.config); break;
        case 'SAVE_PREFS': result = await savePrefs(message.prefs); break;
        case 'SPEED_TEST': result = await speedTest(); break;
        case 'TEST_SORA2': result = await testSoraCurrent(); break;
        case 'PARSE_MTPROTO': result = parseMtprotoLink(message.link); break;
        case 'WG_STATUS': result = await wireGuardStatus(); break;
        case 'WG_IMPORT': result = await wireGuardImport(message.config); break;
        case 'WG_START': result = await wireGuardStart(); break;
        case 'WG_STOP': result = await wireGuardStop(); break;
        case 'CONNECT_BRIDGE': result = await connectBridge(); break;
        case 'SAVE_PROFILE': result = await saveProfile(message.profile); break;
        case 'GET_PROFILES': result = await listProfiles(); break;
        case 'DELETE_PROFILE': result = await deleteProfile(String(message.id || '')); break;
        case 'LOAD_PROFILE': {
          const data = await storageGet(['serverProfiles']);
          const profile = (Array.isArray(data.serverProfiles) ? data.serverProfiles : []).find(x => x.id === message.id);
          if (!profile) throw new Error('پروفایل پیدا نشد.');
          result = { profile }; break;
        }
        default: throw new Error('درخواست ناشناخته است.');
      }
      sendResponse({ ok: true, ...(result || {}) });
    } catch (error) {
      sendResponse({ ok: false, error: error?.message || 'خطای نامشخص' });
    }
  })();
  return true;
});

// MV3 supports HTTP/HTTPS proxy authentication through webRequestAuthProvider.
// SOCKS5 username/password is handled by the optional local companion bridge.
if (chrome.webRequest?.onAuthRequired) {
  const authAttemptCounts = new Map();
  chrome.webRequest.onAuthRequired.addListener((details, callback) => {
    if (!details.isProxy) { callback({}); return; }
    sessionGet(['activeProxyAuth']).then(({ activeProxyAuth }) => {
      const challenger = details.challenger || {};
      const auth = activeProxyAuth;
      if (!auth || String(challenger.host || '').toLowerCase() !== auth.host || Number(challenger.port) !== auth.port) {
        callback({}); return;
      }
      const attempts = authAttemptCounts.get(details.requestId) || 0;
      if (attempts >= 1) {
        authAttemptCounts.delete(details.requestId);
        callback({ cancel: true });
        return;
      }
      authAttemptCounts.set(details.requestId, attempts + 1);
      callback({ authCredentials: { username: auth.username, password: auth.password } });
    }).catch(() => callback({}));
  }, { urls: ['<all_urls>'] }, ['asyncBlocking']);
  chrome.webRequest.onCompleted.addListener(details => authAttemptCounts.delete(details.requestId), { urls: ['<all_urls>'] });
  chrome.webRequest.onErrorOccurred.addListener(details => authAttemptCounts.delete(details.requestId), { urls: ['<all_urls>'] });
}

chrome.proxy.onProxyError.addListener(details => {
  const text = `${details?.error || ''} ${details?.details || ''}`;
  if (!PROXY_ERROR_RX.test(text)) return;
  const now = Date.now();
  recentProxyErrors = recentProxyErrors.filter(time => now - time < 15000);
  recentProxyErrors.push(now);
  getPrefs().then(prefs => {
    if (prefs.killSwitch || details?.fatal || recentProxyErrors.length >= 2) automaticFailover(text);
  }).catch(() => {});
});

chrome.alarms.create(HEALTH_ALARM, { periodInMinutes: 3 });
chrome.alarms.onAlarm.addListener(async alarm => {
  if (alarm.name !== HEALTH_ALARM) return;
  const prefs = await getPrefs();
  if (!prefs.autoFailover) return;
  const state = await storageGet(['connected', 'lastHealthFailure']);
  if (!state.connected) return;
  const probe = await timedFetch(PROBES.ip, 5000);
  if (probe.ok) {
    await storageSet({ lastHealthFailure: 0 });
  } else {
    const failures = Number(state.lastHealthFailure || 0) + 1;
    await storageSet({ lastHealthFailure: failures });
    if (failures >= 2) automaticFailover('periodic health check failed');
  }
});
chrome.runtime.onStartup.addListener(async () => {
  const prefs = await getPrefs();
  if (prefs.autoConnectBridge) {
    try { await connectBridge(); }
    catch (error) { broadcast('STARTUP_CONNECT_FAILED', { message: error?.message || 'اتصال خودکار به پل محلی ناموفق بود.' }); }
  } else if (prefs.autoConnectOnStartup) {
    try { await autoConnect(); }
    catch (error) { broadcast('STARTUP_CONNECT_FAILED', { message: error?.message || 'اتصال خودکار ناموفق بود.' }); }
  }
});
chrome.runtime.onInstalled.addListener(async () => {
  const data = await storageGet(['prefs', 'rahgozarFastSetupV52']);
  if (!data.prefs) await storageSet({ prefs: DEFAULT_PREFS });
  if (!data.rahgozarFastSetupV52) {
    const prefs = { ...DEFAULT_PREFS, ...(data.prefs || {}), disableDnsPrefetch: false };
    await storageSet({ prefs, rahgozarFastSetupV52: true });
  }
});
