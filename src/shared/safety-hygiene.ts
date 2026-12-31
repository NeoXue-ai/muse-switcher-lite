import { normalizeProxyInput } from "./account-network";
import { PROXY_CHECK_STALE_MS, type ProxyCheckCacheEntry } from "./diagnostics";
import type { AppSettings, MuseAccountRecord } from "./types";

export interface RestrictedAccountEntry {
  sinceMs: number;
  reason: string;
}

export type RestrictedAccountMap = Record<string, RestrictedAccountEntry>;

const ACCOUNT_RESTRICTION_PATTERNS: Array<{ re: RegExp; reasonZh: string }> = [
  {
    re: /(?:your\s+)?account\s+(?:has\s+been|is|was)\s+(?:(?:temporarily|permanently)\s+)?(?:suspended|disabled|deactivated|restricted|locked|banned)/i,
    reasonZh: "检测到官方账号受限/停用提示",
  },
  {
    re: /we\s+(?:have\s+)?(?:(?:temporarily|permanently)\s+)?(?:suspended|disabled|deactivated|locked|restricted)\s+your\s+account/i,
    reasonZh: "检测到官方账号受限/停用提示",
  },
  {
    re: /access\s+to\s+muse\s+(?:has\s+been|is)\s+(?:suspended|restricted|disabled)/i,
    reasonZh: "检测到 Muse 访问受限提示",
  },
  {
    re: /(?:unusual\s+activity\s+detected\s+on\s+your\s+account|verify\s+your\s+identity\s+to\s+continue|security\s+checkpoint|account\s+is\s+under\s+review)/i,
    reasonZh: "检测到官方安全验证/审核提示",
  },
  {
    re: /(?<![未无不免防])(?:你的|您的)?(?:账号|账户|帐户)(?:目前|当前)?(?:已被|已遭|处于|正处于|遭到|被)(?:暂时|临时|永久)?(?:停用|封禁|限制|锁定|暂停使用|安全审核)/,
    reasonZh: "检测到官方账号受限/停用提示",
  },
  {
    re: /(?:检测到|发现)(?:你的|您的)?(?:账号|账户)存在异常活动|需要验证(?:你的|您的)?身份才能继续/,
    reasonZh: "检测到官方安全验证提示",
  },
];

export function detectAccountRestrictionText(rawText: string): { restricted: boolean; reasonZh: string | null } {
  const s = String(rawText ?? "").trim();
  if (!s || s.length < 6) return { restricted: false, reasonZh: null };
  const head = s.slice(0, 2000);
  for (const p of ACCOUNT_RESTRICTION_PATTERNS) {
    if (p.re.test(head)) return { restricted: true, reasonZh: p.reasonZh };
  }
  return { restricted: false, reasonZh: null };
}

const COUNTRY_TIMEZONE_PREFIXES: Record<string, string[]> = {
  US: ["America/", "Pacific/Honolulu", "US/"],
  CA: ["America/", "Canada/"],
  GB: ["Europe/London", "Europe/Belfast", "UTC", "GMT"],
  UK: ["Europe/London", "Europe/Belfast", "UTC", "GMT"],
  DE: ["Europe/Berlin", "Europe/Busingen"],
  FR: ["Europe/Paris"],
  NL: ["Europe/Amsterdam"],
  SG: ["Asia/Singapore"],
  JP: ["Asia/Tokyo"],
  KR: ["Asia/Seoul"],
  HK: ["Asia/Hong_Kong"],
  TW: ["Asia/Taipei"],
  CN: ["Asia/Shanghai", "Asia/Chongqing", "Asia/Urumqi"],
  AU: ["Australia/"],
};

export function isTimezoneMismatchedForCountry(
  timezone: string | null | undefined,
  countryCode: string | null | undefined
): boolean {
  const tz = String(timezone ?? "").trim();
  const cc = String(countryCode ?? "").trim().toUpperCase();
  if (!tz || !cc) return false;
  const expected = COUNTRY_TIMEZONE_PREFIXES[cc];
  if (!expected) return false;
  return !expected.some((prefix) => tz === prefix || tz.startsWith(prefix));
}

export type HygieneSeverity = "high" | "medium" | "info";

export interface HygieneFinding {
  code:
    | "restricted_accounts"
    | "shared_exit_ip"
    | "shared_proxy_url"
    | "unproxied_multi_warm"
    | "bg_sleep_disabled"
    | "timezone_mismatch";
  severity: HygieneSeverity;
  titleZh: string;
  detailZh: string;
  affectedAccountIds: string[];
}

export const SAFE_LOW_FREQ_PRESET_PATCH: Partial<AppSettings> = {
  sameProxyWarmLimit: 1,
  isolateSameProxyKeepAlive: true,
  pauseBackgroundConnections: true,
  silentSyncIntervalMins: 0,
  proxyConflictAlertMode: "strict",
};

export function isSafeLowFreqPresetActive(settings: AppSettings): boolean {
  const warmLimit = settings.isolateSameProxyKeepAlive ? 1 : (settings.sameProxyWarmLimit ?? 2);
  return (
    warmLimit <= 1 &&
    settings.pauseBackgroundConnections !== false &&
    (settings.silentSyncIntervalMins ?? 15) === 0 &&
    settings.proxyConflictAlertMode === "strict"
  );
}

export function getFreshVerifiedExitInfo(
  chk: ProxyCheckCacheEntry | undefined,
  normalizedProxyKey: string,
  nowMs: number = Date.now()
): { exitIp: string; exitCountry: string } | null {
  if (!chk || !chk.ok || !normalizedProxyKey || chk.proxyKey !== normalizedProxyKey) return null;
  if (!Number.isFinite(chk.checkedAtMs) || nowMs - chk.checkedAtMs >= PROXY_CHECK_STALE_MS) return null;
  const exitIp = (chk.exitIp || "").trim();
  const exitCountry = (chk.exitCountry || "").trim().toUpperCase();
  if (!exitIp && !exitCountry) return null;
  return { exitIp, exitCountry };
}

