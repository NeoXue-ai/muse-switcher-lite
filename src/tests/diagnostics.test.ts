import test from "node:test";
import assert from "node:assert/strict";
import {
  describeProxyShape,
  redactSensitiveText,
  buildRedactedDiagnostics,
  inferAccountLoginStage,
  buildQuotaHoverTooltip,
  formatProxyCheckBadge,
  PROXY_CHECK_STALE_MS,
} from "../shared/diagnostics";
import type { MuseAccountRecord } from "../shared/types";

test("describeProxyShape 脱敏凭据并识别前置链", () => {
  const shape = describeProxyShape(
    "socks5://alice:supersecret@res.example.com:1080?front=http://u:p@127.0.0.1:7890&token=abc"
  );
  assert.equal(shape.configured, true);
  assert.equal(shape.protocol, "socks5");
  assert.equal(shape.host, "res.example.com");
  assert.equal(shape.port, "1080");
  assert.equal(shape.hasAuth, true);
  assert.equal(shape.hasFrontChain, true);
  const serialized = JSON.stringify(shape);
  assert.ok(!serialized.includes("supersecret"));
  assert.ok(!serialized.includes("alice"));
  assert.ok(!serialized.includes("abc"));
});

test("redactSensitiveText 脱敏代理账密、Bearer Token 和查询参数密钥", () => {
  const out = redactSensitiveText(
    "Failed connecting socks5://user:p4ss@1.2.3.4:1080 with Bearer eyJhbGciOiJIUzI1NiJ9 and ?token=secret123"
  );
  assert.ok(!out.includes("p4ss"));
  assert.ok(!out.includes("eyJhbGciOiJIUzI1NiJ9"));
  assert.ok(!out.includes("secret123"));
  assert.ok(out.includes("socks5://***@1.2.3.4:1080"));
  assert.ok(out.includes("Bearer ***"));
});

test("buildRedactedDiagnostics 脱敏报错日志与代理配置，且绝不泄露安全存储账密", () => {
  const diag = buildRedactedDiagnostics({
    snapshot: {
      platform: "darwin",
      appVersion: "1.0.0",
      activeSection: "settings",
      accounts: [],
      activeAccountId: null,
      warmAccountIds: [],
      accountErrors: [],
      accountBotStates: [],
      syncingAccountIds: [],
      notice: null,
      userDataDir: "/tmp/muse",
      downloads: [],
      settings: {
        theme: "system",
        minimizeToTray: true,
        enableQuotaProbe: true,
        autoApprove: true,
        autoApprovePreferAlways: false,
        autoApproveAllPermissions: false,
        autoApproveCooldownMs: 4000,
        autoApproveExtraDanger: "",
        autoFillCreds: true,
        autoFillCredsUsername: "secret_login_user@example.com",
        autoFillCredsPassword: "SuperSecretPassword!999",
        autoFillCredsSaveToStore: true,
        autoFillCredsAutoSubmit: true,
        autoFillCredsSilent: true,
        autoFillCredsRules: [
          { id: "r1", domainPattern: "example.com", username: "rule_user", password: "RulePassword#888" },
        ],
        isolateSameProxyKeepAlive: false,
        sameProxyWarmLimit: 2,
        proxyConflictAlertMode: "soft",
        pauseBackgroundConnections: true,
        desktopNotifications: true,
        silentSyncIntervalMins: 15,
        downloadDir: "",
      },
    },
    display: { platform: "MacIntel", devicePixelRatio: 2, viewportWidth: 1440, viewportHeight: 900, rootFontSizePx: 16 },
    recentErrors: [{ atMs: 1_700_000_000_000, source: "test", message: "proxy http://bob:pw@proxy.local:8080 failed" }],
    nowMs: 1_700_000_000_000,
  });
  assert.equal(diag.display.textScalePercent, 100);
  assert.equal(diag.runtimeErrors.length, 1);
  assert.equal(diag.settings?.autoFillCreds, true);
  assert.equal(diag.settings?.autoFillCredsRuleCount, 1);
  const serialized = JSON.stringify(diag);
  assert.ok(!serialized.includes("bob:pw"));
  assert.ok(!serialized.includes("secret_login_user"));
  assert.ok(!serialized.includes("SuperSecretPassword!999"));
  assert.ok(!serialized.includes("rule_user"));
  assert.ok(!serialized.includes("RulePassword#888"));
});

test("buildQuotaHoverTooltip 包含已用/剩余百分比与重置倒计时", () => {
  const now = Date.parse("2026-12-19T12:00:00Z");
  const acc: MuseAccountRecord = {
    id: "acc-1",
    alias: "主力号",
    email: "work@example.com",
    displayName: null,
    note: "",
    createdAtMs: now - 10_000,
    autoAlias: false,
    proxyUrl: null,
    timezone: null,
    avatarUrl: null,
    quotaText: null,
    quotaPercent: 60,
    quotaDetail: {
      planLabel: "基础额度",
      planValue: "已使用 40%",
      planSubtext: "2026-12-19 15:30Z",
      planUsedPercent: 40,
      extraLabel: "额外额度",
      extraValue: "已使用 10%",
      extraSubtext: null,
      extraUsedPercent: 10,
    },
    authState: "authenticated",
    cookieExpiresAtMs: null,
    cookieSessionOnly: false,
    lastSyncedAtMs: now - 10 * 60_000,
  };
  const tip = buildQuotaHoverTooltip(acc, now);
  assert.ok(tip.includes("已使用 40%（剩余 60%）"));
  assert.ok(tip.includes("3小时30分"));
  assert.ok(tip.includes("额外额度：已使用 10%（剩余 90%）"));
  assert.ok(tip.includes("10分钟前"));
});

test("formatProxyCheckBadge 超过 4 小时标记为过期", () => {
  const now = 1_700_000_000_000;
  const fresh = formatProxyCheckBadge(
    { proxyKey: "http://a:1", ok: true, exitIp: "1.2.3.4", exitCountry: "US", latencyMs: 120, checkedAtMs: now - 15 * 60_000 },
    now
  );
  assert.equal(fresh.stale, false);
  assert.ok(fresh.label.includes("1.2.3.4 US"));

  const stale = formatProxyCheckBadge(
    { proxyKey: "http://a:1", ok: true, exitIp: "1.2.3.4", exitCountry: "US", latencyMs: 120, checkedAtMs: now - PROXY_CHECK_STALE_MS - 60_000 },
    now
  );
  assert.equal(stale.stale, true);
  assert.ok(stale.title.includes("超过 4 小时"));
});

test("inferAccountLoginStage 准确区分代理异常、页面错误、加载中与已就绪", () => {
  assert.equal(inferAccountLoginStage({ authState: "authenticated", isWarm: true }), "ready");
  assert.equal(inferAccountLoginStage({ authState: "unknown", hasProxy: true, proxyCheckOk: false }), "proxy_error");
  assert.equal(inferAccountLoginStage({ authState: "logged_out", errorMessage: "ERR_TUNNEL_CONNECTION_FAILED" }), "proxy_error");
  assert.equal(inferAccountLoginStage({ authState: "logged_out", errorMessage: "HTTP 502 Bad Gateway" }), "page_error");
  assert.equal(inferAccountLoginStage({ authState: "unknown", isWarm: false }), "loading");
  assert.equal(inferAccountLoginStage({ authState: "logged_out", isWarm: true }), "awaiting_login");
});
