import type {
  AppSection,
  AppSettings,
  ManagerSnapshot,
  ProxyTestResult,
  SyncImportSummary,
} from "../shared/types";

export interface MuseDesktopApi {
  getSnapshot: () => Promise<ManagerSnapshot>;
  onSnapshot: (cb: (snap: ManagerSnapshot) => void) => () => void;
  setSection: (section: AppSection) => Promise<ManagerSnapshot>;
  setModalOpen: (open: boolean) => Promise<void>;
  setSidebarCollapsed: (collapsed: boolean) => Promise<void>;
  reportStageLayout: (layout: {
    sidebarWidth: number | null;
    railHoverExpanded?: boolean;
  }) => Promise<void>;
  startWindowDrag: () => Promise<void>;
  toggleWindowZoom: () => Promise<void>;
  setSplitView: (
    secondaryAccountId: string | null,
    ratio?: number
  ) => Promise<{ secondaryAccountId: string | null; ratio: number }>;
  setActiveMuseZoom: (deltaOrZero: number) => Promise<{ zoomPercent: number }>;
  freeBackgroundMemory: () => Promise<{ freed: number; warmCount: number }>;
  sendTestNotification: () => Promise<{ ok: boolean; error?: string }>;

  createAccount: (payload: {
    alias?: string;
    note?: string;
    proxyUrl?: string;
    timezone?: string;
    cookieText?: string;
    tags?: string[];
    pinned?: boolean;
  }) => Promise<ManagerSnapshot>;
  selectAccount: (accountId: string) => Promise<ManagerSnapshot>;
  updateAccount: (payload: {
    accountId: string;
    alias?: string;
    email?: string | null;
    note?: string;
    proxyUrl?: string | null;
    timezone?: string | null;
    cookieText?: string;
    tags?: string[];
    pinned?: boolean;
  }) => Promise<ManagerSnapshot>;
  togglePinAccount: (accountId: string) => Promise<ManagerSnapshot>;
  deleteAccount: (accountId: string) => Promise<ManagerSnapshot>;
  reorderAccounts: (orderedIds: string[]) => Promise<ManagerSnapshot>;
  clearAccountSession: (accountId: string) => Promise<ManagerSnapshot>;
  refreshAccountQuota: (accountId?: string) => Promise<ManagerSnapshot>;
  copyAccountCookies: (
    accountId: string,
    format: "json" | "netscape" | "header"
  ) => Promise<{ count: number; format: string }>;
  testProxy: (proxyUrl: string) => Promise<ProxyTestResult>;
  reloadActiveMuse: () => Promise<void>;
  navigateActiveMuse: (action: "back" | "forward" | "home") => Promise<void>;
  copyActiveMuseUrl: (writeClipboard?: boolean) => Promise<{ url: string }>;
  openMetaAccountCenter: (accountId: string) => Promise<ManagerSnapshot>;
  openExternalUrl: (url: string) => Promise<void>;
  revealDownload: (path?: string) => Promise<boolean>;
  cancelDownload: (id: string) => Promise<ManagerSnapshot>;
  clearFinishedDownloads: () => Promise<ManagerSnapshot>;
  pickDownloadDir: () => Promise<string | null>;
  openDataDir: () => Promise<boolean>;

  updateSettings: (patch: Partial<AppSettings>) => Promise<ManagerSnapshot>;
  exportEncryptedBackup: (
    passphrase: string
  ) => Promise<{ savedPath: string | null; accountCount: number; cookieAccountCount: number }>;
  importEncryptedBackup: (
    passphrase: string
  ) => Promise<{ snapshot: ManagerSnapshot; summary: SyncImportSummary | null }>;
}

declare global {
  interface Window {
    webkit?: {
      messageHandlers?: {
        museBridge?: {
          postMessage: (msg: { method: string; args: unknown[] }) => Promise<unknown>;
        };
      };
    };
    __museOnSnapshot?: (snap: ManagerSnapshot) => void;
    __museCollapseRailIfHoverExpanded?: () => void;
  }
}

const listeners = new Set<(snap: ManagerSnapshot) => void>();
window.__museOnSnapshot = (snap: ManagerSnapshot) => {
  for (const cb of listeners) cb(snap);
};

async function invoke<T>(method: string, ...args: unknown[]): Promise<T> {
  const macHandler = window.webkit?.messageHandlers?.museBridge;
  if (macHandler) {
    return (await macHandler.postMessage({ method, args })) as T;
  }
  throw new Error("请在 Muse Switcher Lite macOS 客户端中运行");
}

export function createNativeMuseApi(): MuseDesktopApi {
  return {
    getSnapshot: () => invoke("getSnapshot"),
    onSnapshot: (cb) => {
      listeners.add(cb);
      return () => listeners.delete(cb);
    },
    setSection: (section) => invoke("setSection", section),
    setModalOpen: (open) => invoke("setModalOpen", open),
    setSidebarCollapsed: (collapsed) => invoke("setSidebarCollapsed", collapsed),
    reportStageLayout: (layout) => invoke("reportStageLayout", layout),
    startWindowDrag: () => invoke("startWindowDrag"),
    toggleWindowZoom: () => invoke("toggleWindowZoom"),
    setSplitView: (secondaryAccountId, ratio) =>
      invoke("setSplitView", secondaryAccountId ?? "", typeof ratio === "number" ? ratio : -1),
    setActiveMuseZoom: (deltaOrZero) => invoke("setActiveMuseZoom", Number(deltaOrZero)),
    freeBackgroundMemory: () => invoke("freeBackgroundMemory"),
    sendTestNotification: () => invoke("sendTestNotification"),

    createAccount: (payload) => invoke("createAccount", payload),
    selectAccount: (accountId) => invoke("selectAccount", accountId),
    updateAccount: (payload) => invoke("updateAccount", payload),
    togglePinAccount: (accountId) => invoke("togglePinAccount", accountId),
    deleteAccount: (accountId) => invoke("deleteAccount", accountId),
    reorderAccounts: (orderedIds) => invoke("reorderAccounts", orderedIds),
    clearAccountSession: (accountId) => invoke("clearAccountSession", accountId),
    refreshAccountQuota: (accountId) => invoke("refreshAccountQuota", accountId ?? ""),
    copyAccountCookies: (accountId, format) => invoke("copyAccountCookies", accountId, format),
    testProxy: (proxyUrl) => invoke("testProxy", proxyUrl),
    reloadActiveMuse: () => invoke("reloadActiveMuse"),
    navigateActiveMuse: (action) => invoke("navigateActiveMuse", action),
    copyActiveMuseUrl: (writeClipboard) =>
      writeClipboard === undefined ? invoke("copyActiveMuseUrl") : invoke("copyActiveMuseUrl", writeClipboard),
    openMetaAccountCenter: (accountId) => invoke("openMetaAccountCenter", accountId),
    openExternalUrl: (url) => invoke("openExternalUrl", url),
    revealDownload: (path) => invoke("revealDownload", path ?? ""),
    cancelDownload: (id) => invoke("cancelDownload", id),
    clearFinishedDownloads: () => invoke("clearFinishedDownloads"),
    pickDownloadDir: () => invoke("pickDownloadDir"),
    openDataDir: () => invoke("openDataDir"),

    updateSettings: (patch) => invoke("updateSettings", patch),
    exportEncryptedBackup: (passphrase) => invoke("exportEncryptedBackup", passphrase),
    importEncryptedBackup: (passphrase) => invoke("importEncryptedBackup", passphrase),
  };
}