export function runAccountHygieneAudit(params: {
  accounts: MuseAccountRecord[];
  settings: AppSettings;
  proxyChecks: Record<string, ProxyCheckCacheEntry | undefined>;
  restrictedAccounts: RestrictedAccountMap;
  nowMs?: number;
}): HygieneFinding[] {
  const findings: HygieneFinding[] = [];
  const { accounts, settings, proxyChecks, restrictedAccounts } = params;
  const nowMs = params.nowMs ?? Date.now();

  const restrictedList = accounts.filter((a) => Boolean(restrictedAccounts[a.id]));
  if (restrictedList.length > 0) {
    const names = restrictedList.map((a) => a.alias).join("、");
    findings.push({
      code: "restricted_accounts",
      severity: "high",
      titleZh: `${restrictedList.length} 个账号曾出现官方受限提醒`,
      detailZh: `账号「${names}」曾检测到官方受限/验证提示（仅作提醒，不中断使用）；核实后可点击账号卡片徽标清除。`,
      affectedAccountIds: restrictedList.map((a) => a.id),
    });
  }

  const freshIpByAccount = new Map<string, string>();
  const freshCountryByAccount = new Map<string, string>();
  const byExitIp = new Map<string, MuseAccountRecord[]>();
  const ipCoveredIds = new Set<string>();
  for (const acc of accounts) {
    const norm = normalizeProxyInput(acc.proxyUrl || "");
    const fresh = getFreshVerifiedExitInfo(proxyChecks[acc.id], norm, nowMs);
    if (!fresh) continue;
    if (fresh.exitIp) {
      freshIpByAccount.set(acc.id, fresh.exitIp);
      const arr = byExitIp.get(fresh.exitIp) ?? [];
      arr.push(acc);
      byExitIp.set(fresh.exitIp, arr);
    }
    if (fresh.exitCountry) freshCountryByAccount.set(acc.id, fresh.exitCountry);
  }
  for (const [ip, group] of byExitIp.entries()) {
    if (group.length < 2) continue;
    group.forEach((a) => ipCoveredIds.add(a.id));
    findings.push({
      code: "shared_exit_ip",
      severity: "high",
      titleZh: `多号共用同一出口 IP（${ip}）`,
      detailZh: `账号「${group.map((a) => a.alias).join("、")}」实测出口 IP 相同，建议分配独立节点（动态住宅代理可忽略）。`,
      affectedAccountIds: group.map((a) => a.id),
    });
  }

  const byProxy = new Map<string, MuseAccountRecord[]>();
  for (const acc of accounts) {
    const norm = normalizeProxyInput(acc.proxyUrl || "");
    if (!norm) continue;
    const arr = byProxy.get(norm) ?? [];
    arr.push(acc);
    byProxy.set(norm, arr);
  }
  for (const [, group] of byProxy.entries()) {
    if (group.length < 2) continue;
    if (group.every((a) => ipCoveredIds.has(a.id))) continue;
    if (group.every((a) => freshIpByAccount.has(a.id))) {
      const distinctIps = new Set(group.map((a) => freshIpByAccount.get(a.id)!));
      if (distinctIps.size === group.length) continue;
    }
    findings.push({
      code: "shared_proxy_url",
      severity: "medium",
      titleZh: `${group.length} 个账号配置了相同代理地址`,
      detailZh: `账号「${group.map((a) => a.alias).join("、")}」指向同一代理；静态节点建议拆开，动态代理可在设置中关闭同代理告警。`,
      affectedAccountIds: group.map((a) => a.id),
    });
  }

  const unproxied = accounts.filter((a) => !normalizeProxyInput(a.proxyUrl || ""));
  const warmLimit = settings.isolateSameProxyKeepAlive ? 1 : (settings.sameProxyWarmLimit ?? 2);
  if (unproxied.length >= 2 && warmLimit > 1) {
    findings.push({
      code: "unproxied_multi_warm",
      severity: "medium",
      titleZh: `${unproxied.length} 个直连账号未隔离预热（上限 ${warmLimit}）`,
      detailZh: "多个未绑独立代理的账号会共用本机出口；点击「一键稳妥低频」可将同网络预热降为 1。",
      affectedAccountIds: unproxied.map((a) => a.id),
    });
  }

  if (accounts.length >= 2 && settings.pauseBackgroundConnections === false) {
    findings.push({
      code: "bg_sleep_disabled",
      severity: "medium",
      titleZh: "后台账号静默休眠未开启",
      detailZh: "建议开启「后台账号静默休眠」，避免多个后台账号同时保持心跳长连接。",
      affectedAccountIds: accounts.map((a) => a.id),
    });
  }

  const tzMismatches: Array<{ acc: MuseAccountRecord; country: string; tz: string }> = [];
  for (const acc of accounts) {
    const country = freshCountryByAccount.get(acc.id) || "";
    const tz = (acc.timezone || "").trim();
    if (isTimezoneMismatchedForCountry(tz, country)) tzMismatches.push({ acc, country, tz });
  }
  if (tzMismatches.length > 0) {
    findings.push({
      code: "timezone_mismatch",
      severity: "info",
      titleZh: `${tzMismatches.length} 个账号代理地区与时区不一致`,
      detailZh: `${tzMismatches.map((m) => `${m.acc.alias}（${m.country} / ${m.tz}）`).join("、")}。可在账号设置中对齐时区。`,
      affectedAccountIds: tzMismatches.map((m) => m.acc.id),
    });
  }

  return findings;
}
