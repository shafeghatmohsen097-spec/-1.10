'use strict';

const $ = id => document.getElementById(id);
const messageEl = $('message');
const autoConnectBtn = $('autoConnectBtn');
const speedTestBtn = $('speedTestBtn');
const disconnectBtn = $('disconnectBtn');
let busy = false;
let canDisconnect = false;

function send(type, extra = {}) {
  return new Promise((resolve, reject) => {
    chrome.runtime.sendMessage({ type, ...extra }, response => {
      const error = chrome.runtime.lastError;
      if (error) reject(new Error(error.message));
      else if (!response?.ok) reject(new Error(response?.error || 'درخواست انجام نشد.'));
      else resolve(response);
    });
  });
}
function showMessage(text, isError = false) {
  messageEl.textContent = text || '';
  messageEl.classList.toggle('error', Boolean(isError));
}
function setBusy(value, label = 'در حال انجام…') {
  busy = value;
  for (const id of ['autoConnectBtn','speedTestBtn','connectManualBtn','saveProfileBtn','loadProfileBtn','deleteProfileBtn','connectBridgeBtn','savePrefsBtn']) $(id).disabled = value;
  disconnectBtn.disabled = value || !canDisconnect;
  $('statusDot').classList.toggle('busy', value);
  if (value) $('statusBadge').textContent = label;
}
function siteState(id, item) {
  const el = $(id);
  if (!item) { el.textContent = '—'; el.classList.remove('good', 'bad'); return; }
  if (item.reachable) {
    el.textContent = `تونل · ${item.status || 'HTTP'} · ${item.latencyMs ?? '—'}ms`;
    el.classList.add('good'); el.classList.remove('bad');
    return;
  }
  el.textContent = item.ok ? `وصل · ${item.latencyMs ?? '—'}ms` : 'ناموفق';
  el.classList.toggle('good', Boolean(item.ok));
  el.classList.toggle('bad', !item.ok);
}
function renderProxy(config) {
  if (!config) {
    $('serverAddress').textContent = 'هنوز سروری انتخاب نشده';
    $('latencyValue').textContent = '—';
    $('sourceTag').textContent = '—';
    $('serverCountry').textContent = '';
    $('serverSpeed').textContent = '';
    $('exitIp').textContent = '';
    siteState('youtubeValue', null);
    siteState('qwenValue', null);
    siteState('soraValue', null);
    return;
  }
  $('serverAddress').textContent = `${String(config.type || 'proxy').toUpperCase()} · ${config.host}:${config.port}`;
  $('latencyValue').textContent = config.latencyMs ? `${config.latencyMs} ms` : '—';
  $('sourceTag').textContent = config.source || 'دستی';
  $('serverCountry').textContent = [config.country || '', config.countryCode || '', config.city || ''].filter(Boolean).join(' · ');
  const down = config.sampleDownloadMbps == null ? 'سنجیده نشد' : `${config.sampleDownloadMbps} Mbps`;
  $('serverSpeed').textContent = `سرعت دانلود اندازه‌گیری‌شده: ${down}`;
  $('exitIp').textContent = config.exitIp ? `IP خروجی: ${config.exitIp}` : '';
  siteState('youtubeValue', config.youtube || null);
  siteState('qwenValue', config.qwen || null);
  siteState('soraValue', config.sora2 || null);
}
function renderProgress(progress) {
  $('progressTrack').hidden = false;
  $('progressText').hidden = false;
  const percent = progress.total ? Math.min(100, Math.round(progress.current / progress.total * 100)) : 8;
  $('progressBar').style.width = `${percent}%`;
  $('progressText').textContent = progress.working !== undefined
    ? `${progress.message} · ${progress.working} سرور پاسخ‌گو`
    : progress.message;
}
function hideProgress() {
  $('progressTrack').hidden = true;
  $('progressText').hidden = true;
  $('progressBar').style.width = '0';
}
function renderPrefs(prefs = {}) {
  $('countryFilter').value = prefs.country || '';
  $('autoStartup').checked = Boolean(prefs.autoConnectOnStartup);
  $('autoBridgeStartup').checked = Boolean(prefs.autoConnectBridge);
  $('autoFailover').checked = prefs.autoFailover !== false;
  $('killSwitch').checked = Boolean(prefs.killSwitch);
  $('privacyProtection').checked = prefs.protectWebRTC !== false;
  $('disableDnsPrefetch').checked = Boolean(prefs.disableDnsPrefetch);
}
function renderStatus(data) {
  const connected = Boolean(data.connected);
  $('statusDot').classList.toggle('on', connected);
  $('statusDot').classList.remove('busy');
  const blocked = data.scanState === 'blocked' && data.sessionActive;
  $('statusLabel').textContent = connected ? 'پروکسی مرورگر فعال است' : (blocked ? 'حالت محدودسازی فعال است' : 'پروکسی خاموش است');
  $('statusBadge').textContent = connected ? 'فعال' : (blocked ? 'محدود' : 'آماده');
  $('statusSub').textContent = connected
    ? 'مرورگر از سرور انتخاب‌شده عبور می‌کند؛ سرعت و پایداری به سرور بستگی دارد.'
    : (blocked ? 'سرور جایگزین پیدا نشد؛ برای بازیابی اینترنت، قطع اتصال را بزن.' : 'کشور را انتخاب کن یا یک سرور اختصاصی وارد کن.');
  canDisconnect = Boolean(connected || data.sessionActive);
  disconnectBtn.disabled = !canDisconnect || busy;
  renderProxy(data.proxyConfig);
  renderPrefs(data.prefs);
  if (data.scanProgress && ['testing', 'loading'].includes(data.scanState)) renderProgress(data.scanProgress);
  else hideProgress();
}
async function refresh() {
  try {
    const data = await send('STATUS');
    renderStatus(data);
    setBusy(['testing', 'loading'].includes(data.scanState));
  } catch (error) {
    $('statusLabel').textContent = 'وضعیت در دسترس نیست';
    $('statusSub').textContent = error.message;
    showMessage(error.message, true);
  }
}
async function persistUiPrefs() {
  const protect = $('privacyProtection').checked;
  const disableDnsPrefetch = $('disableDnsPrefetch').checked;
  const prefs = {
    country: $('countryFilter').value,
    autoConnectOnStartup: $('autoStartup').checked,
    autoConnectBridge: $('autoBridgeStartup').checked,
    autoFailover: $('autoFailover').checked,
    killSwitch: $('killSwitch').checked,
    protectWebRTC: protect,
    disableDnsPrefetch
  };
  return send('SAVE_PREFS', { prefs });
}
function manualConfig() {
  return {
    type: $('proxyType').value,
    host: $('host').value.trim(),
    port: $('port').value,
    username: $('username').value,
    password: $('password').value
  };
}
async function runAutoConnect() {
  if (busy) return;
  try { await persistUiPrefs(); } catch (error) { showMessage(error.message, true); return; }
  setBusy(true, 'در حال آزمایش');
  hideProgress();
  showMessage('در حال دریافت فهرست‌ها و آزمایش سرورها…');
  try {
    const result = await send('AUTO_CONNECT');
    renderProxy(result.proxyConfig);
    $('statusLabel').textContent = 'سرور پاسخ‌گو انتخاب شد';
    $('statusSub').textContent = `از ${result.tested} سرور، ${result.working} مورد پاسخ دادند.`;
    showMessage(result.message);
  } catch (error) {
    renderProxy(null);
    $('statusLabel').textContent = 'سرور قابل‌استفاده پیدا نشد';
    $('statusSub').textContent = 'اتصال قبلی بازگردانده شد یا حالت محدودسازی باقی ماند.';
    showMessage(error.message, true);
  } finally { setBusy(false); await refresh(); }
}
async function connectManual() {
  if (busy) return;
  setBusy(true, 'در حال اتصال');
  showMessage('در حال اعمال سرور…');
  try {
    const result = await send('CONNECT_MANUAL', { config: manualConfig() });
    showMessage(result.message);
  } catch (error) { showMessage(error.message, true); }
  finally { setBusy(false); await refresh(); }
}
async function refreshProfiles(selectedId = '') {
  try {
    const result = await send('GET_PROFILES');
    const select = $('profileSelect');
    select.replaceChildren(new Option('انتخاب پروفایل', ''));
    for (const profile of result.profiles || []) {
      select.add(new Option(`${profile.name} · ${profile.type.toUpperCase()} · ${profile.host}:${profile.port}`, profile.id));
    }
    if (selectedId) select.value = selectedId;
  } catch (error) { showMessage(error.message, true); }
}
async function loadProfile() {
  const id = $('profileSelect').value;
  if (!id) { showMessage('ابتدا یک پروفایل انتخاب کن.', true); return; }
  try {
    const result = await send('LOAD_PROFILE', { id });
    const p = result.profile;
    $('profileName').value = p.name || '';
    $('proxyType').value = p.type || 'http';
    $('host').value = p.host || '';
    $('port').value = p.port || '';
    $('username').value = p.username || '';
    $('password').value = p.password || '';
    $('savePassword').checked = Boolean(p.savePassword);
    showMessage('پروفایل بارگذاری شد.');
  } catch (error) { showMessage(error.message, true); }
}
async function saveProfile() {
  try {
    const profile = { name: $('profileName').value, ...manualConfig(), savePassword: $('savePassword').checked };
    const result = await send('SAVE_PROFILE', { profile });
    await refreshProfiles();
    showMessage(result.message);
  } catch (error) { showMessage(error.message, true); }
}
async function deleteProfile() {
  const id = $('profileSelect').value;
  if (!id) { showMessage('ابتدا پروفایل موردنظر را انتخاب کن.', true); return; }
  try {
    const result = await send('DELETE_PROFILE', { id });
    await refreshProfiles();
    showMessage(result.message);
  } catch (error) { showMessage(error.message, true); }
}

