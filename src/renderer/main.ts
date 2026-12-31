import {
  COMMON_TIMEZONE_PRESETS,
  LOCAL_PROXY_PRESETS,
  normalizeProxyInput,
} from "../shared/account-network";
import {
  buildQuotaHoverTooltip,
  buildRedactedDiagnostics,
  formatProxyCheckBadge,
  inferAccountLoginStage,
  type DiagnosticsErrorEntry,
  type ProxyCheckCacheEntry,
} from "../shared/diagnostics";
import { evaluateAccountQuota, formatRemainingExpiry } from "../shared/quota";
import {
  detectAccountRestrictionText,
  getFreshVerifiedExitInfo,
  isSafeLowFreqPresetActive,
  runAccountHygieneAudit,
  SAFE_LOW_FREQ_PRESET_PATCH,
  type RestrictedAccountMap,
} from "../shared/safety-hygiene";
import type {
  AppSettings,
  CredentialFillRule,
  ManagerSnapshot,
  MuseAccountRecord,
  ProxyTestResult,
} from "../shared/types";
import { createNativeMuseApi } from "./bridge";
import { BRAND_LOGO_SVG, ICO } from "./icons";

const api = createNativeMuseApi();

// ------------------------------------------------------------------ Storage Keys

const LS_RAIL_MODE = "muse_lite_sidebar_rail";
const LS_PROXY_CHECKS = "muse_proxy_checks_v1";
const LS_RESTRICTED = "muse_restricted_accounts_v1";
const LS_PIN_HASH = "muse_privacy_pin_hash_v1";

// ------------------------------------------------------------------ UI State

let snapshot: ManagerSnapshot | null = null;
let searchQuery = "";
let activeTagFilter = "";
let sidebarCollapsed = false;
let sidebarRailMode = localStorage.getItem(LS_RAIL_MODE) === "1";
let railHoverExpanded = false;
let splitSecondaryAccountId: string | null = null;
let splitRatio = 0.5;
let activeZoomPercent = 100;
let draggedAccountId: string | null = null;

const prevBotStates = new Map<string, string>();
const unreadAccountIds = new Set<string>();
const recentErrors: DiagnosticsErrorEntry[] = [];

let toastState: { text: string; isError: boolean } | null = null;
let toastTimer: number | null = null;

let appLocked = Boolean(localStorage.getItem(LS_PIN_HASH));
let lockError = "";
let showDefaultCredPass = false;
let credRulesDetailsOpen = false;
let aaAdvancedOpen = false;
let openCardMenuId: string | null = null;
let openCardMenuUp = false;

type SettingsTab = "automation" | "general" | "network" | "backup";
let activeSettingsTab: SettingsTab = "automation";

type ModalState =
  | {
      kind: "account";
      mode: "create" | "edit";
      accountId?: string;
      alias: string;
      email: string;
      note: string;
      tags: string;
      pinned: boolean;
      proxyUrl: string;
      timezone: string;
      cookieText: string;
      testingProxy: boolean;
      proxyTestResult: ProxyTestResult | null;
      saving: boolean;
    }
  | {
      kind: "copy_cookies";
      accountId: string;
      alias: string;
    }
  | {
      kind: "backup_passphrase";
      mode: "export" | "import";
      passphrase: string;
      busy: boolean;
      error: string;
    }
  | {
      kind: "pin_setup";
      pin: string;
      confirm: string;
      error: string;
    }
  | null;

let modal: ModalState = null;

// ------------------------------------------------------------------ Helpers

function esc(raw: unknown): string {
  return String(raw ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function loadJsonLS<T>(key: string, fallback: T): T {
  try {
    const raw = localStorage.getItem(key);
    return raw ? (JSON.parse(raw) as T) : fallback;
  } catch {
    return fallback;
  }
}

function saveJsonLS(key: string, value: unknown): void {
  try {
    localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // ignore quota errors
  }
}

function loadProxyChecks(): Record<string, ProxyCheckCacheEntry | undefined> {
  return loadJsonLS<Record<string, ProxyCheckCacheEntry | undefined>>(LS_PROXY_CHECKS, {});
}

function saveProxyCheck(accountId: string, entry: ProxyCheckCacheEntry): void {
  const all = loadProxyChecks();
  all[accountId] = entry;
  saveJsonLS(LS_PROXY_CHECKS, all);
}

function loadRestrictedAccounts(): RestrictedAccountMap {
  return loadJsonLS<RestrictedAccountMap>(LS_RESTRICTED, {});
}

function saveRestrictedAccounts(map: RestrictedAccountMap): void {
  saveJsonLS(LS_RESTRICTED, map);
}

async function sha256Hex(text: string): Promise<string> {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`muse-lite-pin:${text}`));
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function showToast(text: string, isError = false): void {
  toastState = { text, isError };
  if (toastTimer !== null) window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => {
    toastState = null;
    toastTimer = null;
    renderToastOnly();
  }, isError ? 5200 : 3800);
  renderToastOnly();
}

function recordRuntimeError(source: string, err: unknown): void {
  const message = err instanceof Error ? err.message : String(err);
  recentErrors.push({ atMs: Date.now(), source, message });
  if (recentErrors.length > 30) recentErrors.shift();
}

async function runAction<T>(fn: () => Promise<T>, opts?: { silentError?: boolean }): Promise<T | null> {
  try {
    const res = await fn();
    if (res && typeof res === "object" && "accounts" in (res as Record<string, unknown>)) {
      applySnapshot(res as unknown as ManagerSnapshot);
    }
    return res;
  } catch (err) {
    recordRuntimeError("action", err);
    if (!opts?.silentError) {
      showToast(err instanceof Error ? err.message : String(err), true);
    }
    return null;
  }
}

function applyTheme(): void {
  const pref = snapshot?.settings.theme ?? "system";
  const dark =
    pref === "dark" ||
    (pref === "system" && window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
  document.documentElement.dataset.theme = dark ? "dark" : "light";
}

function isDarkActive(): boolean {
  return document.documentElement.dataset.theme === "dark";
}

const AVATAR_GRADIENTS = [
  "linear-gradient(135deg, #2563eb, #60a5fa)",
  "linear-gradient(135deg, #059669, #34d399)",
  "linear-gradient(135deg, #7c3aed, #a78bfa)",
  "linear-gradient(135deg, #d97706, #fbbf24)",
  "linear-gradient(135deg, #e11d48, #fb7185)",
  "linear-gradient(135deg, #0891b2, #22d3ee)",
];

function avatarGradientFor(seed: string): string {
  let h = 0;
  for (let i = 0; i < seed.length; i++) h = (h * 31 + seed.charCodeAt(i)) >>> 0;
  return AVATAR_GRADIENTS[h % AVATAR_GRADIENTS.length];
}

function formatShortcutBadge(idx: number): string {
  if (idx < 9) return `⌘${idx + 1}`;
  if (idx === 9) return "⌘0";
  if (idx < 19) return `⌥⌘${idx - 9}`;
  if (idx === 19) return "⌥⌘0";
  return `#${idx + 1}`;
}

function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 B";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function getActiveAccount(): MuseAccountRecord | null {
  if (!snapshot?.activeAccountId) return null;
  return snapshot.accounts.find((a) => a.id === snapshot!.activeAccountId) ?? null;
}

function isSplitActive(): boolean {
  return Boolean(
    snapshot &&
      snapshot.activeSection === "accounts" &&
      splitSecondaryAccountId &&
      splitSecondaryAccountId !== snapshot.activeAccountId &&
      snapshot.accounts.some((a) => a.id === splitSecondaryAccountId)
  );
}

function syncNativeOverlayState(): void {
  void api.setModalOpen(Boolean(modal || appLocked));
}

function syncNativeSidebarLayout(): void {
  const showSidebar = snapshot?.activeSection === "accounts" && !sidebarCollapsed;
  void api.setSidebarCollapsed(!showSidebar);
  if (!showSidebar) return;
  const width = sidebarRailMode && !railHoverExpanded ? 64 : 256;
  void api.reportStageLayout({ sidebarWidth: width, railHoverExpanded });
}

window.__museCollapseRailIfHoverExpanded = () => {
  if (sidebarRailMode && railHoverExpanded) {
    railHoverExpanded = false;
    openCardMenuId = null;
    const el = document.querySelector(".sidebar");
    el?.classList.remove("rail-hover-open");
    syncNativeSidebarLayout();
  }
};

function setModal(next: ModalState): void {
  modal = next;
  syncNativeOverlayState();
  render();
}

function applySnapshot(next: ManagerSnapshot): void {
  const prevNotice = snapshot?.notice;
  // Detect background working -> idle for unread red dot
  for (const bs of next.accountBotStates || []) {
    const prev = prevBotStates.get(bs.accountId);
    if (prev === "working" && bs.status === "idle" && bs.accountId !== next.activeAccountId && bs.accountId !== splitSecondaryAccountId) {
      unreadAccountIds.add(bs.accountId);
    }
    prevBotStates.set(bs.accountId, bs.status);
  }
  if (next.activeAccountId) unreadAccountIds.delete(next.activeAccountId);
  if (splitSecondaryAccountId) unreadAccountIds.delete(splitSecondaryAccountId);

  // Detect restriction notices passively from accountErrors
  const restricted = loadRestrictedAccounts();
  let restrictedChanged = false;
  for (const err of next.accountErrors || []) {
    const hit = detectAccountRestrictionText(err.message);
    if (hit.restricted && !restricted[err.accountId]) {
      restricted[err.accountId] = { sinceMs: Date.now(), reason: hit.reasonZh || err.message };
      restrictedChanged = true;
    }
  }
  if (restrictedChanged) saveRestrictedAccounts(restricted);

  if (splitSecondaryAccountId && !next.accounts.some((a) => a.id === splitSecondaryAccountId)) {
    splitSecondaryAccountId = null;
  }

  snapshot = next;
  applyTheme();
  if (next.notice && next.notice !== prevNotice) {
    showToast(next.notice, false);
  }
  syncNativeSidebarLayout();
  render();
}

// ------------------------------------------------------------------ Conflict Detection

function computeProxyConflicts(accounts: MuseAccountRecord[], mode: AppSettings["proxyConflictAlertMode"]): Map<string, string> {
  const map = new Map<string, string>();
  if (mode === "off") return map;
  const checks = loadProxyChecks();
  const byIp = new Map<string, MuseAccountRecord[]>();
  const byUrl = new Map<string, MuseAccountRecord[]>();

  for (const acc of accounts) {
    const norm = normalizeProxyInput(acc.proxyUrl || "");
    if (!norm) continue;
    const list = byUrl.get(norm) ?? [];
    list.push(acc);
    byUrl.set(norm, list);

    const fresh = getFreshVerifiedExitInfo(checks[acc.id], norm);
    if (fresh?.exitIp) {
      const ipList = byIp.get(fresh.exitIp) ?? [];
      ipList.push(acc);
      byIp.set(fresh.exitIp, ipList);
    }
  }

  for (const [ip, group] of byIp.entries()) {
    if (group.length < 2) continue;
    for (const acc of group) {
      const others = group.filter((x) => x.id !== acc.id).map((x) => x.alias).join("、");
      map.set(acc.id, `与「${others}」共用出口 IP（${ip}）`);
    }
  }
  for (const [, group] of byUrl.entries()) {
    if (group.length < 2) continue;
    for (const acc of group) {
      if (map.has(acc.id)) continue;
      const others = group.filter((x) => x.id !== acc.id).map((x) => x.alias).join("、");
      map.set(acc.id, `与「${others}」共用同一代理地址`);
    }
  }
  return map;
}

// ------------------------------------------------------------------ Rendering

