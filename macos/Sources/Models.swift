import Foundation

struct QuotaDetail: Codable, Equatable {
  var planLabel: String
  var planValue: String
  var planSubtext: String?
  var planUsedPercent: Int?
  var extraLabel: String?
  var extraValue: String?
  var extraSubtext: String?
  var extraUsedPercent: Int?
}

struct MuseAccountRecord: Codable, Equatable {
  var id: String
  var alias: String
  var email: String?
  var displayName: String?
  var note: String
  var createdAtMs: Int64
  var autoAlias: Bool
  var proxyUrl: String?
  var timezone: String?
  var avatarUrl: String?
  var quotaText: String?
  var quotaPercent: Int?
  var quotaDetail: QuotaDetail?
  var authState: String // "unknown" | "authenticated" | "logged_out"
  var cookieExpiresAtMs: Int64?
  var cookieSessionOnly: Bool
  var lastSyncedAtMs: Int64?
  var pinned: Bool = false
  var tags: [String] = []
  var emailLocked: Bool = false

  enum CodingKeys: String, CodingKey {
    case id, alias, email, displayName, note, createdAtMs, autoAlias, proxyUrl, timezone
    case avatarUrl, quotaText, quotaPercent, quotaDetail, authState, cookieExpiresAtMs
    case cookieSessionOnly, lastSyncedAtMs, pinned, tags, emailLocked
  }

  init(
    id: String, alias: String, email: String?, displayName: String?, note: String,
    createdAtMs: Int64, autoAlias: Bool, proxyUrl: String?, timezone: String?,
    avatarUrl: String?, quotaText: String?, quotaPercent: Int?, quotaDetail: QuotaDetail?,
    authState: String, cookieExpiresAtMs: Int64?, cookieSessionOnly: Bool, lastSyncedAtMs: Int64?,
    pinned: Bool = false, tags: [String] = [], emailLocked: Bool = false
  ) {
    self.id = id; self.alias = alias; self.email = email; self.displayName = displayName
    self.note = note; self.createdAtMs = createdAtMs; self.autoAlias = autoAlias
    self.proxyUrl = proxyUrl; self.timezone = timezone; self.avatarUrl = avatarUrl
    self.quotaText = quotaText; self.quotaPercent = quotaPercent; self.quotaDetail = quotaDetail
    self.authState = authState; self.cookieExpiresAtMs = cookieExpiresAtMs
    self.cookieSessionOnly = cookieSessionOnly; self.lastSyncedAtMs = lastSyncedAtMs
    self.pinned = pinned; self.tags = tags; self.emailLocked = emailLocked
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    alias = try c.decode(String.self, forKey: .alias)
    email = try c.decodeIfPresent(String.self, forKey: .email)
    displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
    note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? nowMs()
    autoAlias = try c.decodeIfPresent(Bool.self, forKey: .autoAlias) ?? false
    proxyUrl = try c.decodeIfPresent(String.self, forKey: .proxyUrl)
    timezone = try c.decodeIfPresent(String.self, forKey: .timezone)
    avatarUrl = try c.decodeIfPresent(String.self, forKey: .avatarUrl)
    quotaText = try c.decodeIfPresent(String.self, forKey: .quotaText)
    quotaPercent = try c.decodeIfPresent(Int.self, forKey: .quotaPercent)
    quotaDetail = try c.decodeIfPresent(QuotaDetail.self, forKey: .quotaDetail)
    authState = try c.decodeIfPresent(String.self, forKey: .authState) ?? "unknown"
    cookieExpiresAtMs = try c.decodeIfPresent(Int64.self, forKey: .cookieExpiresAtMs)
    cookieSessionOnly = try c.decodeIfPresent(Bool.self, forKey: .cookieSessionOnly) ?? false
    lastSyncedAtMs = try c.decodeIfPresent(Int64.self, forKey: .lastSyncedAtMs)
    pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
    emailLocked = try c.decodeIfPresent(Bool.self, forKey: .emailLocked) ?? false
  }
}

