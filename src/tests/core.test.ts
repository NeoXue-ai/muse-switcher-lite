import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  extractEmailHintFromCookies,
  formatCookiesAsHeader,
  formatCookiesAsNetscape,
  parseCookieInput,
  summarizeCookieExpiry,
} from "../shared/cookies";
import {
  decryptBackupEnvelope,
  encryptBackupPayload,
} from "../shared/crypto-sync";
import { evaluateAccountQuota, formatRemainingExpiry } from "../shared/quota";
import type { MuseAccountRecord } from "../shared/types";

describe("Cookies 解析、导出、邮箱提取与有效期汇总", () => {
  it("支持 JSON / Netscape / Cookie Header 并过滤非 Muse 域名", () => {
    const futureSec = Math.floor(Date.now() / 1000) + 86400 * 30;
    const jsonRaw = JSON.stringify([
      { name: "muse_session", value: "abc", domain: ".muse.ai", path: "/", secure: true, httpOnly: true, expirationDate: futureSec },
      { name: "c_user", value: "12345", domain: ".meta.com", path: "/", secure: true, httpOnly: false, expirationDate: futureSec },
      { name: "evil", value: "x", domain: ".other-site.com", path: "/", secure: true, expirationDate: futureSec },
    ]);
    const rJson = parseCookieInput(jsonRaw);
    assert.equal(rJson.format, "json");
    assert.equal(rJson.cookies.length, 2);
    assert.equal(rJson.skippedOutOfScope, 1);

    const netscapeText = formatCookiesAsNetscape(rJson.cookies);
    const rNet = parseCookieInput(netscapeText);
    assert.equal(rNet.format, "netscape");
    assert.equal(rNet.cookies.length, 2);
    assert.equal(rNet.cookies.find((c) => c.name === "muse_session")?.httpOnly, true);

    const hdr = formatCookiesAsHeader(rJson.cookies, "muse.ai");
    assert.ok(hdr.includes("muse_session=abc"));
    const rHdr = parseCookieInput(`Cookie: ${hdr}`);
    assert.equal(rHdr.format, "header");
    assert.equal(rHdr.cookies.length, 1);
  });

  it("从 JWT Cookie 提取邮箱并汇总认证 Cookie 剩余有效期", () => {
    const now = Date.now();
    const jwtPayload = Buffer.from(JSON.stringify({ email: "alice@gmail.com" })).toString("base64url");
    const cookies = [
      {
        name: "_ga",
        value: "GA1.2.123",
        domain: ".muse.ai",
        path: "/",
        secure: false,
        httpOnly: false,
        expirationDate: Math.floor((now + 86400_000 * 365) / 1000),
      },
      {
        name: "muse_auth_token",
        value: `hdr.${jwtPayload}.sig`,
        domain: ".muse.ai",
        path: "/",
        secure: true,
        httpOnly: true,
        expirationDate: Math.floor((now + 86400_000 * 14) / 1000),
      },
    ];
    assert.equal(extractEmailHintFromCookies(cookies), "alice@gmail.com");
    const exp = summarizeCookieExpiry(cookies, now);
    assert.equal(exp.sessionOnly, false);
    assert.ok(exp.expiresAtMs && exp.expiresAtMs - now < 15 * 86400_000);
    assert.match(formatRemainingExpiry(exp.expiresAtMs, exp.sessionOnly, now).text, /剩余 1[34] 天/);
  });
});

describe("单号额度评估", () => {
  const mkAcc = (id: string, alias: string, usedPct: number, extraPct?: number): MuseAccountRecord => ({
    id,
    alias,
    email: `${alias}@test.com`,
    displayName: null,
    note: "",
    createdAtMs: 1,
    autoAlias: false,
    proxyUrl: null,
    timezone: null,
    avatarUrl: null,
    quotaText: `已使用 ${usedPct}%`,
    quotaPercent: 100 - usedPct,
    quotaDetail: {
      planLabel: "Muse Pro",
      planValue: `已使用 ${usedPct}%`,
      planSubtext: null,
      planUsedPercent: usedPct,
      extraLabel: extraPct !== undefined ? "额外额度" : null,
      extraValue: extraPct !== undefined ? `已使用 ${extraPct}%` : null,
      extraSubtext: null,
      extraUsedPercent: extraPct ?? null,
    },
    authState: "authenticated",
    cookieExpiresAtMs: null,
    cookieSessionOnly: false,
    lastSyncedAtMs: null,
  });

  it("准确区分基础额度耗尽与额外额度可用状态", () => {
    const a1 = mkAcc("a1", "Muse1", 100);
    const a2 = mkAcc("a2", "Muse2", 20);
    const a3 = mkAcc("a3", "Muse3", 100, 10);

    assert.equal(evaluateAccountQuota(a1).depleted, true);
    assert.equal(evaluateAccountQuota(a2).depleted, false);
    assert.equal(evaluateAccountQuota(a2).stickyOk, true);
    assert.equal(evaluateAccountQuota(a3).depleted, false);
  });
});

describe("本地 AES-256-GCM 加密备份 (.musebackup)", () => {
  it("支持加密导出/解密还原并拒绝错误口令或损坏 IV", () => {
    const env = encryptBackupPayload(
      {
        version: 1,
        exportedAtMs: Date.now(),
        accounts: [],
        accountCookies: {},
      },
      "my-secret-pass"
    );
    const decrypted = decryptBackupEnvelope(JSON.stringify(env), "my-secret-pass");
    assert.equal(decrypted.version, 1);
    assert.throws(() => decryptBackupEnvelope(JSON.stringify(env), "wrong-pass"));
    const badIv = { ...env, iv: Buffer.from("short").toString("base64") };
    assert.throws(() => decryptBackupEnvelope(JSON.stringify(badIv), "my-secret-pass"));
    const hugeIter = { ...env, iterations: 2_147_483_647 };
    assert.equal(decryptBackupEnvelope(JSON.stringify(hugeIter), "my-secret-pass").version, 1);
  });
});