$('autoConnectBtn').addEventListener('click', runAutoConnect);
$('countryFilter').addEventListener('change', () => showMessage('فیلتر کشور تغییر کرد؛ برای اعمال، دوباره اتصال خودکار را اجرا کن.'));
$('savePrefsBtn').addEventListener('click', async () => {
  try { const result = await persistUiPrefs(); showMessage(result.message); }
  catch (error) { showMessage(error.message, true); }
});
$('speedTestBtn').addEventListener('click', async () => {
  if (busy) return;
  setBusy(true, 'تست سرعت');
  showMessage('در حال سنجش دانلود، آپلود و پینگ…');
  try {
    const result = await send('SPEED_TEST');
    $('downloadSpeed').textContent = result.downloadMbps ?? '—';
    $('uploadSpeed').textContent = result.uploadMbps ?? '—';
    $('pingSpeed').textContent = result.pingMs ?? '—';
    showMessage(result.message);
  } catch (error) { showMessage(`تست سرعت ناموفق بود: ${error.message}`, true); }
  finally { setBusy(false); await refresh(); }
});
$('disconnectBtn').addEventListener('click', async () => {
  if (busy) return;
  setBusy(true, 'در حال قطع');
  showMessage('در حال بازگرداندن تنظیمات قبلی مرورگر…');
  try { const result = await send('DISCONNECT'); showMessage(result.message); }
  catch (error) { showMessage(error.message, true); }
  finally { setBusy(false); await refresh(); }
});
$('connectManualBtn').addEventListener('click', connectManual);
$('saveProfileBtn').addEventListener('click', saveProfile);
$('loadProfileBtn').addEventListener('click', loadProfile);
$('deleteProfileBtn').addEventListener('click', deleteProfile);
$('openBridgeBtn').addEventListener('click', () => chrome.tabs.create({ url: 'http://127.0.0.1:17891/' }));
$('connectBridgeBtn').addEventListener('click', async () => {
  if (busy) return;
  setBusy(true, 'اتصال به پل محلی');
  $('bridgeStatus').textContent = 'در حال بررسی برنامهٔ همراه…';
  try {
    const result = await send('CONNECT_BRIDGE');
    $('bridgeStatus').textContent = 'پل محلی متصل شد؛ مسیر مرورگر از SOCKS5 همراه عبور می‌کند.';
    showMessage(result.message);
  } catch (error) {
    $('bridgeStatus').textContent = error.message;
    showMessage(error.message, true);
  } finally { setBusy(false); await refresh(); }
});
async function parseMtprotoUi() {
  return send('PARSE_MTPROTO', { link: $('mtprotoLink').value.trim() });
}
$('parseMtprotoBtn').addEventListener('click', async () => {
  try {
    const result = await parseMtprotoUi();
    $('mtprotoResult').textContent = `${result.message} · سرور ${result.server}:${result.port} · secret ${result.secretLength} نویسه`;
    $('mtprotoResult').classList.remove('error');
  } catch (error) { $('mtprotoResult').textContent = error.message; $('mtprotoResult').classList.add('error'); }
});
$('applyMtprotoBtn').addEventListener('click', async () => {
  try {
    const result = await parseMtprotoUi();
    chrome.tabs.create({ url: result.telegramUrl });
    $('mtprotoResult').textContent = 'صفحهٔ اعمال پروکسی تلگرام باز شد. در صورت درخواست، بازکردن Telegram را تأیید کن.';
    $('mtprotoResult').classList.remove('error');
  } catch (error) { $('mtprotoResult').textContent = error.message; $('mtprotoResult').classList.add('error'); }
});
async function refreshWireGuard() {
  try {
    const result = await send('WG_STATUS');
    const w = result.wireGuard;
    const pieces = [w.wireGuardInstalled ? 'WireGuard نصب است' : 'WireGuard نصب نیست', w.configImported ? 'فایل VPN وارد شده' : 'فایل VPN وارد نشده', w.running ? 'تونل روشن است' : (w.serviceInstalled ? 'سرویس نصب است اما خاموش است' : 'تونل خاموش است')];
    $('wgStatus').textContent = pieces.join(' · ');
    $('wgStartBtn').disabled = !w.wireGuardInstalled || !w.configImported || w.running;
    $('wgStopBtn').disabled = !w.serviceInstalled;
  } catch (error) {
    $('wgStatus').textContent = `برنامهٔ همراه در دسترس نیست: ${error.message}`;
    $('wgStartBtn').disabled = true;
    $('wgStopBtn').disabled = true;
  }
}
$('wgImportBtn').addEventListener('click', async () => {
  const file = $('wgConfigFile').files?.[0];
  if (!file) { $('wgStatus').textContent = 'ابتدا فایل .conf را انتخاب کن.'; return; }
  if (file.size > 64 * 1024) { $('wgStatus').textContent = 'فایل بیش از ۶۴ کیلوبایت است.'; return; }
  $('wgImportBtn').disabled = true;
  try {
    const config = await file.text();
    const result = await send('WG_IMPORT', { config });
    $('wgStatus').textContent = `${result.message} · ${result.path || ''}`;
    $('wgConfigFile').value = '';
    await refreshWireGuard();
  } catch (error) { $('wgStatus').textContent = error.message; }
  finally { $('wgImportBtn').disabled = false; }
});
$('wgStartBtn').addEventListener('click', async () => {
  $('wgStartBtn').disabled = true;
  $('wgStatus').textContent = 'در حال درخواست دسترسی مدیر ویندوز…';
  try { const result = await send('WG_START'); $('wgStatus').textContent = result.message; }
  catch (error) { $('wgStatus').textContent = error.message; }
  await refreshWireGuard();
});
$('wgStopBtn').addEventListener('click', async () => {
  $('wgStopBtn').disabled = true;
  $('wgStatus').textContent = 'در حال قطع تونل…';
  try { const result = await send('WG_STOP'); $('wgStatus').textContent = result.message; }
  catch (error) { $('wgStatus').textContent = error.message; }
  await refreshWireGuard();
});
$('wgRefreshBtn').addEventListener('click', refreshWireGuard);
$('testSoraBtn').addEventListener('click', async () => {
  $('testSoraBtn').disabled = true;
  $('soraValue').textContent = 'در حال آزمایش…';
  $('soraValue').classList.remove('good', 'bad');
  try {
    const result = await send('TEST_SORA2');
    siteState('soraValue', result.sora2);
    showMessage(result.message, !result.reachable);
    if (result.failoverAttempted) await refresh();
  } catch (error) {
    siteState('soraValue', { ok: false, reachable: false });
    showMessage(error.message, true);
  } finally { $('testSoraBtn').disabled = false; }
});
$('soraBtn').addEventListener('click', () => chrome.tabs.create({ url: 'https://sora2.run/' }));
$('youtubeBtn').addEventListener('click', () => chrome.tabs.create({ url: 'https://www.youtube.com/' }));
$('qwenBtn').addEventListener('click', () => chrome.tabs.create({ url: 'https://chat.qwen.ai/' }));
chrome.runtime.onMessage.addListener(event => {
  if (event?.event === 'SCAN_PROGRESS') {
    setBusy(true, 'در حال آزمایش'); renderProgress(event);
    $('statusLabel').textContent = 'در حال آزمایش سرورها'; $('statusSub').textContent = event.message || '';
  } else if (event?.event === 'AUTO_FAILOVER') showMessage(event.message || 'در حال تعویض خودکار سرور…');
  else if (event?.event === 'SCAN_DONE') { renderProxy(event.proxyConfig); showMessage('سرور جایگزین برقرار شد.'); setBusy(false); refresh(); }
  else if (event?.event === 'AUTO_FAILOVER_FAILED' || event?.event === 'STARTUP_CONNECT_FAILED') { showMessage(event.message || 'اتصال خودکار موفق نبود.', true); setBusy(false); refresh(); }
});

refresh();
refreshProfiles();
refreshWireGuard();