struct AccountPageError: Codable, Equatable {
  var accountId: String
  var message: String
}

struct AccountBotState: Codable, Equatable {
  var accountId: String
  var status: String // "idle" | "working" | "needs_auth"
  var autoApproveCount: Int?
  var autoCredCount: Int?
}

struct CredentialFillRule: Codable, Equatable {
  var id: String
  var domainPattern: String
  var username: String
  var password: String

  init(id: String = UUID().uuidString.lowercased(), domainPattern: String = "", username: String = "", password: String = "") {
    self.id = id
    self.domainPattern = domainPattern
    self.username = username
    self.password = password
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
    domainPattern = try c.decodeIfPresent(String.self, forKey: .domainPattern) ?? ""
    username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
    password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
  }
}

struct DownloadItemRecord: Codable, Equatable {
  var id: String
  var filename: String
  var path: String
  var receivedBytes: Int64
  var totalBytes: Int64
  var status: String // "downloading" | "done" | "error" | "canceled"
  var error: String?
  var updatedAtMs: Int64
}

struct AppSettings: Codable, Equatable {
  var theme: String // "system" | "light" | "dark"
  var minimizeToTray: Bool
  var enableQuotaProbe: Bool
  var autoApprove: Bool
  var autoApprovePreferAlways: Bool
  var autoApproveAllPermissions: Bool
  var autoApproveCooldownMs: Int
  var autoApproveExtraDanger: String
  var autoFillCreds: Bool
  var autoFillCredsUsername: String
  var autoFillCredsPassword: String
  var autoFillCredsSaveToStore: Bool
  var autoFillCredsAutoSubmit: Bool
  var autoFillCredsSilent: Bool
  var autoFillCredsRules: [CredentialFillRule]
  var isolateSameProxyKeepAlive: Bool
  var sameProxyWarmLimit: Int
  var proxyConflictAlertMode: String // "soft" | "strict" | "off"
  var pauseBackgroundConnections: Bool
  var desktopNotifications: Bool
  var silentSyncIntervalMins: Int
  var downloadDir: String

  enum CodingKeys: String, CodingKey {
    case theme, minimizeToTray, enableQuotaProbe
    case autoApprove, autoApprovePreferAlways, autoApproveAllPermissions, autoApproveCooldownMs, autoApproveExtraDanger
    case autoFillCreds, autoFillCredsUsername, autoFillCredsPassword, autoFillCredsSaveToStore, autoFillCredsAutoSubmit, autoFillCredsSilent, autoFillCredsRules
    case isolateSameProxyKeepAlive, sameProxyWarmLimit, proxyConflictAlertMode
    case pauseBackgroundConnections, desktopNotifications, silentSyncIntervalMins, downloadDir
  }

