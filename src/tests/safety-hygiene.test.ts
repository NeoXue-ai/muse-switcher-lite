import test from "node:test";
import assert from "node:assert/strict";
import {
  detectAccountRestrictionText,
  isSafeLowFreqPresetActive,
  isTimezoneMismatchedForCountry,
  runAccountHygieneAudit,
  SAFE_LOW_FREQ_PRESET_PATCH,
} from "../shared/safety-hygiene";
import type { AppSettings, MuseAccountRecord } from "../shared/types";

function makeAccount(overrides: Partial<MuseAccountRecord> = {}): MuseAccountRecord {
  return {
    id: overrides.id ?? "acc-1",
    alias: overrides.alias ?? "账号 1",
    email: null,
    displayName: null,
    note: "",
    createdAtMs: 1,
    autoAlias: false,
    proxyUrl: null,
    timezone: null,
    avatarUrl: null,
    quotaText: null,
    quotaPercent: null,
    quotaDetail: null,
    authState: "authenticated",
    cookieExpiresAtMs: null,
    cookieSessionOnly: false,
    lastSyncedAtMs: 1,
    pinned: false,
    tags: [],
    ...overrides,
  };
}

function makeSettings(overrides: Partial<AppSettings> = {}): AppSettings {
  return {
    theme: "system",
    minimizeToTray: true,
    enableQuotaProbe: true,
    autoApprove: false,
    autoApprovePreferAlways: false,
    autoApproveAllPermissions: false,
    autoApproveCooldownMs: 4000,
    autoApproveExtraDanger: "",
    autoFillCreds: false,
    autoFillCredsUsername: "",
    autoFillCredsPassword: "",
    autoFillCredsSaveToStore: true,
    autoFillCredsAutoSubmit: true,
    autoFillCredsSilent: true,
    autoFillCredsRules: [],
    isolateSameProxyKeepAlive: false,
    sameProxyWarmLimit: 2,
    proxyConflictAlertMode: "soft",
    pauseBackgroundConnections: true,
    desktopNotifications: true,
    silentSyncIntervalMins: 15,
    downloadDir: "",
    ...overrides,
  };
}

test("detectAccountRestrictionText 精准识别官方账号受限并忽略普通内容拒绝与否定句", () => {
  assert.equal(detectAccountRestrictionText("Your account has been temporarily suspended due to unusual activity.").restricted, true);
  assert.equal(detectAccountRestrictionText("您的账号已被停用，请前往申诉。").restricted, true);
  assert.equal(detectAccountRestrictionText("未检测到账号限制，一切正常").restricted, false);
  assert.equal(detectAccountRestrictionText("抱歉，我暂时无法帮你完成这一请求。").restricted, false);
});

test("isTimezoneMismatchedForCountry 识别代理地区与时区不匹配", () => {
  assert.equal(isTimezoneMismatchedForCountry("Asia/Shanghai", "US"), true);
  assert.equal(isTimezoneMismatchedForCountry("America/Los_Angeles", "US"), false);
  assert.equal(isTimezoneMismatchedForCountry("Asia/Tokyo", "JP"), false);
  assert.equal(isTimezoneMismatchedForCountry("", "US"), false);
});

test("runAccountHygieneAudit 检测同出口 IP、未隔离预热、时区冲突与稳妥低频预设", () => {
  const accounts = [
    makeAccount({ id: "a1", alias: "A1", proxyUrl: "http://1.2.3.4:8080", timezone: "Asia/Shanghai" }),
    makeAccount({ id: "a2", alias: "A2", proxyUrl: "http://5.6.7.8:8080", timezone: "America/New_York" }),
    makeAccount({ id: "a3", alias: "A3", proxyUrl: null }),
    makeAccount({ id: "a4", alias: "A4", proxyUrl: null }),
  ];
  const now = 1_700_000_000_000;
  const findings = runAccountHygieneAudit({
    accounts,
    settings: makeSettings({ sameProxyWarmLimit: 3, pauseBackgroundConnections: false }),
    proxyChecks: {
      a1: { proxyKey: "http://1.2.3.4:8080", ok: true, latencyMs: 80, exitIp: "9.9.9.9", exitCountry: "US", checkedAtMs: now - 1000 },
      a2: { proxyKey: "http://5.6.7.8:8080", ok: true, latencyMs: 90, exitIp: "9.9.9.9", exitCountry: "US", checkedAtMs: now - 1000 },
    },
    restrictedAccounts: { a1: { sinceMs: 1, reason: "restricted" } },
    nowMs: now,
  });

  const codes = new Set(findings.map((f) => f.code));
  assert.ok(codes.has("restricted_accounts"));
  assert.ok(codes.has("shared_exit_ip"));
  assert.ok(codes.has("unproxied_multi_warm"));
  assert.ok(codes.has("bg_sleep_disabled"));
  assert.ok(codes.has("timezone_mismatch"));

  assert.equal(isSafeLowFreqPresetActive(makeSettings()), false);
  assert.equal(isSafeLowFreqPresetActive(makeSettings(SAFE_LOW_FREQ_PRESET_PATCH)), true);
});
