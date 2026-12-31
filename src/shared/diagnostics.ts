import type { AccountPageError, ManagerSnapshot, MuseAccountRecord } from "./types";

export interface RedactedProxyShape {
  configured: boolean;
  protocol: string | null;
  host: string | null;
  port: string | null;
  hasAuth: boolean;
  hasFrontChain: boolean;
  frontProtocol: string | null;
  frontHost: string | null;
}

export interface ProxyCheckCacheEntry {
  proxyKey: string;
  ok: boolean;
  exitIp?: string | null;
  exitCountry?: string | null;
  latencyMs?: number | null;
  checkedAtMs: number;
}

export interface DiagnosticsErrorEntry {
  atMs: number;
  source: string;
  message: string;
}

export interface DisplayMetricsInput {
  userAgent?: string;
  platform?: string;
  devicePixelRatio?: number;
  viewportWidth?: number;
  viewportHeight?: number;
  rootFontSizePx?: number;
}

export const PROXY_CHECK_STALE_MS = 4 * 60 * 60 * 1000;

export function redactSensitiveText(input: string): string {
  return String(input || "")
    .replace(/([a-z][a-z0-9+.-]*:\/\/)([^/\s@:?#]+(?::[^/\s@#]*)?)@/gi, "$1***@")
    .replace(/\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{6,}/gi, "$1 ***")
    .replace(/([?&](?:token|key|secret|password|pass|auth|pair|cookie|session)=)[^&\s#]+/gi, "$1***");
}

function parseSingleProxyEndpoint(raw: string): {
  protocol: string | null;
  host: string | null;
  port: string | null;
  hasAuth: boolean;
  frontRaw: string | null;
} {
  const trimmed = raw.trim();
  if (!trimmed) return { protocol: null, host: null, port: null, hasAuth: false, frontRaw: null };
  const withScheme = /^[a-z][a-z0-9+.-]*:\/\//i.test(trimmed) ? trimmed : `http://${trimmed}`;
  try {
    const u = new URL(withScheme);
    const frontRaw = u.searchParams.get("front");
    return {
      protocol: u.protocol.replace(/:$/, "").toLowerCase(),
      host: u.hostname || null,
      port: u.port || null,
      hasAuth: Boolean(u.username || u.password),
      frontRaw: frontRaw ? frontRaw.trim() : null,
    };
  } catch {
    return {
      protocol: null,
      host: "(无法解析)",
      port: null,
      hasAuth: trimmed.includes("@"),
      frontRaw: /[?&]front=/i.test(trimmed) ? "(存在)" : null,
    };
  }
}

export function describeProxyShape(rawProxy: string | null | undefined): RedactedProxyShape {
  const trimmed = String(rawProxy || "").trim();
  if (!trimmed) {
    return {
      configured: false,
      protocol: null,
      host: null,
      port: null,
      hasAuth: false,
      hasFrontChain: false,
      frontProtocol: null,
      frontHost: null,
    };
  }
  const main = parseSingleProxyEndpoint(trimmed);
  let hasFrontChain = false;
  let frontProtocol: string | null = null;
  let frontHost: string | null = null;
  if (main.frontRaw) {
    hasFrontChain = true;
    if (main.frontRaw !== "(存在)") {
      const front = parseSingleProxyEndpoint(main.frontRaw);
      frontProtocol = front.protocol;
      frontHost = front.host;
    }
  }
  return {
    configured: true,
    protocol: main.protocol,
    host: main.host,
    port: main.port,
    hasAuth: main.hasAuth,
    hasFrontChain,
    frontProtocol,
    frontHost,
  };
}

export type AccountLoginStage = "ready" | "proxy_error" | "page_error" | "loading" | "awaiting_login";

export function inferAccountLoginStage(params: {
  authState: string;
  errorMessage?: string | null;
  proxyCheckOk?: boolean | null;
  hasProxy?: boolean;
  isWarm?: boolean;
}): AccountLoginStage {
  const err = (params.errorMessage || "").trim();
  const isProxyErrMsg =
    /(?:proxy|socks|tunnel|timed?\s*out|econnrefused|enotfound|err_proxy|err_tunnel|err_connection|err_name_not_resolved|tls|ssl|cert|代理|超时|无法连接)/i.test(err);
  if (isProxyErrMsg || (params.authState !== "authenticated" && params.hasProxy && params.proxyCheckOk === false)) {
    return "proxy_error";
  }
  if (err) return "page_error";
  if (params.authState === "authenticated") return "ready";
  if (params.isWarm === false) return "loading";
  return "awaiting_login";
}

export function buildRedactedDiagnostics(params: {
  snapshot: ManagerSnapshot | null;
  display: DisplayMetricsInput;
  recentErrors: DiagnosticsErrorEntry[];
  nowMs?: number;
}) {
  const now = params.nowMs ?? Date.now();
  const snap = params.snapshot;
  const st = snap?.settings;
  const rootPx = params.display.rootFontSizePx && params.display.rootFontSizePx > 0 ? params.display.rootFontSizePx : 16;

  const errByAcc = new Map((snap?.accountErrors || []).map((e: AccountPageError) => [e.accountId, e.message]));
  const warmSet = new Set(snap?.warmAccountIds || []);
  const accounts = (snap?.accounts || []).map((acc, idx) => ({
    index: idx + 1,
    authState: acc.authState,
    loginStage: inferAccountLoginStage({
      authState: acc.authState,
      errorMessage: errByAcc.get(acc.id),
      hasProxy: Boolean(acc.proxyUrl && acc.proxyUrl.trim()),
      isWarm: warmSet.has(acc.id),
    }),
    pinned: Boolean(acc.pinned),
    timezone: acc.timezone || "system",
    quotaUsedPercent: acc.quotaDetail?.planUsedPercent ?? acc.quotaPercent ?? null,
    extraUsedPercent: acc.quotaDetail?.extraUsedPercent ?? null,
    hasLastSync: Boolean(acc.lastSyncedAtMs),
    proxy: describeProxyShape(acc.proxyUrl),
  }));

  return {
    schema: "muse-switcher-lite-diagnostics-v1",
    generatedAt: new Date(now).toISOString(),
    appVersion: snap?.appVersion || "1.0.0",
    display: {
      platform: params.display.platform || "darwin",
      devicePixelRatio: params.display.devicePixelRatio ?? 1,
      viewport:
        params.display.viewportWidth && params.display.viewportHeight
          ? `${params.display.viewportWidth}x${params.display.viewportHeight}`
          : "unknown",
      textScalePercent: Math.round((rootPx / 16) * 100),
    },
    settings: st
      ? {
          theme: st.theme,
          enableQuotaProbe: st.enableQuotaProbe,
          autoApprove: st.autoApprove,
          autoApprovePreferAlways: st.autoApprovePreferAlways,
          autoApproveAllPermissions: st.autoApproveAllPermissions,
          autoFillCreds: st.autoFillCreds,
          autoFillCredsRuleCount: Array.isArray(st.autoFillCredsRules) ? st.autoFillCredsRules.length : 0,
          downloadDirConfigured: Boolean(st.downloadDir && st.downloadDir.trim()),
          sameProxyWarmLimit: st.isolateSameProxyKeepAlive ? 1 : (st.sameProxyWarmLimit ?? 2),
          pauseBackgroundConnections: st.pauseBackgroundConnections !== false,
          desktopNotifications: st.desktopNotifications !== false,
          silentSyncIntervalMins: st.silentSyncIntervalMins,
        }
      : null,
    counts: {
      accounts: accounts.length,
      warmAccounts: snap?.warmAccountIds?.length ?? 0,
    },
    accounts,
    accountErrors: (snap?.accountErrors || []).map((e: AccountPageError) => ({
      accountIndex: (snap?.accounts || []).findIndex((a) => a.id === e.accountId) + 1,
      message: redactSensitiveText(e.message),
    })),
    runtimeErrors: (params.recentErrors || []).slice(-20).map((e) => ({
      at: new Date(e.atMs).toISOString(),
      source: e.source,
      message: redactSensitiveText(e.message),
    })),
  };
}

export function formatDurationCompact(ms: number): string {
  const totalMins = Math.max(1, Math.round(ms / 60_000));
  const days = Math.floor(totalMins / (24 * 60));
  const hours = Math.floor((totalMins % (24 * 60)) / 60);
  const mins = totalMins % 60;
  if (days > 0) return `${days}天${hours > 0 ? `${hours}小时` : ""}`;
  if (hours > 0) return `${hours}小时${mins > 0 ? `${mins}分` : ""}`;
  return `${mins}分钟`;
}

export function extractResetCountdownMs(subtext: string | null | undefined, nowMs: number): number | null {
  const text = String(subtext || "").trim();
  if (!text) return null;

  if (/\b(in|left|remain|reset)/i.test(text)) {
    let d = 0, h = 0, m = 0;
    for (const tok of text.matchAll(/\b(\d+)\s*(d(?:ays?)?|h(?:ours?|rs?)?|m(?:ins?|inutes?)?)\b/gi)) {
      const val = Number(tok[1] || 0);
      const unit = (tok[2] || "").toLowerCase();
      if (unit.startsWith("d")) d += val;
      else if (unit.startsWith("h")) h += val;
      else if (unit.startsWith("m")) m += val;
    }
    const ms = ((d * 24 + h) * 60 + m) * 60_000;
    if (ms > 0) return ms;
  }
  const relZh = text.match(/(?:(\d+)\s*天)?\s*(?:(\d+)\s*小时)?\s*(?:(\d+)\s*分钟?)?\s*(?:后重置|后刷新|后恢复)/);
  if (relZh && (relZh[1] || relZh[2] || relZh[3])) {
    const ms = ((Number(relZh[1] || 0) * 24 + Number(relZh[2] || 0)) * 60 + Number(relZh[3] || 0)) * 60_000;
    if (ms > 0) return ms;
  }

  const isoMatch = text.match(/(\d{4}-\d{2}-\d{2}[T\s]\d{2}:\d{2}(?::\d{2})?(?:Z|[+-]\d{2}:?\d{2})?)/);
  if (isoMatch) {
    const parsed = Date.parse(isoMatch[1].replace(" ", "T"));
    if (Number.isFinite(parsed) && parsed > nowMs) return parsed - nowMs;
  }

  const mdMatch = text.match(/([A-Z][a-z]{2,8}\s+\d{1,2}(?:,\s*\d{4})?(?:[,\s]+(?:at\s+)?\d{1,2}:\d{2}(?:\s*[AP]M)?)?)/i);
  if (mdMatch) {
    const raw = mdMatch[1].replace(/\s+at\s+/i, " ");
    const nowYear = new Date(nowMs).getFullYear();
    const candidate = /\d{4}/.test(raw) ? raw : `${raw} ${nowYear}`;
    const parsed = Date.parse(candidate);
    if (Number.isFinite(parsed) && parsed > nowMs) return parsed - nowMs;
  }

  const timeMatch = text.match(/\b(\d{1,2}):(\d{2})(?:\s*([AP]M))?\b/i);
  if (timeMatch) {
    let hh = Number(timeMatch[1]);
    const mm = Number(timeMatch[2]);
    const ampm = timeMatch[3]?.toUpperCase();
    if (ampm === "PM" && hh < 12) hh += 12;
    if (ampm === "AM" && hh === 12) hh = 0;
    if (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59) {
      const target = new Date(nowMs);
      target.setHours(hh, mm, 0, 0);
      if (target.getTime() <= nowMs) target.setDate(target.getDate() + 1);
      return target.getTime() - nowMs;
    }
  }
  return null;
}

export function buildQuotaHoverTooltip(acc: MuseAccountRecord, nowMs = Date.now()): string {
  const lines: string[] = [];
  const d = acc.quotaDetail;
  if (d) {
    const used = typeof d.planUsedPercent === "number" ? d.planUsedPercent : null;
    const rem = used !== null ? Math.max(0, 100 - used) : null;
    lines.push(`${d.planLabel || "基础额度"}：${d.planValue || (used !== null ? `已用 ${used}%` : "未知")}${rem !== null ? `（剩余 ${rem}%）` : ""}`);
    if (d.planSubtext) {
      const resetMs = extractResetCountdownMs(d.planSubtext, nowMs);
      lines.push(resetMs ? `重置倒计时：约 ${formatDurationCompact(resetMs)}后（${d.planSubtext}）` : `重置说明：${d.planSubtext}`);
    }
    if (d.extraLabel || d.extraValue) {
      const eUsed = typeof d.extraUsedPercent === "number" ? d.extraUsedPercent : null;
      const eRem = eUsed !== null ? Math.max(0, 100 - eUsed) : null;
      lines.push(`${d.extraLabel || "额外额度"}：${d.extraValue || ""}${eRem !== null ? `（剩余 ${eRem}%）` : ""}`);
    }
  } else if (acc.quotaText) {
    lines.push(`额度：${acc.quotaText}`);
  } else {
    lines.push("尚未同步额度");
  }
  if (acc.lastSyncedAtMs) {
    const agoMs = Math.max(0, nowMs - acc.lastSyncedAtMs);
    lines.push(`上次同步：${agoMs < 60_000 ? "刚刚" : `${formatDurationCompact(agoMs)}前`}`);
  }
  return lines.join("\n");
}

export function formatProxyCheckBadge(
  entry: ProxyCheckCacheEntry,
  nowMs = Date.now()
): { label: string; title: string; stale: boolean } {
  const ageMs = Math.max(0, nowMs - entry.checkedAtMs);
  const stale = ageMs >= PROXY_CHECK_STALE_MS;
  const ageText = ageMs < 60_000 ? "刚刚" : `${formatDurationCompact(ageMs)}前`;
  if (!entry.ok) {
    return {
      label: "代理不可用",
      title: `上次测速失败（${ageText}）`,
      stale,
    };
  }
  const ipPart = [entry.exitIp, entry.exitCountry].filter(Boolean).join(" ");
  const msPart = typeof entry.latencyMs === "number" ? `${entry.latencyMs}ms` : "";
  const label = ipPart ? `${ipPart}${msPart ? ` · ${msPart}` : ""}` : (msPart || "已连通");
  const title = stale
    ? `上次代理测速：${label}（已超过 4 小时未刷新，建议重新测速）`
    : `上次代理测速：${label}（${ageText}）`;
  return { label, title, stale };
}