  init(
    theme: String = "system",
    minimizeToTray: Bool = true,
    enableQuotaProbe: Bool = true,
    autoApprove: Bool = false,
    autoApprovePreferAlways: Bool = false,
    autoApproveAllPermissions: Bool = false,
    autoApproveCooldownMs: Int = 4000,
    autoApproveExtraDanger: String = "",
    autoFillCreds: Bool = false,
    autoFillCredsUsername: String = "",
    autoFillCredsPassword: String = "",
    autoFillCredsSaveToStore: Bool = true,
    autoFillCredsAutoSubmit: Bool = true,
    autoFillCredsSilent: Bool = true,
    autoFillCredsRules: [CredentialFillRule] = [],
    isolateSameProxyKeepAlive: Bool = false,
    sameProxyWarmLimit: Int = 2,
    proxyConflictAlertMode: String = "soft",
    pauseBackgroundConnections: Bool = true,
    desktopNotifications: Bool = true,
    silentSyncIntervalMins: Int = 15,
    downloadDir: String = ""
  ) {
    self.theme = theme
    self.minimizeToTray = minimizeToTray
    self.enableQuotaProbe = enableQuotaProbe
    self.autoApprove = autoApprove
    self.autoApprovePreferAlways = autoApprovePreferAlways
    self.autoApproveAllPermissions = autoApproveAllPermissions
    self.autoApproveCooldownMs = autoApproveCooldownMs
    self.autoApproveExtraDanger = autoApproveExtraDanger
    self.autoFillCreds = autoFillCreds
    self.autoFillCredsUsername = autoFillCredsUsername
    self.autoFillCredsPassword = autoFillCredsPassword
    self.autoFillCredsSaveToStore = autoFillCredsSaveToStore
    self.autoFillCredsAutoSubmit = autoFillCredsAutoSubmit
    self.autoFillCredsSilent = autoFillCredsSilent
    self.autoFillCredsRules = autoFillCredsRules
    self.isolateSameProxyKeepAlive = isolateSameProxyKeepAlive
    self.sameProxyWarmLimit = sameProxyWarmLimit
    self.proxyConflictAlertMode = proxyConflictAlertMode
    self.pauseBackgroundConnections = pauseBackgroundConnections
    self.desktopNotifications = desktopNotifications
    self.silentSyncIntervalMins = silentSyncIntervalMins
    self.downloadDir = downloadDir
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? "system"
    minimizeToTray = try c.decodeIfPresent(Bool.self, forKey: .minimizeToTray) ?? true
    enableQuotaProbe = try c.decodeIfPresent(Bool.self, forKey: .enableQuotaProbe) ?? true
    autoApprove = try c.decodeIfPresent(Bool.self, forKey: .autoApprove) ?? false
    autoApprovePreferAlways = try c.decodeIfPresent(Bool.self, forKey: .autoApprovePreferAlways) ?? false
    autoApproveAllPermissions = try c.decodeIfPresent(Bool.self, forKey: .autoApproveAllPermissions) ?? false
    autoApproveCooldownMs = max(1200, min(60_000, try c.decodeIfPresent(Int.self, forKey: .autoApproveCooldownMs) ?? 4000))
    autoApproveExtraDanger = try c.decodeIfPresent(String.self, forKey: .autoApproveExtraDanger) ?? ""
    autoFillCreds = try c.decodeIfPresent(Bool.self, forKey: .autoFillCreds) ?? false
    autoFillCredsUsername = try c.decodeIfPresent(String.self, forKey: .autoFillCredsUsername) ?? ""
    autoFillCredsPassword = try c.decodeIfPresent(String.self, forKey: .autoFillCredsPassword) ?? ""
    autoFillCredsSaveToStore = try c.decodeIfPresent(Bool.self, forKey: .autoFillCredsSaveToStore) ?? true
    autoFillCredsAutoSubmit = try c.decodeIfPresent(Bool.self, forKey: .autoFillCredsAutoSubmit) ?? true
    autoFillCredsSilent = try c.decodeIfPresent(Bool.self, forKey: .autoFillCredsSilent) ?? true
    autoFillCredsRules = try c.decodeIfPresent([CredentialFillRule].self, forKey: .autoFillCredsRules) ?? []
    let iso = try c.decodeIfPresent(Bool.self, forKey: .isolateSameProxyKeepAlive) ?? false
    isolateSameProxyKeepAlive = iso
    sameProxyWarmLimit = try c.decodeIfPresent(Int.self, forKey: .sameProxyWarmLimit) ?? (iso ? 1 : 2)
    let pcam = try c.decodeIfPresent(String.self, forKey: .proxyConflictAlertMode) ?? "soft"
    proxyConflictAlertMode = ["soft", "strict", "off"].contains(pcam) ? pcam : "soft"
    pauseBackgroundConnections = try c.decodeIfPresent(Bool.self, forKey: .pauseBackgroundConnections) ?? true
    desktopNotifications = try c.decodeIfPresent(Bool.self, forKey: .desktopNotifications) ?? true
    silentSyncIntervalMins = max(0, min(120, try c.decodeIfPresent(Int.self, forKey: .silentSyncIntervalMins) ?? 15))
    downloadDir = try c.decodeIfPresent(String.self, forKey: .downloadDir) ?? ""
  }