function renderTopbar(): string {
  if (!snapshot) return "";
  const sec = snapshot.activeSection;
  const splitOn = isSplitActive();
  const hasPin = Boolean(localStorage.getItem(LS_PIN_HASH));
  const dark = isDarkActive();

  return `
    <header class="topbar" id="topbar">
      <div class="topbar-left">
        ${
          sec === "accounts"
            ? `<button type="button" class="top-icon-btn ${sidebarRailMode ? "active" : ""}" id="btn-toggle-rail" data-no-drag="1" title="${sidebarCollapsed ? "展开账号栏" : sidebarRailMode ? "展开为宽栏（Option+点击完全隐藏）" : "收起为窄轨（Option+点击完全隐藏）"}">${ICO.sidebar}</button>`
            : ""
        }
        <div class="brand-pill">
          <span class="brand-mark">${BRAND_LOGO_SVG}</span>
          <span class="brand-name">Muse</span>
        </div>
        <nav class="nav-seg" data-no-drag="1">
          <button type="button" class="nav-pill ${sec === "accounts" ? "active" : ""}" data-nav="accounts">账号</button>
          <button type="button" class="nav-pill ${sec === "settings" ? "active" : ""}" data-nav="settings">设置</button>
        </nav>
      </div>
      <div class="topbar-right" data-no-drag="1">
        ${
          sec === "accounts" && snapshot.accounts.length > 1
            ? `<button type="button" class="top-icon-btn ${splitOn ? "active" : ""}" id="btn-toggle-split" title="双号分屏对比（⌘⇧\\）">${ICO.columns}</button>`
            : ""
        }
        ${
          hasPin
            ? `<button type="button" class="top-icon-btn" id="btn-lock-now" title="锁定应用">${ICO.lock}</button>`
            : ""
        }
        <button type="button" class="top-icon-btn" id="btn-toggle-theme" title="切换浅色 / 深色主题">${dark ? ICO.sun : ICO.moon}</button>
        <div class="top-divider"></div>
        <button type="button" class="btn sm primary" id="btn-add-account">${ICO.plus} 添加账号</button>
      </div>
    </header>
  `;
}

