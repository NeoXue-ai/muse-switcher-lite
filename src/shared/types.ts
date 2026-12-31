export interface QuotaDetail {
  planLabel: string;
  planValue: string;
  planSubtext: string | null;
  planUsedPercent: number | null;
  extraLabel: string | null;
  extraValue: string | null;
  extraSubtext: string | null;
  extraUsedPercent: number | null;
}

export interface MuseAccountRecord {
  id: string;
  alias: string;
  email: string | null;
  displayName: string | null;
  note: string;
  createdAtMs: number;
  autoAlias: boolean;
  proxyUrl: string | null;
  timezone: string | null;
  avatarUrl: string | null;
  quotaText: string | null;
  quotaPercent: number | null;
  quotaDetail: QuotaDetail | null;
  authState: "unknown" | "authenticated" | "logged_out";
  cookieExpiresAtMs: number | null;
  cookieSessionOnly: boolean;
  lastSyncedAtMs: number | null;
  pinned?: boolean;
  tags?: string[];
  emailLocked?: boolean;
}

export interface AccountPageError {
  accountId: string;
  message: string;
}

export interface AccountBotState {
  accountId: string;
  status: "idle" | "working" | "needs_auth";
  autoApproveCount?: number;
  autoCredCount?: number;
}

export interface CredentialFillRule {
  id: string;
  domainPattern: string;
  username: string;
  password: string;
}

export interface DownloadItemRecord {
  id: string;
  filename: string;
  path: string;
  receivedBytes: number;
  totalBytes: number;
  status: "downloading" | "done" | "error" | "canceled";
  error?: string | null;
  updatedAtMs: number;
}

export interface CookieSpec {
  name: string;
  value: string;
  domain: string;
  path: string;
  secure: boolean;
  httpOnly: boolean;
  sameSite?: "lax" | "strict" | "none" | "unspecified";
  expirationDate?: number;
  hostOnly?: boolean;
  session?: boolean;
}

export interface CookieExpirySummary {
  expiresAtMs: number | null;
  sessionOnly: boolean;
}

export interface ProxyTestResult {
  ok: boolean;
  latencyMs: number;
  statusCode: number | null;
  targetHost: string;
  usedProxy: boolean;
  message: string;
  exitIp?: string | null;
  exitCountry?: string | null;
  exitIpError?: string | null;
}

export interface SyncImportSummary {
  addedAccounts: number;
  updatedAccounts: number;
  importedCookieAccounts: number;
}

export type AppSection = "accounts" | "settings";

export interface AppSettings {
  theme: "system" | "light" | "dark";
  minimizeToTray: boolean;
  enableQuotaProbe: boolean;
  autoApprove: boolean;
  autoApprovePreferAlways: boolean;
  autoApproveAllPermissions: boolean;
  autoApproveCooldownMs: number;
  autoApproveExtraDanger: string;
  autoFillCreds: boolean;
  autoFillCredsUsername: string;
  autoFillCredsPassword: string;
  autoFillCredsSaveToStore: boolean;
  autoFillCredsAutoSubmit: boolean;
  autoFillCredsSilent: boolean;
  autoFillCredsRules: CredentialFillRule[];
  isolateSameProxyKeepAlive: boolean;
  sameProxyWarmLimit: number;
  proxyConflictAlertMode: "soft" | "strict" | "off";
  pauseBackgroundConnections: boolean;
  desktopNotifications: boolean;
  silentSyncIntervalMins: number;
  downloadDir: string;
}

export interface ManagerSnapshot {
  platform: string;
  appVersion: string;
  activeSection: AppSection;
  accounts: MuseAccountRecord[];
  activeAccountId: string | null;
  warmAccountIds: string[];
  accountErrors: AccountPageError[];
  accountBotStates: AccountBotState[];
  syncingAccountIds: string[];
  settings: AppSettings;
  notice: string | null;
  userDataDir: string;
  downloads: DownloadItemRecord[];
}