  func resolveCredential(forSiteHost rawHost: String) -> (username: String, password: String)? {
    let host = rawHost
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
      .split(separator: "/").first.map(String.init) ?? ""
    let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host

    if !cleanHost.isEmpty {
      for rule in autoFillCredsRules {
        let rawPat = rule.domainPattern
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .lowercased()
          .replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression)
          .replacingOccurrences(of: #"^\*\.?"#, with: "", options: .regularExpression)
          .replacingOccurrences(of: #"^\.+"#, with: "", options: .regularExpression)
          .split(separator: "/").first.map(String.init) ?? ""
        let pat = rawPat.hasPrefix("www.") ? String(rawPat.dropFirst(4)) : rawPat
        guard !pat.isEmpty else { continue }
        let matched = cleanHost == pat || cleanHost.hasSuffix(".\(pat)") || (!pat.contains(".") && cleanHost.contains(pat))
        if matched {
          let u = rule.username.trimmingCharacters(in: .whitespacesAndNewlines)
          let p = rule.password
          if !p.isEmpty { return (u, p) }
        }
      }
    }

    let defUser = autoFillCredsUsername.trimmingCharacters(in: .whitespacesAndNewlines)
    let defPass = autoFillCredsPassword
    if !defPass.isEmpty {
      return (defUser, defPass)
    }
    return nil
  }
}

struct CookieSpec: Codable, Equatable {
  var name: String
  var value: String
  var domain: String
  var path: String
  var secure: Bool
  var httpOnly: Bool
  var sameSite: String?
  var expirationDate: Double?
  var hostOnly: Bool?
  var session: Bool?
}

struct CookieExpirySummary {
  var expiresAtMs: Int64?
  var sessionOnly: Bool
}

struct ProxyTestResult: Codable {
  var ok: Bool
  var latencyMs: Int
  var statusCode: Int?
  var targetHost: String
  var usedProxy: Bool
  var message: String
  var exitIp: String? = nil
  var exitCountry: String? = nil
  var exitIpError: String? = nil
}

struct SyncImportSummary: Codable {
  var addedAccounts: Int
  var updatedAccounts: Int
  var importedCookieAccounts: Int
}

struct MuseStoreFile: Codable {
  var version: Int
  var accounts: [MuseAccountRecord]
  var lastActiveAccountId: String?
  var settings: AppSettings

  enum CodingKeys: String, CodingKey {
    case version, accounts, lastActiveAccountId, settings
  }

  init(
    version: Int = 4,
    accounts: [MuseAccountRecord] = [],
    lastActiveAccountId: String? = nil,
    settings: AppSettings = AppSettings()
  ) {
    self.version = version
    self.accounts = accounts
    self.lastActiveAccountId = lastActiveAccountId
    self.settings = settings
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    accounts = try c.decodeIfPresent([MuseAccountRecord].self, forKey: .accounts) ?? []
    lastActiveAccountId = try c.decodeIfPresent(String.self, forKey: .lastActiveAccountId)
    settings = try c.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
  }
}

struct ManagerSnapshot: Codable {
  var platform: String
  var appVersion: String
  var activeSection: String // "accounts" | "settings"
  var accounts: [MuseAccountRecord]
  var activeAccountId: String?
  var warmAccountIds: [String]
  var accountErrors: [AccountPageError]
  var accountBotStates: [AccountBotState]
  var syncingAccountIds: [String]
  var settings: AppSettings
  var notice: String?
  var userDataDir: String
  var downloads: [DownloadItemRecord]
}

func nowMs() -> Int64 {
  Int64(Date().timeIntervalSince1970 * 1000.0)
}

enum StorePersistence {
  static func createDefaultStore() -> MuseStoreFile {
    MuseStoreFile(version: 4, accounts: [], lastActiveAccountId: nil, settings: AppSettings())
  }