function renderSidebar(): string {
  if (!snapshot || snapshot.activeSection !== "accounts") return "";
  const st = snapshot.settings;
  const warmSet = new Set(snapshot.warmAccountIds);
  const syncSet = new Set(snapshot.syncingAccountIds);
  const errMap = new Map(snapshot.accountErrors.map((e) => [e.accountId, e.message]));
  const botMap = new Map(snapshot.accountBotStates.map((b) => [b.accountId, b]));
  const proxyChecks = loadProxyChecks();
  const restrictedMap = loadRestrictedAccounts();
  const conflicts = computeProxyConflicts(snapshot.accounts, st.proxyConflictAlertMode);

  const allTags = Array.from(new Set(snapshot.accounts.flatMap((a) => a.tags || [])));
  const q = searchQuery.trim().toLowerCase();

  const ordered = [
    ...snapshot.accounts.filter((a) => a.pinned),
    ...snapshot.accounts.filter((a) => !a.pinned),
  ];
  const filtered = ordered.filter((acc) => {
    if (activeTagFilter && !(acc.tags || []).includes(activeTagFilter)) return false;
    if (!q) return true;
    return [acc.alias, acc.email || "", acc.note || "", ...(acc.tags || [])].some((s) => s.toLowerCase().includes(q));
  });

  const indexById = new Map(snapshot.accounts.map((a, i) => [a.id, i]));
  const railCls = sidebarCollapsed
    ? "collapsed"
    : sidebarRailMode
      ? (railHoverExpanded ? "rail rail-hover-open" : "rail")
      : "";

  const cardsHtml = filtered
    .map((acc) => {
      const idx = indexById.get(acc.id) ?? 0;
      const isActive = acc.id === snapshot!.activeAccountId;
      const isSecondary = acc.id === splitSecondaryAccountId;
      const isMenuOpen = openCardMenuId === acc.id;
      const isWarm = warmSet.has(acc.id);
      const isSyncing = syncSet.has(acc.id);
      const errMsg = errMap.get(acc.id) || "";
      const bot = botMap.get(acc.id);
      const botStatus = bot?.status ?? "idle";
      const hasUnread = unreadAccountIds.has(acc.id);
      const restricted = restrictedMap[acc.id];
      const conflictMsg = conflicts.get(acc.id);

      const dotCls =
        acc.authState === "logged_out"
          ? "logged_out"
          : botStatus === "needs_auth"
            ? "needs_auth"
            : botStatus === "working"
              ? "working"
              : isWarm
                ? "warm"
                : "";

      const grad = avatarGradientFor(acc.alias || acc.id);
      const initial = (acc.alias || "M").trim().slice(0, 1).toUpperCase();
      const shortcut = formatShortcutBadge(idx);

      const normProxy = normalizeProxyInput(acc.proxyUrl || "");
      const chk = proxyChecks[acc.id];
      const proxyBadge = normProxy && chk && chk.proxyKey === normProxy ? formatProxyCheckBadge(chk) : null;
      const exp = acc.authState !== "logged_out" && (acc.cookieExpiresAtMs || acc.cookieSessionOnly)
        ? formatRemainingExpiry(acc.cookieExpiresAtMs, acc.cookieSessionOnly)
        : null;

      const stage = inferAccountLoginStage({
        authState: acc.authState,
        errorMessage: errMsg,
        proxyCheckOk: proxyBadge ? !proxyBadge.label.includes("不可用") : null,
        hasProxy: Boolean(normProxy),
        isWarm,
      });

      let quotaHtml = "";
      if (st.enableQuotaProbe && acc.authState !== "logged_out") {
        const d = acc.quotaDetail;
        const usedPct =
          typeof d?.planUsedPercent === "number"
            ? d.planUsedPercent
            : typeof acc.quotaPercent === "number"
              ? Math.max(0, Math.min(100, 100 - acc.quotaPercent))
              : null;
        const valText = isSyncing ? "同步中…" : d?.planValue || acc.quotaText || "未同步";
        const qEval = evaluateAccountQuota(acc);
        const fillCls = qEval.depleted ? "danger" : !qEval.stickyOk ? "warn" : "";
        const hoverTip = buildQuotaHoverTooltip(acc);
        quotaHtml = `
          <div class="quota-bar-wrap rail-hide" title="${esc(hoverTip)}">
            <div class="quota-bar-head">
              <span>${esc(d?.planLabel || "额度")}</span>
              <span>${esc(valText)}</span>
            </div>
            ${
              usedPct !== null
                ? `<div class="quota-track"><div class="quota-fill ${fillCls}" style="width:${Math.max(2, Math.min(100, usedPct))}%"></div></div>`
                : ""
            }
          </div>
        `;
      }

      const badges: string[] = [];
      if (isSecondary) badges.push(`<span class="mini-pill ok">右屏</span>`);
      if (botStatus === "needs_auth") badges.push(`<span class="mini-pill warn">待确认</span>`);
      else if (botStatus === "working") badges.push(`<span class="mini-pill ok">生成中</span>`);
      else if (stage === "proxy_error") badges.push(`<span class="mini-pill danger">代理异常</span>`);
      else if (acc.authState === "logged_out") badges.push(`<span class="mini-pill danger">未登录</span>`);

      if (bot?.autoApproveCount && bot.autoApproveCount > 0) {
        badges.push(`<span class="mini-pill ok" title="本会话已自动审批工具权限次数">同意 ×${bot.autoApproveCount}</span>`);
      }
      if (bot?.autoCredCount && bot.autoCredCount > 0) {
        badges.push(`<span class="mini-pill ok" title="本会话已自动填充安全存储次数">填密 ×${bot.autoCredCount}</span>`);
      }
      if (normProxy) {
        const cls = conflictMsg ? (st.proxyConflictAlertMode === "strict" ? "danger" : "warn") : "";
        const label = proxyBadge ? proxyBadge.label : normProxy.replace(/^https?:\/\/|^socks5h?:\/\//i, "").replace(/^[^@]+@/, "");
        const title = conflictMsg || proxyBadge?.title || normProxy;
        badges.push(`<span class="mini-pill ${cls}" title="${esc(title)}">${ICO.globe} ${esc(label)}</span>`);
      }
      if (exp && (exp.tone === "warn" || exp.tone === "danger")) {
        badges.push(`<span class="mini-pill ${exp.tone}" title="登录 Cookie 有效期">${esc(exp.text)}</span>`);
      }
      if (restricted) {
        badges.push(`<button type="button" class="mini-pill danger" data-clear-restricted="${esc(acc.id)}" title="${esc(restricted.reason)}（点击清除提醒）">受限 ×</button>`);
      }
      for (const tg of acc.tags || []) {
        badges.push(`<span class="mini-pill">#${esc(tg)}</span>`);
      }

      const subtitle = acc.email || acc.note || (acc.authState === "authenticated" ? "已登录" : "待登录");
      const canSplitThis = snapshot!.accounts.length > 1 && !isActive;

      const popoverHtml = isMenuOpen
        ? `
          <div class="acc-popover ${openCardMenuUp ? "open-up" : ""}" data-card-popover="1">
            <button type="button" class="acc-pop-item" data-pin-acc="${esc(acc.id)}">${ICO.pin}<span>${acc.pinned ? "取消置顶" : "置顶账号"}</span></button>
            ${
              canSplitThis
                ? `<button type="button" class="acc-pop-item" data-split-acc="${esc(acc.id)}">${ICO.columns}<span>${isSecondary ? "关闭右屏对比" : "在右屏分屏对比"}</span></button>`
                : ""
            }
            <button type="button" class="acc-pop-item" data-edit-acc="${esc(acc.id)}">${ICO.sliders}<span>账号与代理设置</span></button>
            <button type="button" class="acc-pop-item" data-copy-cookie="${esc(acc.id)}">${ICO.cookie}<span>复制 Cookie</span></button>
            <button type="button" class="acc-pop-item" data-meta-center="${esc(acc.id)}">${ICO.mail}<span>校准 Meta 邮箱</span></button>
            <div class="acc-pop-sep"></div>
            <button type="button" class="acc-pop-item danger" data-clear-acc="${esc(acc.id)}">${ICO.logout}<span>清空会话重新登录</span></button>
            <button type="button" class="acc-pop-item danger" data-del-acc="${esc(acc.id)}">${ICO.trash}<span>删除账号</span></button>
          </div>
        `
        : "";

      return `
        <div class="acc-card ${isActive ? "active" : ""} ${isMenuOpen ? "menu-open" : ""}" data-acc-id="${esc(acc.id)}" draggable="true" title="${esc(acc.alias)}${acc.email ? ` · ${acc.email}` : ""}${acc.timezone ? ` · ${acc.timezone}` : ""}">
          <div class="acc-row-top">
            <div class="acc-avatar-wrap">
              <div class="acc-avatar ${acc.avatarUrl ? "has-photo" : ""}" style="${acc.avatarUrl ? "" : `background:${grad}`}">
                ${acc.avatarUrl ? `<img src="${esc(acc.avatarUrl)}" alt="" draggable="false" />` : esc(initial)}
              </div>
              <span class="status-dot ${dotCls}"></span>
              ${hasUnread ? `<span class="unread-dot" title="后台有新完成回复"></span>` : ""}
            </div>
            <div class="acc-meta rail-hide">
              <div class="acc-name-line">
                ${acc.pinned ? `<span class="acc-pin-dot" title="已置顶"></span>` : ""}
                <span class="acc-alias">${esc(acc.alias)}</span>
                <span class="acc-shortcut">${esc(shortcut)}</span>
              </div>
              <div class="acc-email">${esc(subtitle)}</div>
            </div>
          </div>
          <div class="acc-hover-ops rail-hide">
            <button type="button" class="icon-op" data-edit-acc="${esc(acc.id)}" title="编辑账号 / 代理">${ICO.sliders}</button>
            <button type="button" class="icon-op ${isMenuOpen ? "active" : ""}" data-toggle-menu="${esc(acc.id)}" title="更多操作">${ICO.more}</button>
          </div>
          ${popoverHtml}
          ${badges.length > 0 ? `<div class="acc-badges rail-hide">${badges.join("")}</div>` : ""}
          ${quotaHtml}
        </div>
      `;
    })
    .join("");

  const downloads = snapshot.downloads || [];
  const dlHtml =
    downloads.length > 0
      ? `
        <div class="dl-tray rail-hide">
          <div class="sidebar-foot-row">
            <strong style="font-size:11px;color:var(--text-main)">下载 (${downloads.length})</strong>
            <button type="button" class="btn xs ghost" id="btn-clear-dls">清除</button>
          </div>
          ${downloads
            .slice(0, 3)
            .map((d) => {
              const pct = d.totalBytes > 0 ? Math.min(100, Math.round((d.receivedBytes / d.totalBytes) * 100)) : 0;
              return `
                <div class="dl-item">
                  <span class="dl-name" title="${esc(d.path)}">${esc(d.filename)}</span>
                  ${
                    d.status === "downloading"
                      ? `<span class="badge">${d.totalBytes > 0 ? `${pct}%` : formatBytes(d.receivedBytes)}</span>
                         <button type="button" class="icon-op danger" data-cancel-dl="${esc(d.id)}" title="取消">${ICO.close}</button>`
                      : d.status === "done"
                        ? `<button type="button" class="btn xs" data-reveal-dl="${esc(d.path)}">访达</button>`
                        : `<span class="badge danger">失败</span>`
                  }
                </div>
              `;
            })
            .join("")}
        </div>
      `
      : "";

  const autoOn = st.autoApprove || st.autoFillCreds;
  const autoLabel =
    st.autoApprove && st.autoFillCreds
      ? "自动审批 · 填密"
      : st.autoApprove
        ? "自动审批"
        : st.autoFillCreds
          ? "自动填密"
          : "自动化关";

  return `
    <aside class="sidebar ${railCls}" id="sidebar">
      <div class="sidebar-head">
        <div class="sidebar-search-row rail-hide">
          <div class="search-wrap">
            ${ICO.search}
            <input id="acc-search" class="input" value="${esc(searchQuery)}" placeholder="搜索账号…" />
          </div>
          ${
            st.enableQuotaProbe
              ? `<button type="button" class="icon-op" id="btn-sync-all-quota" title="同步全部账号额度">${ICO.refresh}</button>`
              : ""
          }
        </div>
        ${
          allTags.length > 0
            ? `<div class="tag-filter-row rail-hide">
                <button type="button" class="tag-chip ${activeTagFilter === "" ? "active" : ""}" data-tag-filter="">全部</button>
                ${allTags
                  .map((tg) => `<button type="button" class="tag-chip ${activeTagFilter === tg ? "active" : ""}" data-tag-filter="${esc(tg)}">#${esc(tg)}</button>`)
                  .join("")}
              </div>`
            : ""
        }
      </div>
      <div class="account-list" id="account-list">
        ${cardsHtml || `<div class="hint-text rail-hide" style="text-align:center;padding:28px 10px">${snapshot.accounts.length === 0 ? "点击右上角「添加账号」开始" : "无匹配账号"}</div>`}
      </div>
      <div class="sidebar-foot">
        ${dlHtml}
        <div class="sidebar-foot-row rail-hide">
          <span class="inline-row" style="gap:4px">
            <span>预热 ${snapshot.warmAccountIds.length}/${snapshot.accounts.length}</span>
            ${
              snapshot.warmAccountIds.length > 1
                ? `<button type="button" class="foot-link-btn" id="btn-foot-free-mem" title="释放后台空闲容器内存">释放</button>`
                : ""
            }
          </span>
          <button type="button" class="foot-link-btn" id="btn-foot-automation" title="前往「设置 → 自动化」">
            <span class="foot-dot ${autoOn ? "on" : ""}"></span>
            <span>${autoLabel}</span>
          </button>
        </div>
      </div>
    </aside>
  `;
}

function renderAccountsStage(): string {
  if (!snapshot) return "";
  const acc = getActiveAccount();
  if (!acc) {
    return `
      <main class="stage dotted">
        <div class="empty-onboarding">
          <div class="brand-mark" style="width:42px;height:42px;margin:0 auto">${BRAND_LOGO_SVG}</div>
          <h2>Muse Switcher Lite</h2>
          <p>极简 macOS 多账号隔离工作台：独立 WebKit 容器、独立代理与时区、工具审批与安全存储自动填充。</p>
          <div class="empty-actions">
            <button type="button" class="btn primary" id="btn-empty-add">${ICO.plus} 添加账号</button>
            <button type="button" class="btn" id="btn-empty-import">${ICO.upload} 导入备份</button>
          </div>
        </div>
      </main>
    `;
  }

  const st = snapshot.settings;
  const bot = snapshot.accountBotStates.find((b) => b.accountId === acc.id);
  const grad = avatarGradientFor(acc.alias || acc.id);
  const initial = (acc.alias || "M").trim().slice(0, 1).toUpperCase();
  const splitOn = isSplitActive();

  let splitHtml = "";
  if (splitOn && splitSecondaryAccountId) {
    const secAcc = snapshot.accounts.find((a) => a.id === splitSecondaryAccountId);
    if (secAcc) {
      const pct = (Math.max(0.28, Math.min(0.72, splitRatio)) * 100).toFixed(2);
      const secGrad = avatarGradientFor(secAcc.alias || secAcc.id);
      const secInitial = (secAcc.alias || "M").trim().slice(0, 1).toUpperCase();
      const others = snapshot.accounts
        .filter((a) => a.id !== acc.id)
        .map((a) => `<option value="${esc(a.id)}" ${a.id === secAcc.id ? "selected" : ""}>${esc(a.alias)}</option>`)
        .join("");
      splitHtml = `
        <div class="split-stage-shell" id="split-stage-shell">
          <div class="split-header-bar" style="grid-template-columns:calc(${pct}% - 2.5px) 5px 1fr">
            <div class="split-pane-head">
              <div class="acc-avatar ${acc.avatarUrl ? "has-photo" : ""}" style="width:17px;height:17px;border-radius:5px;font-size:10px;${acc.avatarUrl ? "" : `background:${grad}`}">
                ${acc.avatarUrl ? `<img src="${esc(acc.avatarUrl)}" alt="" />` : esc(initial)}
              </div>
              <span class="split-pane-name">${esc(acc.alias)}</span>
              <span class="split-pane-tag">左屏</span>
            </div>
            <div class="split-header-cap" data-split-drag="1" title="拖动调整比例 · 双击复位"></div>
            <div class="split-pane-head">
              <div class="acc-avatar ${secAcc.avatarUrl ? "has-photo" : ""}" style="width:17px;height:17px;border-radius:5px;font-size:10px;${secAcc.avatarUrl ? "" : `background:${secGrad}`}">
                ${secAcc.avatarUrl ? `<img src="${esc(secAcc.avatarUrl)}" alt="" />` : esc(secInitial)}
              </div>
              <select id="split-secondary-select" class="select split-pane-select">${others}</select>
              <span class="split-pane-tag secondary">右屏</span>
              <div style="flex:1"></div>
              <button type="button" class="icon-op" id="btn-split-swap" title="互换左右账号">${ICO.swap}</button>
              <button type="button" class="icon-op" id="btn-split-close" title="退出分屏">${ICO.close}</button>
            </div>
          </div>
          <div class="split-divider-track">
            <div class="split-divider" data-split-drag="1" style="left:calc(${pct}% - 2.5px)" title="拖动调整比例 · 双击复位"></div>
          </div>
        </div>
      `;
    }
  }

  const quotaPill =
    st.enableQuotaProbe && acc.authState !== "logged_out"
      ? `<button type="button" class="badge muted clickable" id="btn-refresh-cur-quota" title="${esc(buildQuotaHoverTooltip(acc))}\n\n点击立即同步额度">${esc(acc.quotaDetail?.planValue || acc.quotaText || "同步额度")}</button>`
      : "";

  const zoomPill =
    activeZoomPercent !== 100
      ? `<button type="button" class="badge muted clickable mono" id="btn-zoom-reset" title="点击复位 100%（⌘+ / ⌘- 缩放）">${activeZoomPercent}%</button>`
      : "";

  return `
    <main class="stage">
      <div class="subbar">
        <button type="button" class="icon-op" id="btn-nav-back" title="后退">${ICO.arrowLeft}</button>
        <button type="button" class="icon-op" id="btn-nav-forward" title="前进">${ICO.arrowRight}</button>
        <button type="button" class="icon-op" id="btn-nav-reload" title="刷新当前页">${ICO.refresh}</button>
        <button type="button" class="icon-op" id="btn-nav-home" title="回到 Muse 首页">${ICO.home}</button>
        <div class="top-divider"></div>
        <div class="subbar-acc-info">
          <div class="acc-avatar ${acc.avatarUrl ? "has-photo" : ""}" style="width:20px;height:20px;border-radius:6px;font-size:10.5px;${acc.avatarUrl ? "" : `background:${grad}`}">
            ${acc.avatarUrl ? `<img src="${esc(acc.avatarUrl)}" alt="" />` : esc(initial)}
          </div>
          <span class="subbar-acc-name" title="${esc(acc.email || acc.alias)}">${esc(acc.alias)}</span>
          ${bot?.status === "needs_auth" ? `<span class="badge warn">待确认</span>` : ""}
          ${bot?.autoApproveCount ? `<span class="badge ok">同意 ×${bot.autoApproveCount}</span>` : ""}
          ${bot?.autoCredCount ? `<span class="badge ok">填密 ×${bot.autoCredCount}</span>` : ""}
        </div>
        <div class="spacer"></div>
        ${quotaPill}
        ${zoomPill}
        <button type="button" class="icon-op" id="btn-copy-url" title="复制当前页面链接">${ICO.link}</button>
        <button type="button" class="icon-op" data-edit-acc="${esc(acc.id)}" title="账号与代理设置">${ICO.sliders}</button>
      </div>
      ${splitHtml || `<div class="stage-placeholder">正在加载「${esc(acc.alias)}」…</div>`}
    </main>
  `;
}

function renderSettingsStage(): string {
  if (!snapshot) return "";
  const st = snapshot.settings;
  const hasPin = Boolean(localStorage.getItem(LS_PIN_HASH));
  const safeActive = isSafeLowFreqPresetActive(st);
  const autoActive = st.autoApprove || st.autoFillCreds;

  const navItems: { id: SettingsTab; label: string; icon: string; dot?: boolean }[] = [
    { id: "automation", label: "自动化", icon: ICO.zap, dot: autoActive },
    { id: "general", label: "常规与界面", icon: ICO.sliders },
    { id: "network", label: "网络与性能", icon: ICO.shield },
    { id: "backup", label: "备份与安全", icon: ICO.lock },
  ];

  let contentHtml = "";

  if (activeSettingsTab === "automation") {
    contentHtml = `
      <div class="settings-header">
        <h2>自动化</h2>
        <p>减少重复手动点击，支持前台与后台挂机账号。</p>
      </div>

      <div class="panel-card">
        <div class="panel-card-title">
          <span class="panel-card-title-left">${ICO.zap} 工具权限自动审批</span>
          <input type="checkbox" class="switch" id="set-auto-approve" ${st.autoApprove ? "checked" : ""} />
        </div>
        <div class="toggle-row ${st.autoApprove ? "" : "dimmed"}">
          <div>
            <strong>审批偏好</strong>
            <small>同时出现单次与永久选项时的默认点击策略（始终拦截退出、支付、改密等高危操作）。</small>
          </div>
          <select id="set-auto-approve-always" class="select">
            <option value="single" ${!st.autoApprovePreferAlways ? "selected" : ""}>优先「允许一次」</option>
            <option value="always" ${st.autoApprovePreferAlways ? "selected" : ""}>优先「总是允许」</option>
          </select>
        </div>
        <div class="toggle-row ${st.autoApprove ? "" : "dimmed"}">
          <div>
            <strong>自动允许全部工具与联网权限</strong>
            <small>跳过常规命令关键词过滤，依然保留高危底线拦截。</small>
          </div>
          <input type="checkbox" class="switch" id="set-auto-approve-all" ${st.autoApproveAllPermissions ? "checked" : ""} />
        </div>
        <details class="disclosure" id="aa-advanced-details" ${aaAdvancedOpen ? "open" : ""}>
          <summary>${ICO.chevronRight}<span>高级参数（冷却时间与自定义拦截词）</span></summary>
          <div class="disclosure-body">
            <div class="inline-row">
              <input id="set-aa-cooldown" class="input mono" type="number" min="1200" max="60000" value="${st.autoApproveCooldownMs}" style="width:110px" title="冷却毫秒（最低 1200）" />
              <input id="set-aa-danger" class="input" value="${esc(st.autoApproveExtraDanger)}" placeholder="额外拦截词（逗号分隔，如 drop table, 生产环境）" style="flex:1;min-width:200px" />
              <button type="button" class="btn sm primary" id="btn-save-aa-extra">保存</button>
            </div>
          </div>
        </details>
      </div>

      <div class="panel-card">
        <div class="panel-card-title">
          <span class="panel-card-title-left">
            ${ICO.key} 安全存储自动填充
            ${st.autoFillCredsPassword ? `<span class="badge ok">已配置</span>` : `<span class="badge warn">未填密码</span>`}
          </span>
          <input type="checkbox" class="switch" id="set-autofill-creds" ${st.autoFillCreds ? "checked" : ""} />
        </div>
        <div class="toggle-row" style="align-items:flex-end">
          <div style="flex:1">
            <strong>默认登录账号与密码</strong>
            <small>Muse 弹出安全存储卡片时自动填入；仅存本机 0600 文件，自动跳过验证码与 Meta 登录页。</small>
            <div class="inline-row" style="margin-top:8px">
              <input id="set-cred-user" class="input" value="${esc(st.autoFillCredsUsername || "")}" placeholder="账号 / 邮箱" autocomplete="off" style="flex:1;min-width:170px" />
              <div class="pass-input-wrap">
                <input id="set-cred-pass" class="input" type="${showDefaultCredPass ? "text" : "password"}" value="${esc(st.autoFillCredsPassword || "")}" placeholder="密码" autocomplete="new-password" />
                <button type="button" class="pass-eye-btn" id="btn-toggle-cred-pass" title="${showDefaultCredPass ? "隐藏密码" : "显示密码"}">${showDefaultCredPass ? ICO.eyeOff : ICO.eye}</button>
              </div>
              <button type="button" class="btn sm primary" id="btn-save-cred-default">保存</button>
            </div>
          </div>
        </div>
        <div class="toggle-row ${st.autoFillCreds ? "" : "dimmed"}">
          <div>
            <strong>同时勾选「保存到安全凭证存储库」</strong>
            <small>记住该站点凭证，避免下次重复询问。</small>
          </div>
          <input type="checkbox" class="switch" id="set-cred-save-store" ${st.autoFillCredsSaveToStore ? "checked" : ""} />
        </div>
        <div class="toggle-row ${st.autoFillCreds ? "" : "dimmed"}">
          <div>
            <strong>自动点击「保存并继续」提交</strong>
            <small>关闭后仅预填账密，由你手动确认提交。</small>
          </div>
          <input type="checkbox" class="switch" id="set-cred-auto-submit" ${st.autoFillCredsAutoSubmit ? "checked" : ""} />
        </div>
        <div class="toggle-row ${st.autoFillCreds && st.autoFillCredsAutoSubmit ? "" : "dimmed"}">
          <div>
            <strong>后台静默完成</strong>
            <small>不弹新窗口抢焦点，在同账号隔离容器中静默提交。</small>
          </div>
          <input type="checkbox" class="switch" id="set-cred-silent" ${st.autoFillCredsSilent ? "checked" : ""} ${st.autoFillCredsAutoSubmit ? "" : "disabled"} />
        </div>
        <details class="disclosure" id="cred-rules-details" ${credRulesDetailsOpen || (st.autoFillCredsRules && st.autoFillCredsRules.length > 0) ? "open" : ""}>
          <summary>${ICO.chevronRight}<span>按站点域名覆盖（可选 · ${(st.autoFillCredsRules || []).length} 条）</span></summary>
          <div class="disclosure-body">
            ${
              (st.autoFillCredsRules || []).length > 0
                ? `<div class="cred-rules-list">
                    ${(st.autoFillCredsRules || [])
                      .map(
                        (r) => `
                          <div class="cred-rule-row">
                            <span class="cred-rule-domain mono">${esc(r.domainPattern)}</span>
                            <span class="cred-rule-meta">${esc(r.username || "(仅密码)")} · ${"•".repeat(Math.min(10, Math.max(4, (r.password || "").length)))}</span>
                            <button type="button" class="icon-op danger" data-del-cred-rule="${esc(r.id)}" title="删除">${ICO.trash}</button>
                          </div>
                        `
                      )
                      .join("")}
                  </div>`
                : ""
            }
            <div class="cred-rule-add">
              <input id="new-cred-rule-domain" class="input mono" placeholder="域名（如 example.com）" style="width:160px" />
              <input id="new-cred-rule-user" class="input" placeholder="账号 / 邮箱" style="flex:1;min-width:130px" />
              <input id="new-cred-rule-pass" class="input" type="password" placeholder="密码" style="width:135px" />
              <button type="button" class="btn sm" id="btn-add-cred-rule">${ICO.plus} 添加</button>
            </div>
          </div>
        </details>
      </div>
    `;
  } else if (activeSettingsTab === "general") {
    contentHtml = `
      <div class="settings-header">
        <h2>常规与界面</h2>
        <p>外观主题、额度探测开关、通知与下载目录。</p>
      </div>

      <div class="panel-card">
        <div class="toggle-row">
          <div>
            <strong>外观主题</strong>
            <small>跟随 macOS 外观或手动指定浅色 / 深色。</small>
          </div>
          <select id="set-theme" class="select">
            <option value="system" ${st.theme === "system" ? "selected" : ""}>跟随系统</option>
            <option value="light" ${st.theme === "light" ? "selected" : ""}>浅色</option>
            <option value="dark" ${st.theme === "dark" ? "selected" : ""}>深色</option>
          </select>
        </div>
        <div class="toggle-row">
          <div>
            <strong>关闭窗口时最小化到菜单栏托盘</strong>
            <small>后台保持挂机自动审批与快速唤出。</small>
          </div>
          <input type="checkbox" class="switch" id="set-min-tray" ${st.minimizeToTray ? "checked" : ""} />
        </div>
        <div class="toggle-row">
          <div>
            <strong>macOS 桌面通知</strong>
            <small>后台账号回复完成或待确认时提醒。</small>
          </div>
          <div class="inline-row">
            <button type="button" class="btn sm" id="btn-test-notify">测试</button>
            <input type="checkbox" class="switch" id="set-desktop-notify" ${st.desktopNotifications ? "checked" : ""} />
          </div>
        </div>
      </div>

      <div class="panel-card">
        <div class="panel-card-title">
          <span class="panel-card-title-left">${ICO.sparkles} 单号额度显示</span>
          <input type="checkbox" class="switch" id="set-quota-probe" ${st.enableQuotaProbe ? "checked" : ""} />
        </div>
        <div class="toggle-row">
          <div>
            <strong>探测与自动同步间隔</strong>
            <small>关闭上方开关将彻底移除网页抓包钩子，切换为零侵入纯切号模式。</small>
          </div>
          <select id="set-sync-interval" class="select" ${st.enableQuotaProbe ? "" : "disabled"}>
            ${[0, 5, 15, 30, 60]
              .map((m) => `<option value="${m}" ${st.silentSyncIntervalMins === m ? "selected" : ""}>${m === 0 ? "仅手动" : `每 ${m} 分钟`}</option>`)
              .join("")}
          </select>
        </div>
      </div>

      <div class="panel-card">
        <div class="toggle-row" style="align-items:flex-end">
          <div style="flex:1">
            <strong>下载保存目录</strong>
            <small>留空默认保存到系统 ~/Downloads。</small>
            <div class="inline-row" style="margin-top:8px">
              <input id="set-dl-dir" class="input mono" value="${esc(st.downloadDir)}" placeholder="默认 ~/Downloads" style="flex:1" />
              <button type="button" class="btn sm" id="btn-pick-dl-dir">选择</button>
              <button type="button" class="btn sm primary" id="btn-save-dl-dir">保存</button>
            </div>
          </div>
        </div>
      </div>
    `;
  } else if (activeSettingsTab === "network") {
    const findings = runAccountHygieneAudit({
      accounts: snapshot.accounts,
      settings: st,
      proxyChecks: loadProxyChecks(),
      restrictedAccounts: loadRestrictedAccounts(),
    });
    const findingsHtml =
      findings.length === 0
        ? `<div class="hygiene-ok">当前配置卫生良好，未发现同 IP、时区冲突或高频预热风险。</div>`
        : `<div class="hygiene-list">
            ${findings
              .map(
                (f) => `
                  <div class="hygiene-item sev-${f.severity}">
                    <div class="hygiene-item-title">${esc(f.titleZh)}</div>
                    <div class="hygiene-item-detail">${esc(f.detailZh)}</div>
                  </div>
                `
              )
              .join("")}
          </div>`;

    contentHtml = `
      <div class="settings-header">
        <h2>网络与性能</h2>
        <p>控制多号预热上限、内存回收与本地网络隔离检查。</p>
      </div>

      <div class="panel-card">
        <div class="toggle-row">
          <div>
            <strong>后台静默休眠与内存回收</strong>
            <small>自动回收超过 4 分钟空闲的后台 WebView（不影响登录态）。</small>
          </div>
          <div class="inline-row">
            <button type="button" class="btn sm" id="btn-settings-free-mem">立即释放</button>
            <input type="checkbox" class="switch" id="set-pause-bg" ${st.pauseBackgroundConnections ? "checked" : ""} />
          </div>
        </div>
        <div class="toggle-row">
          <div>
            <strong>同网络最大预热账号数</strong>
            <small>共用同一代理或直连的账号同时保活上限；独立代理不受限。</small>
          </div>
          <select id="set-warm-limit" class="select">
            ${[
              { v: 1, label: "仅当前 1 个" },
              { v: 2, label: "最多 2 个（推荐）" },
              { v: 3, label: "最多 3 个" },
              { v: 8, label: "最多 8 个" },
            ]
              .map((o) => {
                const cur = st.isolateSameProxyKeepAlive ? 1 : (st.sameProxyWarmLimit ?? 2);
                const matched = cur === o.v || (o.v === 8 && cur > 3);
                return `<option value="${o.v}" ${matched ? "selected" : ""}>${o.label}</option>`;
              })
              .join("")}
          </select>
        </div>
        <div class="toggle-row">
          <div>
            <strong>同出口 IP / 同代理告警</strong>
            <small>检测到多号复用相同出口 IP 时的提示级别。</small>
          </div>
          <select id="set-proxy-alert" class="select">
            <option value="soft" ${st.proxyConflictAlertMode === "soft" ? "selected" : ""}>软提醒</option>
            <option value="strict" ${st.proxyConflictAlertMode === "strict" ? "selected" : ""}>强警示</option>
            <option value="off" ${st.proxyConflictAlertMode === "off" ? "selected" : ""}>关闭</option>
          </select>
        </div>
      </div>

      <div class="panel-card">
        <div class="panel-card-title">
          <span class="panel-card-title-left">${ICO.shield} 账号安全体检 ${safeActive ? `<span class="badge ok">稳妥档</span>` : ""}</span>
          <button type="button" class="btn sm ${safeActive ? "" : "primary"}" id="btn-apply-safe-preset" ${safeActive ? "disabled" : ""}>${safeActive ? "已启用稳妥档" : "一键稳妥低频"}</button>
        </div>
        ${findingsHtml}
      </div>
    `;
  } else {
    contentHtml = `
      <div class="settings-header">
        <h2>备份与安全</h2>
        <p>端到端加密迁移、隐私锁与本机数据目录。</p>
      </div>

      <div class="panel-card">
        <div class="toggle-row">
          <div>
            <strong>本地加密备份（.musebackup）</strong>
            <small>AES-256-GCM 加密导出全部账号配置与会话 Cookie，兼容原版备份文件。</small>
          </div>
          <div class="inline-row">
            <button type="button" class="btn sm primary" id="btn-export-backup">${ICO.download} 导出</button>
            <button type="button" class="btn sm" id="btn-import-backup">${ICO.upload} 导入</button>
          </div>
        </div>
        <div class="toggle-row">
          <div>
            <strong>应用隐私锁（PIN 码） ${hasPin ? `<span class="badge ok">已开启</span>` : ""}</strong>
            <small>仅以 SHA-256 摘要保存在本机，打开或点击锁图标时需验证。</small>
          </div>
          <div class="inline-row">
            <button type="button" class="btn sm" id="btn-setup-pin">${hasPin ? "修改 PIN" : "设置 PIN"}</button>
            ${hasPin ? `<button type="button" class="btn sm danger" id="btn-clear-pin">关闭</button>` : ""}
          </div>
        </div>
      </div>

      <div class="panel-card">
        <div class="toggle-row">
          <div>
            <strong>本地数据目录</strong>
            <small class="mono">${esc(snapshot.userDataDir)}</small>
          </div>
          <div class="inline-row">
            <button type="button" class="btn sm" id="btn-open-data-dir">访达打开</button>
            <button type="button" class="btn sm" id="btn-copy-diag">复制脱敏诊断</button>
          </div>
        </div>
      </div>
    `;
  }

  return `
    <main class="stage">
      <div class="settings-shell">
        <aside class="settings-nav">
          <div class="settings-nav-label">偏好设置</div>
          ${navItems
            .map(
              (item) => `
                <button type="button" class="settings-tab ${activeSettingsTab === item.id ? "active" : ""}" data-settings-tab="${item.id}">
                  ${item.icon}
                  <span>${item.label}</span>
                  ${item.dot ? `<span class="tab-dot"></span>` : ""}
                </button>
              `
            )
            .join("")}
        </aside>
        <div class="settings-scroll">
          <div class="settings-wrap">
            ${contentHtml}
          </div>
        </div>
      </div>
    </main>
  `;
}

function renderModal(): string {
  if (!modal) return "";

  if (modal.kind === "account") {
    const m = modal;
    const isEdit = m.mode === "edit";
    const tzOptions = COMMON_TIMEZONE_PRESETS.map(
      (z) => `<option value="${esc(z.value)}" ${z.value === m.timezone ? "selected" : ""}>${esc(z.labelZh)}</option>`
    ).join("");
    const hasCustomTz = m.timezone && !COMMON_TIMEZONE_PRESETS.some((z) => z.value === m.timezone);

    return `
      <div class="modal-backdrop" id="modal-backdrop">
        <div class="modal-box">
          <div class="modal-head">
            <span>${isEdit ? "编辑账号配置" : "添加 Muse 账号"}</span>
            <button type="button" class="icon-op" id="btn-close-modal">${ICO.close}</button>
          </div>
          <div class="modal-body">
            <div class="field">
              <label>账号名称（留空自动识别邮箱）</label>
              <input id="m-acc-alias" class="input" value="${esc(m.alias)}" placeholder="例如：主力号 / 备用号 2" />
            </div>
            ${
              isEdit
                ? `<div class="field">
                    <label>登录邮箱（可选，手动修改后会锁定不被覆盖；留空恢复自动识别）</label>
                    <input id="m-acc-email" class="input" value="${esc(m.email)}" placeholder="name@example.com" />
                  </div>`
                : ""
            }
            <div class="field">
              <label>备注与标签</label>
              <div class="inline-row">
                <input id="m-acc-note" class="input" value="${esc(m.note)}" placeholder="备注说明（可选）" style="flex:1" />
                <input id="m-acc-tags" class="input" value="${esc(m.tags)}" placeholder="标签（逗号分隔）" style="width:170px" />
              </div>
            </div>
            <div class="field">
              <label>独立代理（留空直连系统网络）</label>
              <div class="inline-row">
                <input id="m-acc-proxy" class="input mono" value="${esc(m.proxyUrl)}" placeholder="http://127.0.0.1:7890 或 socks5://127.0.0.1:7890" style="flex:1" />
                <button type="button" class="btn sm" id="btn-test-proxy" ${m.testingProxy ? "disabled" : ""}>${m.testingProxy ? "测速中…" : "测速 & 查 IP"}</button>
              </div>
              <div class="inline-row" style="margin-top:4px">
                <select id="m-acc-proxy-preset" class="select" style="font-size:11.5px;height:26px">
                  <option value="">快速填入常用本机代理…</option>
                  ${LOCAL_PROXY_PRESETS.map((p) => `<option value="${esc(p.url)}">${esc(p.labelZh)}</option>`).join("")}
                </select>
                <span class="hint-text">支持粘贴 <code class="mono">host:port</code> 自动补全</span>
              </div>
              ${
                m.proxyTestResult
                  ? `<div class="hint-text" style="margin-top:4px;color:${m.proxyTestResult.ok ? "var(--online)" : "var(--danger)"}">
                      ${esc(m.proxyTestResult.message)}${m.proxyTestResult.exitIp ? ` · 出口 IP: ${esc(m.proxyTestResult.exitIp)}${m.proxyTestResult.exitCountry ? ` (${esc(m.proxyTestResult.exitCountry)})` : ""}` : ""}
                    </div>`
                  : ""
              }
            </div>
            <div class="field">
              <label>自定义时区（与代理地区匹配更稳妥）</label>
              <select id="m-acc-tz" class="select" style="width:100%">
                ${tzOptions}
                ${hasCustomTz ? `<option value="${esc(m.timezone)}" selected>${esc(m.timezone)}</option>` : ""}
              </select>
            </div>
            <div class="field">
              <label>${isEdit ? "导入新 Cookie（留空则保留现有会话）" : "粘贴 Cookie 免登录（可选，支持 JSON / cookies.txt / Cookie 请求头）"}</label>
              <textarea id="m-acc-cookie" class="textarea mono" rows="4" placeholder="留空创建后直接在右侧登录；或粘贴已导出的 Muse / Meta Cookie">${esc(m.cookieText)}</textarea>
            </div>
          </div>
          <div class="modal-foot">
            <label class="inline-row" style="margin-right:auto;font-size:12.5px;cursor:pointer">
              <input type="checkbox" id="m-acc-pinned" ${m.pinned ? "checked" : ""} /> 置顶此账号
            </label>
            <button type="button" class="btn" id="btn-cancel-modal">取消</button>
            <button type="button" class="btn primary" id="btn-save-acc" ${m.saving ? "disabled" : ""}>${m.saving ? "保存中…" : isEdit ? "保存修改" : "创建账号"}</button>
          </div>
        </div>
      </div>
    `;
  }

  if (modal.kind === "copy_cookies") {
    return `
      <div class="modal-backdrop" id="modal-backdrop">
        <div class="modal-box" style="max-width:400px">
          <div class="modal-head">
            <span>复制 Cookie · ${esc(modal.alias)}</span>
            <button type="button" class="icon-op" id="btn-close-modal">${ICO.close}</button>
          </div>
          <div class="modal-body" style="display:flex;flex-direction:column;gap:8px">
            <p class="hint-text">从该账号的独立 WKWebsiteDataStore 容器导出 Muse / Meta 域名 Cookie 到剪贴板：</p>
            <button type="button" class="btn primary" data-do-copy-cookie="netscape">复制为 Netscape cookies.txt（推荐）</button>
            <button type="button" class="btn" data-do-copy-cookie="json">复制为 JSON 数组（Cookie-Editor 兼容）</button>
            <button type="button" class="btn" data-do-copy-cookie="header">复制为 HTTP Cookie 请求头</button>
          </div>
        </div>
      </div>
    `;
  }

  if (modal.kind === "backup_passphrase") {
    const isExp = modal.mode === "export";
    return `
      <div class="modal-backdrop" id="modal-backdrop">
        <div class="modal-box" style="max-width:420px">
          <div class="modal-head">
            <span>${isExp ? "导出本地加密备份 (.musebackup)" : "导入本地加密备份 (.musebackup)"}</span>
            <button type="button" class="icon-op" id="btn-close-modal">${ICO.close}</button>
          </div>
          <div class="modal-body">
            <div class="field">
              <label>${isExp ? "设置加密口令（至少 4 位，换机导入时需使用同一口令）" : "输入该备份文件的解密口令"}</label>
              <input id="m-backup-pass" class="input" type="password" value="${esc(modal.passphrase)}" placeholder="至少 4 位字符" />
              ${modal.error ? `<span class="hint-text" style="color:var(--danger)">${esc(modal.error)}</span>` : ""}
            </div>
          </div>
          <div class="modal-foot">
            <button type="button" class="btn" id="btn-cancel-modal">取消</button>
            <button type="button" class="btn primary" id="btn-submit-backup" ${modal.busy ? "disabled" : ""}>${modal.busy ? "处理中…" : isExp ? "选择保存位置" : "选择备份文件"}</button>
          </div>
        </div>
      </div>
    `;
  }

  if (modal.kind === "pin_setup") {
    return `
      <div class="modal-backdrop" id="modal-backdrop">
        <div class="modal-box" style="max-width:380px">
          <div class="modal-head">
            <span>设置应用隐私锁 PIN</span>
            <button type="button" class="icon-op" id="btn-close-modal">${ICO.close}</button>
          </div>
          <div class="modal-body">
            <div class="field">
              <label>输入新 PIN（4~16 位数字或字母）</label>
              <input id="m-pin-1" class="input" type="password" value="${esc(modal.pin)}" placeholder="输入 PIN" />
            </div>
            <div class="field">
              <label>再次确认 PIN</label>
              <input id="m-pin-2" class="input" type="password" value="${esc(modal.confirm)}" placeholder="再次输入 PIN" />
              ${modal.error ? `<span class="hint-text" style="color:var(--danger)">${esc(modal.error)}</span>` : ""}
            </div>
          </div>
          <div class="modal-foot">
            <button type="button" class="btn" id="btn-cancel-modal">取消</button>
            <button type="button" class="btn primary" id="btn-submit-pin">保存 PIN</button>
          </div>
        </div>
      </div>
    `;
  }

  return "";
}

function renderLockScreen(): string {
  if (!appLocked) return "";
  return `
    <div class="lock-screen">
      <div class="lock-card">
        <div class="brand-mark" style="width:44px;height:44px;margin:0 auto">${BRAND_LOGO_SVG}</div>
        <h3>Muse Switcher Lite 已锁定</h3>
        <p>请输入隐私锁 PIN 码以解锁多账号工作台</p>
        <div class="field">
          <input id="unlock-pin-input" class="input" type="password" placeholder="输入 PIN 码后按回车" autofocus />
          ${lockError ? `<span class="hint-text" style="color:var(--danger)">${esc(lockError)}</span>` : ""}
        </div>
        <button type="button" class="btn primary" id="btn-unlock-pin" style="width:100%;margin-top:8px">解锁</button>
      </div>
    </div>
  `;
}

function renderToastHtml(): string {
  if (!toastState) return "";
  return `<div class="toast-bar ${toastState.isError ? "err" : ""}" id="toast-bar"><span>${esc(toastState.text)}</span></div>`;
}

function renderToastOnly(): void {
  const prev = document.getElementById("toast-bar");
  if (prev) prev.remove();
  if (toastState) {
    document.body.insertAdjacentHTML("beforeend", renderToastHtml());
  }
}

function render(): void {
  const root = document.getElementById("app");
  if (!root) return;
  if (!snapshot) {
    root.innerHTML = `<div class="stage-placeholder" style="height:100vh">正在加载 Muse Switcher Lite…</div>`;
    return;
  }

  const stageHtml = snapshot.activeSection === "settings" ? renderSettingsStage() : renderAccountsStage();
  root.innerHTML = `
    <div class="app-frame">
      ${renderTopbar()}
      <div class="workspace">
        ${renderSidebar()}
        ${stageHtml}
      </div>
    </div>
    ${renderModal()}
    ${renderLockScreen()}
  `;
  renderToastOnly();
  bindEvents();
}

// ------------------------------------------------------------------ Event Binding

function openCreateAccountModal(): void {
  setModal({
    kind: "account",
    mode: "create",
    alias: "",
    email: "",
    note: "",
    tags: "",
    pinned: false,
    proxyUrl: "",
    timezone: "",
    cookieText: "",
    testingProxy: false,
    proxyTestResult: null,
    saving: false,
  });
}

function openEditAccountModal(acc: MuseAccountRecord): void {
  setModal({
    kind: "account",
    mode: "edit",
    accountId: acc.id,
    alias: acc.alias,
    email: acc.email || "",
    note: acc.note || "",
    tags: (acc.tags || []).join(", "),
    pinned: Boolean(acc.pinned),
    proxyUrl: acc.proxyUrl || "",
    timezone: acc.timezone || "",
    cookieText: "",
    testingProxy: false,
    proxyTestResult: null,
    saving: false,
  });
}

function bindEvents(): void {
  // Topbar drag & double-click zoom
  const topbar = document.getElementById("topbar");
  if (topbar) {
    topbar.addEventListener("mousedown", (e) => {
      const target = e.target as HTMLElement | null;
      if (!target || target.closest("button, input, select, a, [data-no-drag]")) return;
      if (e.button === 0) void api.startWindowDrag();
    });
    topbar.addEventListener("dblclick", (e) => {
      const target = e.target as HTMLElement | null;
      if (!target || target.closest("button, input, select, a, [data-no-drag]")) return;
      void api.toggleWindowZoom();
    });
  }

  // Nav pills
  document.querySelectorAll<HTMLElement>("[data-nav]").forEach((el) => {
    el.addEventListener("click", () => {
      openCardMenuId = null;
      const sec = el.dataset.nav === "settings" ? "settings" : "accounts";
      void runAction(() => api.setSection(sec));
    });
  });

  // Settings category tabs
  document.querySelectorAll<HTMLElement>("[data-settings-tab]").forEach((el) => {
    el.addEventListener("click", () => {
      const next = el.dataset.settingsTab as SettingsTab | undefined;
      if (next && next !== activeSettingsTab) {
        activeSettingsTab = next;
        render();
      }
    });
  });

  // Rail / collapse toggle
  document.getElementById("btn-toggle-rail")?.addEventListener("click", (e) => {
    if ((e as MouseEvent).altKey) {
      sidebarCollapsed = !sidebarCollapsed;
      railHoverExpanded = false;
    } else if (sidebarCollapsed) {
      sidebarCollapsed = false;
      sidebarRailMode = false;
      localStorage.setItem(LS_RAIL_MODE, "0");
    } else {
      sidebarRailMode = !sidebarRailMode;
      railHoverExpanded = false;
      localStorage.setItem(LS_RAIL_MODE, sidebarRailMode ? "1" : "0");
    }
    syncNativeSidebarLayout();
    render();
  });

  // Rail hover expand
  const sidebarEl = document.getElementById("sidebar");
  if (sidebarEl && sidebarRailMode && !sidebarCollapsed) {
    sidebarEl.addEventListener("mouseenter", () => {
      if (!sidebarRailMode || railHoverExpanded) return;
      railHoverExpanded = true;
      sidebarEl.classList.add("rail-hover-open");
      syncNativeSidebarLayout();
    });
    sidebarEl.addEventListener("mouseleave", () => {
      if (!sidebarRailMode || !railHoverExpanded) return;
      railHoverExpanded = false;
      sidebarEl.classList.remove("rail-hover-open");
      syncNativeSidebarLayout();
    });
  }

  // Topbar actions
  document.getElementById("btn-add-account")?.addEventListener("click", openCreateAccountModal);
  document.getElementById("btn-empty-add")?.addEventListener("click", openCreateAccountModal);
  document.getElementById("btn-empty-import")?.addEventListener("click", () => {
    setModal({ kind: "backup_passphrase", mode: "import", passphrase: "", busy: false, error: "" });
  });

  document.getElementById("btn-toggle-theme")?.addEventListener("click", () => {
    const next = isDarkActive() ? "light" : "dark";
    void runAction(() => api.updateSettings({ theme: next }));
  });

  document.getElementById("btn-foot-free-mem")?.addEventListener("click", async () => {
    const res = await runAction(() => api.freeBackgroundMemory());
    if (res) showToast(`已释放 ${res.freed} 个后台空闲容器内存（当前预热 ${res.warmCount} 个）`);
  });

  document.getElementById("btn-foot-automation")?.addEventListener("click", () => {
    openCardMenuId = null;
    activeSettingsTab = "automation";
    void runAction(() => api.setSection("settings"));
  });

  document.getElementById("btn-lock-now")?.addEventListener("click", () => {
    appLocked = true;
    lockError = "";
    syncNativeOverlayState();
    render();
  });

  document.getElementById("btn-toggle-split")?.addEventListener("click", async () => {
    if (!snapshot || snapshot.accounts.length < 2) return;
    if (isSplitActive()) {
      splitSecondaryAccountId = null;
      await runAction(() => api.setSplitView(null));
      render();
    } else {
      const other = snapshot.accounts.find((a) => a.id !== snapshot!.activeAccountId);
      if (!other) return;
      splitSecondaryAccountId = other.id;
      await runAction(() => api.setSplitView(other.id, splitRatio));
      render();
    }
  });

  // Sidebar search & tags
  const searchEl = document.getElementById("acc-search") as HTMLInputElement | null;
  if (searchEl) {
    searchEl.addEventListener("input", () => {
      searchQuery = searchEl.value;
      const pos = searchEl.selectionStart ?? searchQuery.length;
      render();
      const nextEl = document.getElementById("acc-search") as HTMLInputElement | null;
      if (nextEl) {
        nextEl.focus();
        nextEl.setSelectionRange(pos, pos);
      }
    });
  }
  document.querySelectorAll<HTMLElement>("[data-tag-filter]").forEach((el) => {
    el.addEventListener("click", () => {
      activeTagFilter = el.dataset.tagFilter ?? "";
      render();
    });
  });
  document.getElementById("btn-sync-all-quota")?.addEventListener("click", () => {
    void runAction(() => api.refreshAccountQuota());
  });

  // Account card click & drag reorder
  document.querySelectorAll<HTMLElement>(".acc-card[data-acc-id]").forEach((card) => {
    const accId = card.dataset.accId!;
    card.addEventListener("click", (e) => {
      const t = e.target as HTMLElement | null;
      if (t?.closest("button") || t?.closest("[data-card-popover]")) return;
      openCardMenuId = null;
      unreadAccountIds.delete(accId);
      void runAction(() => api.selectAccount(accId));
    });
    card.addEventListener("dragstart", () => {
      openCardMenuId = null;
      draggedAccountId = accId;
      card.classList.add("dragging");
    });
    card.addEventListener("dragend", () => {
      draggedAccountId = null;
      card.classList.remove("dragging");
      document.querySelectorAll(".acc-card.drag-over").forEach((el) => el.classList.remove("drag-over"));
    });
    card.addEventListener("dragover", (e) => {
      if (!draggedAccountId || draggedAccountId === accId) return;
      e.preventDefault();
      card.classList.add("drag-over");
    });
    card.addEventListener("dragleave", () => card.classList.remove("drag-over"));
    card.addEventListener("drop", (e) => {
      e.preventDefault();
      card.classList.remove("drag-over");
      if (!draggedAccountId || draggedAccountId === accId || !snapshot) return;
      const ids = snapshot.accounts.map((a) => a.id);
      const from = ids.indexOf(draggedAccountId);
      const to = ids.indexOf(accId);
      if (from < 0 || to < 0) return;
      ids.splice(from, 1);
      ids.splice(to, 0, draggedAccountId);
      void runAction(() => api.reorderAccounts(ids));
    });
  });

  // Account card popover toggle
  document.querySelectorAll<HTMLElement>("[data-toggle-menu]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const accId = btn.dataset.toggleMenu!;
      if (openCardMenuId === accId) {
        openCardMenuId = null;
      } else {
        openCardMenuId = accId;
        const rect = btn.getBoundingClientRect();
        openCardMenuUp = window.innerHeight - rect.bottom < 250;
      }
      render();
    });
  });

  // Account card quick / popover action buttons
  document.querySelectorAll<HTMLElement>("[data-pin-acc]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      void runAction(() => api.togglePinAccount(btn.dataset.pinAcc!));
    });
  });
  document.querySelectorAll<HTMLElement>("[data-split-acc]").forEach((btn) => {
    btn.addEventListener("click", async (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      const targetId = btn.dataset.splitAcc!;
      if (splitSecondaryAccountId === targetId) {
        splitSecondaryAccountId = null;
        await runAction(() => api.setSplitView(null));
      } else {
        splitSecondaryAccountId = targetId;
        await runAction(() => api.setSplitView(targetId, splitRatio));
      }
      render();
    });
  });
  document.querySelectorAll<HTMLElement>("[data-edit-acc]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      const acc = snapshot?.accounts.find((a) => a.id === btn.dataset.editAcc);
      if (acc) openEditAccountModal(acc);
    });
  });
  document.querySelectorAll<HTMLElement>("[data-copy-cookie]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      const acc = snapshot?.accounts.find((a) => a.id === btn.dataset.copyCookie);
      if (acc) setModal({ kind: "copy_cookies", accountId: acc.id, alias: acc.alias });
    });
  });
  document.querySelectorAll<HTMLElement>("[data-meta-center]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      void runAction(() => api.openMetaAccountCenter(btn.dataset.metaCenter!));
    });
  });
  document.querySelectorAll<HTMLElement>("[data-clear-acc]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      const acc = snapshot?.accounts.find((a) => a.id === btn.dataset.clearAcc);
      if (!acc || !window.confirm(`确认清空「${acc.alias}」的登录会话与 Cookie 吗？`)) return;
      void runAction(() => api.clearAccountSession(acc.id));
    });
  });
  document.querySelectorAll<HTMLElement>("[data-del-acc]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      openCardMenuId = null;
      const acc = snapshot?.accounts.find((a) => a.id === btn.dataset.delAcc);
      if (!acc || !window.confirm(`确认永久删除账号「${acc.alias}」及其隔离容器数据吗？`)) return;
      void runAction(() => api.deleteAccount(acc.id));
    });
  });
  document.querySelectorAll<HTMLElement>("[data-clear-restricted]").forEach((btn) => {
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const map = loadRestrictedAccounts();
      delete map[btn.dataset.clearRestricted!];
      saveRestrictedAccounts(map);
      render();
    });
  });

  // Downloads tray buttons
  document.getElementById("btn-clear-dls")?.addEventListener("click", () => void runAction(() => api.clearFinishedDownloads()));
  document.querySelectorAll<HTMLElement>("[data-cancel-dl]").forEach((btn) => {
    btn.addEventListener("click", () => void runAction(() => api.cancelDownload(btn.dataset.cancelDl!)));
  });
  document.querySelectorAll<HTMLElement>("[data-reveal-dl]").forEach((btn) => {
    btn.addEventListener("click", () => void api.revealDownload(btn.dataset.revealDl));
  });

  // Stage Subbar controls
  document.getElementById("btn-nav-back")?.addEventListener("click", () => void api.navigateActiveMuse("back"));
  document.getElementById("btn-nav-forward")?.addEventListener("click", () => void api.navigateActiveMuse("forward"));
  document.getElementById("btn-nav-home")?.addEventListener("click", () => void api.navigateActiveMuse("home"));
  document.getElementById("btn-nav-reload")?.addEventListener("click", () => void api.reloadActiveMuse());
  document.getElementById("btn-copy-url")?.addEventListener("click", () => void runAction(() => api.copyActiveMuseUrl(true)));
  document.getElementById("btn-refresh-cur-quota")?.addEventListener("click", () => {
    if (snapshot?.activeAccountId) void runAction(() => api.refreshAccountQuota(snapshot!.activeAccountId!));
  });
  document.getElementById("btn-zoom-reset")?.addEventListener("click", async () => {
    const r = await runAction(() => api.setActiveMuseZoom(0));
    if (r) { activeZoomPercent = r.zoomPercent; render(); }
  });

  // Split view controls
  document.getElementById("split-secondary-select")?.addEventListener("change", async (e) => {
    const nextId = (e.target as HTMLSelectElement).value;
    splitSecondaryAccountId = nextId;
    await runAction(() => api.setSplitView(nextId, splitRatio));
    render();
  });
  document.getElementById("btn-split-swap")?.addEventListener("click", async () => {
    if (!snapshot?.activeAccountId || !splitSecondaryAccountId) return;
    const prevLeft = snapshot.activeAccountId;
    const prevRight = splitSecondaryAccountId;
    splitSecondaryAccountId = prevLeft;
    await runAction(() => api.selectAccount(prevRight));
    await runAction(() => api.setSplitView(prevLeft, splitRatio));
    render();
  });
  document.getElementById("btn-split-close")?.addEventListener("click", async () => {
    splitSecondaryAccountId = null;
    await runAction(() => api.setSplitView(null));
    render();
  });
  document.querySelectorAll<HTMLElement>("[data-split-drag]").forEach((handle) => {
    handle.addEventListener("dblclick", async () => {
      splitRatio = 0.5;
      if (splitSecondaryAccountId) await runAction(() => api.setSplitView(splitSecondaryAccountId, splitRatio));
      render();
    });
    handle.addEventListener("mousedown", (ev) => {
      ev.preventDefault();
      const shell = document.getElementById("split-stage-shell");
      if (!shell) return;
      const rect = shell.getBoundingClientRect();
      const onMove = (me: MouseEvent) => {
        const next = Math.max(0.28, Math.min(0.72, (me.clientX - rect.left) / Math.max(1, rect.width)));
        splitRatio = next;
        if (splitSecondaryAccountId) void api.setSplitView(splitSecondaryAccountId, splitRatio);
      };
      const onUp = () => {
        window.removeEventListener("mousemove", onMove);
        window.removeEventListener("mouseup", onUp);
        render();
      };
      window.addEventListener("mousemove", onMove);
      window.addEventListener("mouseup", onUp);
    });
  });

  // Settings controls
  document.getElementById("set-auto-approve")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ autoApprove: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("set-auto-approve-always")?.addEventListener("change", (e) => {
    const val = (e.target as HTMLSelectElement).value === "always";
    void runAction(() => api.updateSettings({ autoApprovePreferAlways: val }));
  });
  document.getElementById("set-auto-approve-all")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ autoApproveAllPermissions: (e.target as HTMLInputElement).checked }));
  });
  const aaDetailsEl = document.getElementById("aa-advanced-details") as HTMLDetailsElement | null;
  aaDetailsEl?.addEventListener("toggle", () => {
    aaAdvancedOpen = aaDetailsEl.open;
  });
  document.getElementById("btn-save-aa-extra")?.addEventListener("click", async () => {
    const cd = Number((document.getElementById("set-aa-cooldown") as HTMLInputElement)?.value || 4000);
    const danger = (document.getElementById("set-aa-danger") as HTMLInputElement)?.value || "";
    const res = await runAction(() =>
      api.updateSettings({ autoApproveCooldownMs: Math.max(1200, cd), autoApproveExtraDanger: danger })
    );
    if (res) showToast("已保存自动审批高级参数");
  });

  // Secure Storage credential autofill settings
  document.getElementById("set-autofill-creds")?.addEventListener("change", async (e) => {
    const checked = (e.target as HTMLInputElement).checked;
    const userVal = ((document.getElementById("set-cred-user") as HTMLInputElement)?.value || "").trim();
    const passVal = (document.getElementById("set-cred-pass") as HTMLInputElement)?.value || "";
    const patch: Partial<AppSettings> = { autoFillCreds: checked };
    // Convenience: if user typed credentials right before flipping the switch, persist them together!
    if (userVal !== (snapshot?.settings.autoFillCredsUsername || "")) patch.autoFillCredsUsername = userVal;
    if (passVal !== (snapshot?.settings.autoFillCredsPassword || "")) patch.autoFillCredsPassword = passVal;
    const res = await runAction(() => api.updateSettings(patch));
    if (res && checked && !passVal && !(snapshot?.settings.autoFillCredsRules?.length)) {
      showToast("已开启安全存储自动填充，请记得在下方填写并保存默认密码");
    }
  });
  document.getElementById("btn-toggle-cred-pass")?.addEventListener("click", () => {
    const passEl = document.getElementById("set-cred-pass") as HTMLInputElement | null;
    showDefaultCredPass = !showDefaultCredPass;
    if (passEl) {
      passEl.type = showDefaultCredPass ? "text" : "password";
      const btn = document.getElementById("btn-toggle-cred-pass");
      if (btn) {
        btn.innerHTML = showDefaultCredPass ? ICO.eyeOff : ICO.eye;
        btn.title = showDefaultCredPass ? "隐藏密码" : "显示密码";
      }
    }
  });
  const saveDefaultCreds = async () => {
    const userVal = ((document.getElementById("set-cred-user") as HTMLInputElement)?.value || "").trim();
    const passVal = (document.getElementById("set-cred-pass") as HTMLInputElement)?.value || "";
    const res = await runAction(() =>
      api.updateSettings({ autoFillCredsUsername: userVal, autoFillCredsPassword: passVal })
    );
    if (res) showToast(passVal ? "已保存默认安全存储账号和密码" : "已清空默认安全存储密码");
  };
  document.getElementById("btn-save-cred-default")?.addEventListener("click", () => void saveDefaultCreds());
  document.getElementById("set-cred-user")?.addEventListener("keydown", (e) => {
    if (e.key === "Enter") void saveDefaultCreds();
  });
  document.getElementById("set-cred-pass")?.addEventListener("keydown", (e) => {
    if (e.key === "Enter") void saveDefaultCreds();
  });
  document.getElementById("set-cred-save-store")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ autoFillCredsSaveToStore: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("set-cred-auto-submit")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ autoFillCredsAutoSubmit: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("set-cred-silent")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ autoFillCredsSilent: (e.target as HTMLInputElement).checked }));
  });
  const credDetailsEl = document.getElementById("cred-rules-details") as HTMLDetailsElement | null;
  credDetailsEl?.addEventListener("toggle", () => {
    credRulesDetailsOpen = credDetailsEl.open;
  });
  document.getElementById("btn-add-cred-rule")?.addEventListener("click", async () => {
    const dom = ((document.getElementById("new-cred-rule-domain") as HTMLInputElement)?.value || "").trim();
    const usr = ((document.getElementById("new-cred-rule-user") as HTMLInputElement)?.value || "").trim();
    const pwd = (document.getElementById("new-cred-rule-pass") as HTMLInputElement)?.value || "";
    if (!dom || !pwd) {
      showToast("请填写域名和密码", true);
      return;
    }
    const existing: CredentialFillRule[] = [...(snapshot?.settings.autoFillCredsRules || [])];
    const id = typeof crypto.randomUUID === "function" ? crypto.randomUUID() : `rule-${Date.now()}`;
    existing.push({ id, domainPattern: dom, username: usr, password: pwd });
    credRulesDetailsOpen = true;
    const res = await runAction(() => api.updateSettings({ autoFillCredsRules: existing }));
    if (res) showToast(`已添加站点规则：${dom}`);
  });
  document.querySelectorAll<HTMLElement>("[data-del-cred-rule]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const targetId = btn.dataset.delCredRule!;
      const next = (snapshot?.settings.autoFillCredsRules || []).filter((r) => r.id !== targetId);
      credRulesDetailsOpen = true;
      const res = await runAction(() => api.updateSettings({ autoFillCredsRules: next }));
      if (res) showToast("已删除该站点覆盖规则");
    });
  });

  document.getElementById("set-quota-probe")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ enableQuotaProbe: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("set-sync-interval")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ silentSyncIntervalMins: Number((e.target as HTMLSelectElement).value) }));
  });
  document.getElementById("set-theme")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ theme: (e.target as HTMLSelectElement).value as AppSettings["theme"] }));
  });
  document.getElementById("set-min-tray")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ minimizeToTray: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("set-pause-bg")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ pauseBackgroundConnections: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("btn-settings-free-mem")?.addEventListener("click", async () => {
    const res = await runAction(() => api.freeBackgroundMemory());
    if (res) showToast(`已释放 ${res.freed} 个后台空闲容器内存`);
  });
  document.getElementById("set-warm-limit")?.addEventListener("change", (e) => {
    const lim = Number((e.target as HTMLSelectElement).value);
    void runAction(() => api.updateSettings({ sameProxyWarmLimit: lim, isolateSameProxyKeepAlive: lim <= 1 }));
  });
  document.getElementById("set-proxy-alert")?.addEventListener("change", (e) => {
    void runAction(() =>
      api.updateSettings({ proxyConflictAlertMode: (e.target as HTMLSelectElement).value as AppSettings["proxyConflictAlertMode"] })
    );
  });
  document.getElementById("set-desktop-notify")?.addEventListener("change", (e) => {
    void runAction(() => api.updateSettings({ desktopNotifications: (e.target as HTMLInputElement).checked }));
  });
  document.getElementById("btn-test-notify")?.addEventListener("click", async () => {
    const res = await runAction(() => api.sendTestNotification());
    if (res && !res.ok) showToast(res.error || "发送测试通知失败", true);
    else if (res?.ok) showToast("已触发 macOS 系统测试通知");
  });
  document.getElementById("btn-pick-dl-dir")?.addEventListener("click", async () => {
    const picked = await runAction(() => api.pickDownloadDir());
    if (picked) {
      const inp = document.getElementById("set-dl-dir") as HTMLInputElement | null;
      if (inp) inp.value = picked;
      const res = await runAction(() => api.updateSettings({ downloadDir: picked }));
      if (res) showToast(`已设置下载目录：${picked}`);
    }
  });
  document.getElementById("btn-save-dl-dir")?.addEventListener("click", async () => {
    const raw = (document.getElementById("set-dl-dir") as HTMLInputElement)?.value || "";
    const res = await runAction(() => api.updateSettings({ downloadDir: raw }));
    if (res) showToast(raw.trim() ? `已保存下载目录` : "已恢复默认下载目录");
  });
  document.getElementById("btn-apply-safe-preset")?.addEventListener("click", async () => {
    const res = await runAction(() => api.updateSettings(SAFE_LOW_FREQ_PRESET_PATCH));
    if (res) showToast("已应用「稳妥低频」保护预设");
  });
  document.getElementById("btn-export-backup")?.addEventListener("click", () => {
    setModal({ kind: "backup_passphrase", mode: "export", passphrase: "", busy: false, error: "" });
  });
  document.getElementById("btn-import-backup")?.addEventListener("click", () => {
    setModal({ kind: "backup_passphrase", mode: "import", passphrase: "", busy: false, error: "" });
  });
  document.getElementById("btn-setup-pin")?.addEventListener("click", () => {
    setModal({ kind: "pin_setup", pin: "", confirm: "", error: "" });
  });
  document.getElementById("btn-clear-pin")?.addEventListener("click", () => {
    if (!window.confirm("确定关闭应用隐私锁 PIN 码吗？")) return;
    localStorage.removeItem(LS_PIN_HASH);
    showToast("已关闭应用隐私锁");
    render();
  });
  document.getElementById("btn-open-data-dir")?.addEventListener("click", () => void api.openDataDir());
  document.getElementById("btn-copy-diag")?.addEventListener("click", async () => {
    const diag = buildRedactedDiagnostics({
      snapshot,
      display: {
        platform: navigator.platform,
        devicePixelRatio: window.devicePixelRatio,
        viewportWidth: window.innerWidth,
        viewportHeight: window.innerHeight,
        rootFontSizePx: parseFloat(getComputedStyle(document.documentElement).fontSize) || 16,
      },
      recentErrors,
    });
    await navigator.clipboard.writeText(JSON.stringify(diag, null, 2));
    showToast("已复制脱敏诊断 JSON 到剪贴板");
  });

  // Modal bindings
  const closeModal = () => setModal(null);
  document.getElementById("btn-close-modal")?.addEventListener("click", closeModal);
  document.getElementById("btn-cancel-modal")?.addEventListener("click", closeModal);
  document.getElementById("modal-backdrop")?.addEventListener("click", (e) => {
    if (e.target === e.currentTarget) closeModal();
  });

  if (modal?.kind === "account") {
    const m = modal;
    const syncFields = () => {
      m.alias = (document.getElementById("m-acc-alias") as HTMLInputElement)?.value ?? m.alias;
      if (m.mode === "edit") m.email = (document.getElementById("m-acc-email") as HTMLInputElement)?.value ?? m.email;
      m.note = (document.getElementById("m-acc-note") as HTMLInputElement)?.value ?? m.note;
      m.tags = (document.getElementById("m-acc-tags") as HTMLInputElement)?.value ?? m.tags;
      m.proxyUrl = (document.getElementById("m-acc-proxy") as HTMLInputElement)?.value ?? m.proxyUrl;
      m.timezone = (document.getElementById("m-acc-tz") as HTMLSelectElement)?.value ?? m.timezone;
      m.cookieText = (document.getElementById("m-acc-cookie") as HTMLTextAreaElement)?.value ?? m.cookieText;
      m.pinned = (document.getElementById("m-acc-pinned") as HTMLInputElement)?.checked ?? m.pinned;
    };
    document.getElementById("m-acc-proxy-preset")?.addEventListener("change", (e) => {
      const val = (e.target as HTMLSelectElement).value;
      if (!val) return;
      syncFields();
      m.proxyUrl = val;
      render();
    });
    document.getElementById("btn-test-proxy")?.addEventListener("click", async () => {
      syncFields();
      const normalized = normalizeProxyInput(m.proxyUrl);
      m.proxyUrl = normalized;
      m.testingProxy = true;
      m.proxyTestResult = null;
      render();
      const res = await runAction(() => api.testProxy(normalized));
      if (modal?.kind === "account") {
        modal.testingProxy = false;
        modal.proxyTestResult = res;
        if (res && modal.accountId && normalized) {
          saveProxyCheck(modal.accountId, {
            proxyKey: normalized,
            ok: res.ok,
            exitIp: res.exitIp,
            exitCountry: res.exitCountry,
            latencyMs: res.latencyMs,
            checkedAtMs: Date.now(),
          });
        }
        render();
      }
    });
    document.getElementById("btn-save-acc")?.addEventListener("click", async () => {
      syncFields();
      const normProxy = normalizeProxyInput(m.proxyUrl);
      const tags = m.tags.split(/[,，、;；]+/).map((s) => s.trim()).filter(Boolean);
      m.saving = true;
      render();
      const ok =
        m.mode === "create"
          ? await runAction(() =>
              api.createAccount({
                alias: m.alias,
                note: m.note,
                proxyUrl: normProxy,
                timezone: m.timezone,
                cookieText: m.cookieText,
                tags,
                pinned: m.pinned,
              })
            )
          : await runAction(() =>
              api.updateAccount({
                accountId: m.accountId!,
                alias: m.alias,
                email: m.email,
                note: m.note,
                proxyUrl: normProxy || null,
                timezone: m.timezone || null,
                cookieText: m.cookieText,
                tags,
                pinned: m.pinned,
              })
            );
      if (ok) {
        if (m.proxyTestResult && m.accountId && normProxy) {
          saveProxyCheck(m.accountId, {
            proxyKey: normProxy,
            ok: m.proxyTestResult.ok,
            exitIp: m.proxyTestResult.exitIp,
            exitCountry: m.proxyTestResult.exitCountry,
            latencyMs: m.proxyTestResult.latencyMs,
            checkedAtMs: Date.now(),
          });
        }
        setModal(null);
      } else if (modal?.kind === "account") {
        modal.saving = false;
        render();
      }
    });
  }

  if (modal?.kind === "copy_cookies") {
    const accId = modal.accountId;
    document.querySelectorAll<HTMLElement>("[data-do-copy-cookie]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const fmt = btn.dataset.doCopyCookie as "netscape" | "json" | "header";
        const res = await runAction(() => api.copyAccountCookies(accId, fmt));
        if (res) setModal(null);
      });
    });
  }

  if (modal?.kind === "backup_passphrase") {
    const m = modal;
    const submitBackup = async () => {
      const pass = ((document.getElementById("m-backup-pass") as HTMLInputElement)?.value || "").trim();
      m.passphrase = pass;
      if (pass.length < 4) {
        m.error = "口令长度至少 4 位";
        render();
        return;
      }
      m.error = "";
      m.busy = true;
      render();
      if (m.mode === "export") {
        const res = await runAction(() => api.exportEncryptedBackup(pass));
        if (res) {
          if (res.savedPath) showToast(`已加密导出 ${res.accountCount} 个账号`);
          setModal(null);
        } else if (modal?.kind === "backup_passphrase") {
          modal.busy = false;
          render();
        }
      } else {
        const res = await runAction(() => api.importEncryptedBackup(pass));
        if (res) {
          if (res.snapshot) applySnapshot(res.snapshot);
          setModal(null);
        } else if (modal?.kind === "backup_passphrase") {
          modal.busy = false;
          render();
        }
      }
    };
    document.getElementById("btn-submit-backup")?.addEventListener("click", submitBackup);
    document.getElementById("m-backup-pass")?.addEventListener("keydown", (e) => {
      if (e.key === "Enter") void submitBackup();
    });
  }

  if (modal?.kind === "pin_setup") {
    const m = modal;
    document.getElementById("btn-submit-pin")?.addEventListener("click", async () => {
      m.pin = ((document.getElementById("m-pin-1") as HTMLInputElement)?.value || "").trim();
      m.confirm = ((document.getElementById("m-pin-2") as HTMLInputElement)?.value || "").trim();
      if (m.pin.length < 4 || m.pin.length > 16) {
        m.error = "PIN 码长度需在 4~16 位之间";
        render();
        return;
      }
      if (m.pin !== m.confirm) {
        m.error = "两次输入的 PIN 码不一致";
        render();
        return;
      }
      localStorage.setItem(LS_PIN_HASH, await sha256Hex(m.pin));
      showToast("已保存应用隐私锁 PIN");
      setModal(null);
    });
  }

  // Unlock PIN screen
  if (appLocked) {
    const tryUnlock = async () => {
      const inp = document.getElementById("unlock-pin-input") as HTMLInputElement | null;
      const val = (inp?.value || "").trim();
      const saved = localStorage.getItem(LS_PIN_HASH);
      if (!saved || (await sha256Hex(val)) === saved) {
        appLocked = false;
        lockError = "";
        syncNativeOverlayState();
        render();
      } else {
        lockError = "PIN 码不正确，请重试";
        render();
      }
    };
    document.getElementById("btn-unlock-pin")?.addEventListener("click", () => void tryUnlock());
    document.getElementById("unlock-pin-input")?.addEventListener("keydown", (e) => {
      if (e.key === "Enter") void tryUnlock();
    });
  }
}

