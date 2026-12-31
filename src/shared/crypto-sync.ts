import crypto from "node:crypto";
import type { CookieSpec, MuseAccountRecord } from "./types";

export interface EncryptedBackupEnvelope {
  format: "muse-switcher-backup-v1";
  kdf: "pbkdf2-sha256";
  iterations: number;
  salt: string;
  iv: string;
  tag: string;
  ciphertext: string;
  exportedAtMs: number;
  summary: {
    accountCount: number;
    cookieAccountCount: number;
    groupCount: number;
    skillCount: number;
    pluginCount: number;
  };
}

export interface BackupPayload {
  version: number;
  exportedAtMs: number;
  accounts: MuseAccountRecord[];
  accountCookies: Record<string, CookieSpec[]>;
}

const PBKDF2_ITERATIONS = 120_000;

export function encryptBackupPayload(
  payload: BackupPayload,
  passphrase: string
): EncryptedBackupEnvelope {
  const cleanPass = passphrase.trim();
  if (cleanPass.length < 4) {
    throw new Error("加密口令长度至少需要 4 位");
  }
  const salt = crypto.randomBytes(16);
  const iv = crypto.randomBytes(12);
  const key = crypto.pbkdf2Sync(cleanPass, salt, PBKDF2_ITERATIONS, 32, "sha256");
  const cipher = crypto.createCipheriv("aes-256-gcm", key, iv);
  const plaintext = Buffer.from(JSON.stringify(payload), "utf8");
  const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  const tag = cipher.getAuthTag();

  const cookieAccountCount = Object.values(payload.accountCookies).filter(
    (list) => Array.isArray(list) && list.length > 0
  ).length;

  return {
    format: "muse-switcher-backup-v1",
    kdf: "pbkdf2-sha256",
    iterations: PBKDF2_ITERATIONS,
    salt: salt.toString("base64"),
    iv: iv.toString("base64"),
    tag: tag.toString("base64"),
    ciphertext: encrypted.toString("base64"),
    exportedAtMs: payload.exportedAtMs,
    summary: {
      accountCount: payload.accounts.length,
      cookieAccountCount,
      groupCount: 0,
      skillCount: 0,
      pluginCount: 0,
    },
  };
}

export function decryptBackupEnvelope(
  rawJson: string,
  passphrase: string
): BackupPayload {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawJson.trim());
  } catch {
    throw new Error("备份文件不是合法的 JSON 格式");
  }
  if (!parsed || typeof parsed !== "object") {
    throw new Error("备份文件内容格式无效");
  }
  const env = parsed as Partial<EncryptedBackupEnvelope>;
  if (env.format !== "muse-switcher-backup-v1") {
    throw new Error("不支持的备份文件格式（需要 .musebackup 加密备份）");
  }
  const cleanPass = passphrase.trim();
  if (cleanPass.length < 4) {
    throw new Error("请输入至少 4 位解密口令");
  }
  try {
    const salt = Buffer.from(env.salt || "", "base64");
    const iv = Buffer.from(env.iv || "", "base64");
    const tag = Buffer.from(env.tag || "", "base64");
    const ciphertext = Buffer.from(env.ciphertext || "", "base64");
    if (salt.length < 16 || iv.length !== 12 || tag.length !== 16) {
      throw new Error("备份加密参数无效");
    }
    const iterations =
      typeof env.iterations === "number" &&
      Number.isInteger(env.iterations) &&
      env.iterations >= 10_000 &&
      env.iterations <= 1_000_000
        ? env.iterations
        : PBKDF2_ITERATIONS;
    const key = crypto.pbkdf2Sync(cleanPass, salt, iterations, 32, "sha256");
    const decipher = crypto.createDecipheriv("aes-256-gcm", key, iv);
    decipher.setAuthTag(tag);
    const decrypted = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString("utf8");
    const payload = JSON.parse(decrypted) as BackupPayload;
    if (!payload || !Array.isArray(payload.accounts)) {
      throw new Error("备份数据结构损坏");
    }
    return payload;
  } catch (err) {
    if (err instanceof Error && err.message.includes("损坏")) throw err;
    throw new Error("解密失败：口令不正确或备份文件已损坏");
  }
}