  /// Loads existing `muse-switcher-store.json` seamlessly (100% compatible with upstream Muse Switcher stores).
  /// Migrates legacy `plugins["builtin-auto-approve"]` config into flat `settings` fields on first load,
  /// and keeps a one-time `.pre-lite.bak.json` safety backup of the original upstream file.
  static func load(from url: URL) -> MuseStoreFile {
    guard let data = try? Data(contentsOf: url),
          var parsed = try? JSONDecoder().decode(MuseStoreFile.self, from: data) else {
      return createDefaultStore()
    }

    var migrated = false
    if let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      let rawSettings = rawObj["settings"] as? [String: Any] ?? [:]
      if let rawPlugins = rawObj["plugins"] as? [[String: Any]] {
        // Backup original upstream store once before pruning legacy fields on save
        let backupUrl = url.deletingLastPathComponent().appendingPathComponent("muse-switcher-store.pre-lite.bak.json")
        if !FileManager.default.fileExists(atPath: backupUrl.path) {
          try? data.write(to: backupUrl, options: .atomic)
          try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupUrl.path)
        }
        if let autoPl = rawPlugins.first(where: { ($0["id"] as? String) == "builtin-auto-approve" }) {
          if let en = autoPl["enabled"] as? Bool, en {
            parsed.settings.autoApprove = true
          }
          if let cfg = autoPl["config"] as? [String: Any] {
            if rawSettings["autoApprovePreferAlways"] == nil, let preferSingle = cfg["preferSingleAllow"] as? Bool {
              parsed.settings.autoApprovePreferAlways = !preferSingle
              migrated = true
            }
            if rawSettings["autoApproveAllPermissions"] == nil, let allowAll = cfg["allowAllPermissions"] as? Bool {
              parsed.settings.autoApproveAllPermissions = allowAll
              migrated = true
            }
            if rawSettings["autoApproveCooldownMs"] == nil, let cd = (cfg["cooldownMs"] as? NSNumber)?.intValue {
              parsed.settings.autoApproveCooldownMs = max(1200, min(60_000, cd))
              migrated = true
            }
            if rawSettings["autoApproveExtraDanger"] == nil, let extra = cfg["extraDangerKeywords"] as? String {
              parsed.settings.autoApproveExtraDanger = extra
              migrated = true
            }
          }
        }
      }
    }

    if parsed.version < 4 {
      parsed.version = 4
      if parsed.settings.sameProxyWarmLimit < 1 {
        parsed.settings.sameProxyWarmLimit = parsed.settings.isolateSameProxyKeepAlive ? 1 : 2
      }
      migrated = true
    }

    for i in parsed.accounts.indices {
      if parsed.accounts[i].authState == "authenticated" && parsed.accounts[i].alias.hasPrefix("待登录账号") {
        let fallback = parsed.accounts[i].alias.replacingOccurrences(of: "待登录账号", with: "Muse 账号")
        parsed.accounts[i].alias = parsed.accounts[i].email ?? parsed.accounts[i].displayName ?? fallback
        parsed.accounts[i].autoAlias = true
      }
    }

    if migrated {
      saveAtomic(parsed, to: url)
    }
    return parsed
  }

  static func saveAtomic(_ store: MuseStoreFile, to url: URL) {
    let dir = url.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(store) else { return }
    let tmp = dir.appendingPathComponent(".muse-store.tmp.\(UUID().uuidString)")
    do {
      try data.write(to: tmp, options: .atomic)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
      if FileManager.default.fileExists(atPath: url.path) {
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
      } else {
        try FileManager.default.moveItem(at: tmp, to: url)
      }
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    } catch {
      try? FileManager.default.removeItem(at: tmp)
    }
  }
}