// ------------------------------------------------------------------ Global Shortcuts & Boot

document.addEventListener("click", (e) => {
  if (!openCardMenuId) return;
  const target = e.target as HTMLElement | null;
  if (target?.closest("[data-card-popover]") || target?.closest("[data-toggle-menu]")) return;
  openCardMenuId = null;
  render();
});

window.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    if (modal) {
      setModal(null);
      return;
    }
    if (openCardMenuId) {
      openCardMenuId = null;
      render();
      return;
    }
  }
  if (appLocked || modal) return;
  if (e.metaKey && e.key === ",") {
    e.preventDefault();
    const next = snapshot?.activeSection === "settings" ? "accounts" : "settings";
    void runAction(() => api.setSection(next));
  } else if (e.metaKey && e.shiftKey && e.key === "\\") {
    e.preventDefault();
    document.getElementById("btn-toggle-split")?.click();
  } else if (snapshot?.activeSection === "accounts" && e.metaKey && (e.key === "=" || e.key === "+")) {
    e.preventDefault();
    void runAction(() => api.setActiveMuseZoom(0.1)).then((r) => {
      if (r) { activeZoomPercent = r.zoomPercent; render(); }
    });
  } else if (snapshot?.activeSection === "accounts" && e.metaKey && e.key === "-") {
    e.preventDefault();
    void runAction(() => api.setActiveMuseZoom(-0.1)).then((r) => {
      if (r) { activeZoomPercent = r.zoomPercent; render(); }
    });
  } else if (snapshot?.activeSection === "accounts" && e.metaKey && e.shiftKey && e.key === "0") {
    e.preventDefault();
    void runAction(() => api.setActiveMuseZoom(0)).then((r) => {
      if (r) { activeZoomPercent = r.zoomPercent; render(); }
    });
  }
});

window.matchMedia?.("(prefers-color-scheme: dark)")?.addEventListener("change", () => applyTheme());

async function boot(): Promise<void> {
  syncNativeOverlayState();
  api.onSnapshot((snap) => applySnapshot(snap));
  const initial = await runAction(() => api.getSnapshot());
  if (initial) applySnapshot(initial);
}

void boot();
