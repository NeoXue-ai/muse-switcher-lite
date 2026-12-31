import CommonCrypto
import CryptoKit
import Foundation
import Network

struct AppError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

// MARK: - Account Proxy Configuration & Connectivity Test

func normalizeAccountProxy(_ raw: String?) throws -> String? {
  let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }
  guard let u = URL(string: trimmed),
        let scheme = u.scheme?.lowercased(),
        ["http", "https", "socks5"].contains(scheme),
        let host = u.host, !host.isEmpty,
        let port = u.port, (1...65535).contains(port) else {
    throw AppError("代理格式无效，示例：http://127.0.0.1:7890 或 socks5://127.0.0.1:7890")
  }
  return "\(scheme)://\(host):\(port)"
}

func makeProxyConfiguration(from proxyUrl: String) -> ProxyConfiguration? {
  guard let u = URL(string: proxyUrl),
        let host = u.host,
        let portNum = u.port,
        let port = NWEndpoint.Port(rawValue: UInt16(portNum)) else {
    return nil
  }
  let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
  if u.scheme?.lowercased() == "socks5" {
    return ProxyConfiguration(socksv5Proxy: endpoint)
  }
  return ProxyConfiguration(httpCONNECTProxy: endpoint)
}

private let exitIpTraceUrl = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!

private func parseCloudflareTrace(_ body: String) -> (ip: String, country: String?)? {
  var ip: String?
  var country: String?
  for line in body.split(separator: "\n") {
    guard let eq = line.firstIndex(of: "=") else { continue }
    let key = line[line.startIndex..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
    let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
    switch key {
    case "ip":
      var v4 = in_addr()
      var v6 = in6_addr()
      if inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1 {
        ip = value
      }
    case "loc":
      if value.count == 2, value.allSatisfy({ $0.isASCII && $0.isLetter }) {
        let code = value.uppercased()
        if code != "XX" { country = code }
      }
    default:
      break
    }
  }
  guard let ip else { return nil }
  return (ip, country)
}

private func lookupExitIp(session: URLSession) async -> (ip: String?, country: String?, error: String?) {
  var req = URLRequest(url: exitIpTraceUrl)
  req.httpMethod = "GET"
  req.timeoutInterval = 10
  do {
    let (data, resp) = try await session.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { return (nil, nil, "查询端点返回 HTTP \(code)") }
    guard data.count <= 8 * 1024 else { return (nil, nil, "查询端点响应过大，已放弃解析") }
    guard let parsed = parseCloudflareTrace(String(decoding: data, as: UTF8.self)) else {
      return (nil, nil, "响应里没有有效的出口 IP")
    }
    return (parsed.ip, parsed.country, nil)
  } catch {
    return (nil, nil, error.localizedDescription)
  }
}

func testAccountProxy(_ rawProxy: String?) async throws -> ProxyTestResult {
  let proxyUrl = try normalizeAccountProxy(rawProxy)
  let targetHost = "muse.ai"
  let start = Date()

  if proxyUrl == nil {
    var req = URLRequest(url: URL(string: "https://muse.ai/")!)
    req.httpMethod = "HEAD"
    req.timeoutInterval = 8
    do {
      let (_, resp) = try await URLSession.shared.data(for: req)
      let ms = Int(Date().timeIntervalSince(start) * 1000)
      let code = (resp as? HTTPURLResponse)?.statusCode
      return ProxyTestResult(ok: true, latencyMs: ms, statusCode: code, targetHost: targetHost, usedProxy: false, message: "系统网络连通 · \(ms) ms (HTTP \(code ?? 200))")
    } catch {
      let ms = Int(Date().timeIntervalSince(start) * 1000)
      return ProxyTestResult(ok: false, latencyMs: ms, statusCode: nil, targetHost: targetHost, usedProxy: false, message: "连接失败（\(error.localizedDescription)，耗时 \(ms) ms）")
    }
  }

  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = 8
  cfg.timeoutIntervalForResource = 10
  guard let p = proxyUrl, let u = URL(string: p), let host = u.host, let port = u.port else {
    return ProxyTestResult(ok: false, latencyMs: 0, statusCode: nil, targetHost: targetHost, usedProxy: true, message: "代理配置无效，未发起连接")
  }
  if u.scheme?.lowercased() == "socks5" {
    cfg.connectionProxyDictionary = [
      kCFNetworkProxiesSOCKSEnable as String: 1,
      kCFNetworkProxiesSOCKSProxy as String: host,
      kCFNetworkProxiesSOCKSPort as String: port,
    ]
  } else {
    cfg.connectionProxyDictionary = [
      kCFNetworkProxiesHTTPEnable as String: 1,
      kCFNetworkProxiesHTTPProxy as String: host,
      kCFNetworkProxiesHTTPPort as String: port,
      kCFNetworkProxiesHTTPSEnable as String: 1,
      kCFNetworkProxiesHTTPSProxy as String: host,
      kCFNetworkProxiesHTTPSPort as String: port,
    ]
  }

  let session = URLSession(configuration: cfg)
  defer { session.invalidateAndCancel() }
  var req = URLRequest(url: URL(string: "https://muse.ai/")!)
  req.httpMethod = "HEAD"
  var result: ProxyTestResult
  do {
    let (_, resp) = try await session.data(for: req)
    let ms = Int(Date().timeIntervalSince(start) * 1000)
    let code = (resp as? HTTPURLResponse)?.statusCode
    result = ProxyTestResult(ok: true, latencyMs: ms, statusCode: code, targetHost: targetHost, usedProxy: true, message: "代理连通 · \(ms) ms (HTTP \(code ?? 200))")
  } catch {
    let ms = Int(Date().timeIntervalSince(start) * 1000)
    result = ProxyTestResult(ok: false, latencyMs: ms, statusCode: nil, targetHost: targetHost, usedProxy: true, message: "代理不可用（\(error.localizedDescription)，耗时 \(ms) ms）")
  }
  let exit = await lookupExitIp(session: session)
  result.exitIp = exit.ip
  result.exitCountry = exit.country
  result.exitIpError = exit.error
  return result
}

// MARK: - Muse Cookie Parsing, Export & Expiry

let MUSE_ALLOWED_COOKIE_DOMAINS: [String] = [
  "muse.ai", "meta.com", "meta.ai", "metaaiusercontent.com", "ecto1usercontent.com",
  "meta-agents-apps.workers.dev", "facebook.com", "fbsbx.com", "fbcdn.net", "fb.com",
  "instagram.com", "cdninstagram.com", "appleid.apple.com", "idmsa.apple.com",
]

func hostMatchesDomain(_ host: String, _ domain: String) -> Bool {
  let h = host.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." }).lowercased()
  let d = domain.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." }).lowercased()
  guard !h.isEmpty, !d.isEmpty else { return false }
  return h == d || h.hasSuffix(".\(d)")
}

func isMuseAllowedCookieDomain(_ domain: String) -> Bool {
  MUSE_ALLOWED_COOKIE_DOMAINS.contains { hostMatchesDomain(domain, $0) }
}

func parseCookieInput(_ rawText: String, defaultDomain: String = ".muse.ai") throws -> [CookieSpec] {
  let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { throw AppError("Cookie 内容为空") }
  let nowSec = Date().timeIntervalSince1970
  var rawSpecs: [CookieSpec] = []

  if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
    guard let data = trimmed.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) else {
      throw AppError("Cookie JSON 语法无效，请检查粘贴内容")
    }
    let arr: [[String: Any]]
    if let direct = obj as? [[String: Any]] {
      arr = direct
    } else if let dict = obj as? [String: Any], let inner = dict["cookies"] as? [[String: Any]] {
      arr = inner
    } else {
      throw AppError("JSON 必须是 Cookie 数组或包含 cookies 数组的对象")
    }
    for item in arr {
      guard let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
      let value = (item["value"] as? String) ?? "\(item["value"] ?? "")"
      var domain = ((item["domain"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if domain.isEmpty, let urlStr = item["url"] as? String, let u = URL(string: urlStr) {
        domain = u.host ?? ""
      }
      if domain.isEmpty { domain = defaultDomain }
      let rawPath = (item["path"] as? String) ?? "/"
      let path = name.hasPrefix("__Host-") ? "/" : (rawPath.hasPrefix("/") ? rawPath : "/")
      var exp: Double? = nil
      for k in ["expirationDate", "expires", "expiry"] {
        if let n = item[k] as? Double, n > 0 { exp = n > 1e11 ? n / 1000.0 : n; break }
        if let n = item[k] as? Int, n > 0 { exp = n > 100_000_000_000 ? Double(n) / 1000.0 : Double(n); break }
      }
      let hostOnly = (item["hostOnly"] as? Bool) ?? name.hasPrefix("__Host-")
      let cleanDomain = hostOnly ? String(domain.drop(while: { $0 == "." })) : domain
      rawSpecs.append(CookieSpec(
        name: name,
        value: value,
        domain: cleanDomain,
        path: path,
        secure: (item["secure"] as? Bool ?? false) || name.hasPrefix("__Host-") || name.hasPrefix("__Secure-"),
        httpOnly: item["httpOnly"] as? Bool ?? false,
        sameSite: ((item["sameSite"] as? String) ?? "unspecified").lowercased(),
        expirationDate: exp,
        hostOnly: hostOnly,
        session: (item["session"] as? Bool ?? false) || exp == nil
      ))
    }
  } else if trimmed.contains("\t") && trimmed.split(whereSeparator: \.isNewline).contains(where: {
    let s = String($0).replacingOccurrences(of: "#HttpOnly_", with: "", options: [.caseInsensitive, .anchored])
    return !s.hasPrefix("#") && s.components(separatedBy: "\t").count >= 7
  }) {
    for rawLine in trimmed.split(whereSeparator: \.isNewline) {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      let isHttpOnly = line.lowercased().hasPrefix("#httponly_")
      if line.hasPrefix("#") && !isHttpOnly { continue }
      let body = isHttpOnly ? String(line.dropFirst(10)) : line
      let parts = body.components(separatedBy: "\t")
      if parts.count < 7 { continue }
      let name = parts[5].trimmingCharacters(in: .whitespaces)
      if name.isEmpty { continue }
      let value = parts[6...].joined(separator: "\t")
      let includeSub = parts[1].trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"
      let rawDom = parts[0].trimmingCharacters(in: .whitespaces)
      let hostOnly = name.hasPrefix("__Host-") || (!includeSub && !rawDom.hasPrefix("."))
      let domain = hostOnly ? String(rawDom.drop(while: { $0 == "." })) : rawDom
      let expVal = Double(parts[4].trimmingCharacters(in: .whitespaces))
      let exp: Double? = (expVal != nil && expVal! > 0) ? (expVal! > 1e11 ? expVal! / 1000.0 : expVal!) : nil
      rawSpecs.append(CookieSpec(
        name: name,
        value: value,
        domain: domain,
        path: name.hasPrefix("__Host-") ? "/" : (parts[2].trimmingCharacters(in: .whitespaces).isEmpty ? "/" : parts[2].trimmingCharacters(in: .whitespaces)),
        secure: parts[3].trimmingCharacters(in: .whitespaces).uppercased() == "TRUE" || name.hasPrefix("__Host-") || name.hasPrefix("__Secure-"),
        httpOnly: isHttpOnly,
        sameSite: "lax",
        expirationDate: exp,
        hostOnly: hostOnly,
        session: exp == nil
      ))
    }
  } else {
    var cleaned = trimmed
    if cleaned.lowercased().hasPrefix("cookie:") {
      cleaned = String(cleaned.dropFirst(7))
    }
    cleaned = cleaned.replacingOccurrences(of: "\r\n", with: "; ").replacingOccurrences(of: "\n", with: "; ")
    for seg in cleaned.split(separator: ";") {
      let s = seg.trimmingCharacters(in: .whitespaces)
      guard let eq = s.firstIndex(of: "=") else { continue }
      let name = String(s[..<eq]).trimmingCharacters(in: .whitespaces)
      let value = String(s[s.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty else { continue }
      let isHost = name.hasPrefix("__Host-")
      rawSpecs.append(CookieSpec(
        name: name,
        value: value,
        domain: isHost ? String(defaultDomain.drop(while: { $0 == "." })) : defaultDomain,
        path: "/",
        secure: true,
        httpOnly: false,
        sameSite: "lax",
        expirationDate: nil,
        hostOnly: isHost,
        session: true
      ))
    }
  }

  var skippedOutOfScope = 0
  var skippedExpired = 0
  var dedup: [String: CookieSpec] = [:]
  var order: [String] = []
  for spec in rawSpecs {
    if !isMuseAllowedCookieDomain(spec.domain) { skippedOutOfScope += 1; continue }
    if let exp = spec.expirationDate, exp <= nowSec { skippedExpired += 1; continue }
    let key = "\(spec.domain.lowercased())|\(spec.path)|\(spec.name)"
    if dedup[key] == nil { order.append(key) }
    dedup[key] = spec
  }
  let cookies = order.compactMap { dedup[$0] }
  if cookies.isEmpty {
    if skippedOutOfScope > 0 {
      throw AppError("未找到属于 muse.ai / meta.com 域名的有效 Cookie（已过滤 \(skippedOutOfScope) 个其他站点 Cookie）")
    }
    if skippedExpired > 0 {
      throw AppError("解析到的 \(skippedExpired) 个 Cookie 均已过期，请重新导出")
    }
    throw AppError("未能解析出有效 Cookie，支持 JSON、Netscape cookies.txt 或 Cookie 请求头")
  }
  return cookies
}

func makeHTTPCookie(from spec: CookieSpec) -> HTTPCookie? {
  var props: [HTTPCookiePropertyKey: Any] = [
    .name: spec.name,
    .value: spec.value,
    .path: spec.path.isEmpty ? "/" : spec.path,
  ]
  if spec.hostOnly == true || spec.name.hasPrefix("__Host-") {
    let host = String(spec.domain.drop(while: { $0 == "." })).trimmingCharacters(in: .whitespacesAndNewlines)
    let rawPath = spec.path.isEmpty ? "/" : spec.path
    var comps = URLComponents()
    comps.scheme = spec.secure ? "https" : "http"
    comps.host = host
    comps.path = rawPath.hasPrefix("/") ? rawPath : "/\(rawPath)"
    guard let origin = comps.url else { return nil }
    props[.originURL] = origin
  } else {
    props[.domain] = spec.domain
  }
  if spec.secure { props[.secure] = "TRUE" }
  if spec.httpOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
  if spec.session != true, let exp = spec.expirationDate {
    props[.expires] = Date(timeIntervalSince1970: exp)
  }
  if let ss = spec.sameSite?.lowercased() {
    if ss == "lax" { props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax }
    else if ss == "strict" { props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict }
  }
  return HTTPCookie(properties: props)
}

func cookieSpec(from cookie: HTTPCookie) -> CookieSpec {
  CookieSpec(
    name: cookie.name,
    value: cookie.value,
    domain: cookie.domain,
    path: cookie.path,
    secure: cookie.isSecure,
    httpOnly: cookie.isHTTPOnly,
    sameSite: cookie.sameSitePolicy == .sameSiteStrict ? "strict" : (cookie.sameSitePolicy == .sameSiteLax ? "lax" : "unspecified"),
    expirationDate: cookie.expiresDate?.timeIntervalSince1970,
    hostOnly: !cookie.domain.hasPrefix("."),
    session: cookie.isSessionOnly
  )
}

func formatCookiesAsNetscape(_ cookies: [CookieSpec]) -> String {
  var lines = ["# Netscape HTTP Cookie File", "# Exported by Muse Switcher Lite"]
  for c in cookies {
    let prefix = c.httpOnly ? "#HttpOnly_" : ""
    let includeSub = (c.hostOnly != true && c.domain.hasPrefix(".")) ? "TRUE" : "FALSE"
    let secure = c.secure ? "TRUE" : "FALSE"
    let exp = c.expirationDate != nil ? String(Int64(c.expirationDate!)) : "0"
    lines.append("\(prefix)\(c.domain)\t\(includeSub)\t\(c.path)\t\(secure)\t\(exp)\t\(c.name)\t\(c.value)")
  }
  return lines.joined(separator: "\n")
}

func formatCookiesAsHeader(_ cookies: [CookieSpec], targetHost: String = "muse.ai") -> String {
  let matched = cookies.filter { hostMatchesDomain(targetHost, $0.domain) }
  let list = matched.isEmpty ? cookies : matched
  return list.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
}

private func isNoiseCookieName(_ name: String) -> Bool {
  let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if lower.isEmpty { return true }
  let exact: Set<String> = [
    "_ga", "_gid", "_gat", "_fbp", "_fbc", "_ttclid", "_uetsid", "_uetvid", "_clck", "_clsk",
    "__cf_bm", "cf_clearance", "__cfduid", "_cfuvid", "__cflb", "ak_bmsc", "bm_sz", "bm_sv",
    "_abck", "aws-waf-token", "hubspotutk", "_rdt_uuid", "_pin_unauth", "muc_ads",
    "locale", "lang", "theme", "color_scheme", "tz", "timezone", "dpr", "wd", "viewport",
    "datr", "sb", "fr", "oai-did", "device_id", "did", "client_id", "guest_id", "anon_id",
  ]
  if exact.contains(lower) { return true }
  let prefixes = [
    "_ga_", "_gid_", "_gat_", "_gcl_", "_hj", "_pk_", "_ym_", "_dd_s",
    "ajs_", "amplitude_", "mp_", "ph_", "intercom-", "__hs", "__cf", "cf_",
    "incap_ses_", "visid_incap_",
  ]
  if prefixes.contains(where: { lower.hasPrefix($0) }) { return true }
  let substrings = ["csrf", "xsrf", "analytics", "telemetry", "sentry", "datadog", "intercom"]
  return substrings.contains(where: { lower.contains($0) })
}

private func isAuthCookieName(_ name: String) -> Bool {
  let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  let authKw = ["session", "sess", "token", "auth", "jwt", "refresh", "oauth", "oidc", "sso", "login", "credential", "bearer"]
  if authKw.contains(where: { lower.contains($0) }) { return true }
  return ["sid", "c_user", "xs"].contains(lower) ||
    lower.hasSuffix(".sid") || lower.hasSuffix("_sid") || lower.hasSuffix("-sid") ||
    lower.hasPrefix("__secure-") || lower.hasPrefix("__host-")
}

func summarizeCookieExpiry(_ cookies: [CookieSpec], nowMs: Int64 = nowMs()) -> CookieExpirySummary {
  var valid: [(httpOnly: Bool, auth: Bool, expMs: Int64?)] = []
  for c in cookies {
    if isNoiseCookieName(c.name) { continue }
    let expMs: Int64? = (c.session == true || c.expirationDate == nil) ? nil : Int64(c.expirationDate! * 1000.0)
    if let e = expMs, e <= nowMs { continue }
    valid.append((c.httpOnly, isAuthCookieName(c.name), expMs))
  }
  guard !valid.isEmpty else { return CookieExpirySummary(expiresAtMs: nil, sessionOnly: false) }

  func pickTimed(_ pred: (Bool, Bool) -> Bool) -> CookieExpirySummary? {
    var maxExp: Int64? = nil
    for v in valid where pred(v.httpOnly, v.auth) {
      if let e = v.expMs { maxExp = maxExp == nil ? e : max(maxExp!, e) }
    }
    if let e = maxExp { return CookieExpirySummary(expiresAtMs: e, sessionOnly: false) }
    return nil
  }

  if let res = pickTimed({ $0 && $1 }) ?? pickTimed({ _, a in a }) ?? pickTimed({ h, _ in h }) ?? pickTimed({ _, _ in true }) {
    return res
  }
  return CookieExpirySummary(expiresAtMs: nil, sessionOnly: true)
}

func extractEmailHintFromCookies(_ cookies: [CookieSpec]) -> String? {
  let regex = try? NSRegularExpression(pattern: "[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}")
  let badPrefix = try? NSRegularExpression(pattern: "^(support|privacy|help|legal|press|noreply|no-reply|info|security|contact|abuse|feedback|sales|terms|hello|team|admin)@", options: [.caseInsensitive])
  let emailKeys: Set<String> = [
    "email", "user_email", "userEmail", "contact_email", "contactEmail",
    "primary_email", "primaryEmail", "email_address", "emailAddress",
    "billing_email", "billingEmail", "customer_email", "customerEmail",
    "login_email", "loginEmail", "account_email", "accountEmail",
    "verified_email", "verifiedEmail", "display_label", "displayLabel",
    "contact_point", "contactPoint", "sub", "preferred_username", "upn",
  ]
  var candidates: [String] = []
  func scan(_ s: String) {
    guard s.contains("@"), let regex else { return }
    let ns = s as NSString
    for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
      let email = ns.substring(with: m.range).lowercased()
      if email.hasSuffix("@example.com") || email.hasSuffix("@sentry.io") { continue }
      if let badPrefix, badPrefix.firstMatch(in: email, range: NSRange(location: 0, length: (email as NSString).length)) != nil { continue }
      if !candidates.contains(email) { candidates.append(email) }
    }
  }
  func scanJson(_ obj: Any, depth: Int) {
    guard depth <= 6 else { return }
    if let dict = obj as? [String: Any] {
      for (k, v) in dict {
        if emailKeys.contains(k), let s = v as? String { scan(s) }
        else if v is [String: Any] || v is [Any] { scanJson(v, depth: depth + 1) }
      }
    } else if let arr = obj as? [Any] {
      for item in arr.prefix(20) { scanJson(item, depth: depth + 1) }
    }
  }
  for c in cookies {
    let dec = c.value.removingPercentEncoding ?? c.value
    scan(c.value)
    if dec != c.value { scan(dec) }
    let trimmed = dec.trimmingCharacters(in: .whitespacesAndNewlines)
    let dotParts = trimmed.split(separator: ".")
    let segs: [String] = dotParts.count >= 3 ? [String(dotParts[1]), String(dotParts[2])] : (!trimmed.contains(".") ? [trimmed] : [])
    for seg in segs where seg.count >= 12 && seg.count <= 8192 {
      var b64 = seg.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
      let rem = b64.count % 4
      if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
      if let data = Data(base64Encoded: b64) {
        if let json = try? JSONSerialization.jsonObject(with: data) {
          scanJson(json, depth: 0)
        } else if let txt = String(data: data, encoding: .utf8), txt.contains("@") {
          scan(txt)
        }
      }
    }
  }
  return candidates.first(where: { !$0.hasSuffix("@muse.ai") && !$0.hasSuffix("@meta.com") && !$0.hasSuffix("@facebook.com") }) ?? candidates.first
}

// MARK: - AES-256-GCM Local Encrypted Backup (.musebackup)

struct BackupPayload: Codable {
  var version: Int
  var exportedAtMs: Int64
  var accounts: [MuseAccountRecord]
  var accountCookies: [String: [CookieSpec]]

  enum CodingKeys: String, CodingKey {
    case version, exportedAtMs, accounts, accountCookies
  }

  init(version: Int = 1, exportedAtMs: Int64 = nowMs(), accounts: [MuseAccountRecord], accountCookies: [String: [CookieSpec]]) {
    self.version = version
    self.exportedAtMs = exportedAtMs
    self.accounts = accounts
    self.accountCookies = accountCookies
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    exportedAtMs = try c.decodeIfPresent(Int64.self, forKey: .exportedAtMs) ?? nowMs()
    accounts = try c.decodeIfPresent([MuseAccountRecord].self, forKey: .accounts) ?? []
    accountCookies = try c.decodeIfPresent([String: [CookieSpec]].self, forKey: .accountCookies) ?? [:]
  }
}

struct EncryptedBackupEnvelope: Codable {
  struct Summary: Codable {
    var accountCount: Int
    var cookieAccountCount: Int
    var groupCount: Int
    var skillCount: Int
    var pluginCount: Int
  }
  var format: String
  var kdf: String
  var iterations: Int
  var salt: String
  var iv: String
  var tag: String
  var ciphertext: String
  var exportedAtMs: Int64
  var summary: Summary

  enum CodingKeys: String, CodingKey {
    case format, kdf, iterations, salt, iv, tag, ciphertext, exportedAtMs, createdAtMs, summary
  }

  init(
    format: String, kdf: String, iterations: Int, salt: String, iv: String,
    tag: String, ciphertext: String, exportedAtMs: Int64, summary: Summary
  ) {
    self.format = format; self.kdf = kdf; self.iterations = iterations
    self.salt = salt; self.iv = iv; self.tag = tag; self.ciphertext = ciphertext
    self.exportedAtMs = exportedAtMs; self.summary = summary
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    format = try c.decode(String.self, forKey: .format)
    kdf = (try? c.decode(String.self, forKey: .kdf)) ?? "pbkdf2-sha256"
    iterations = (try? c.decode(Int.self, forKey: .iterations)) ?? 120_000
    salt = try c.decode(String.self, forKey: .salt)
    iv = try c.decode(String.self, forKey: .iv)
    tag = try c.decode(String.self, forKey: .tag)
    ciphertext = try c.decode(String.self, forKey: .ciphertext)
    exportedAtMs = (try? c.decode(Int64.self, forKey: .exportedAtMs))
      ?? (try? c.decode(Int64.self, forKey: .createdAtMs))
      ?? nowMs()
    summary = (try? c.decode(Summary.self, forKey: .summary))
      ?? Summary(accountCount: 0, cookieAccountCount: 0, groupCount: 0, skillCount: 0, pluginCount: 0)
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(format, forKey: .format)
    try c.encode(kdf, forKey: .kdf)
    try c.encode(iterations, forKey: .iterations)
    try c.encode(salt, forKey: .salt)
    try c.encode(iv, forKey: .iv)
    try c.encode(tag, forKey: .tag)
    try c.encode(ciphertext, forKey: .ciphertext)
    try c.encode(exportedAtMs, forKey: .exportedAtMs)
    try c.encode(summary, forKey: .summary)
  }
}

private func pbkdf2Sha256(password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
  guard (10_000...1_000_000).contains(iterations) else {
    throw AppError("备份加密迭代次数超出安全允许范围（10,000 ~ 1,000,000）")
  }
  var derived = Data(count: 32)
  let pwData = Data(password.utf8)
  let status = derived.withUnsafeMutableBytes { outPtr in
    salt.withUnsafeBytes { saltPtr in
      pwData.withUnsafeBytes { pwPtr in
        CCKeyDerivationPBKDF(
          CCPBKDFAlgorithm(kCCPBKDF2),
          pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
          pwData.count,
          saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
          salt.count,
          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
          UInt32(iterations),
          outPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
          32
        )
      }
    }
  }
  guard status == kCCSuccess else { throw AppError("密钥派生失败") }
  return SymmetricKey(data: derived)
}

func encryptBackupPayload(_ payload: BackupPayload, passphrase: String) throws -> EncryptedBackupEnvelope {
  let pass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
  guard pass.count >= 4 else { throw AppError("加密口令长度至少需要 4 位") }
  var salt = Data(count: 16)
  _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
  let iterations = 120_000
  let key = try pbkdf2Sha256(password: pass, salt: salt, iterations: iterations)
  let plaintext = try JSONEncoder().encode(payload)
  let nonce = AES.GCM.Nonce()
  let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
  let cookieCount = payload.accountCookies.values.filter { !$0.isEmpty }.count
  return EncryptedBackupEnvelope(
    format: "muse-switcher-backup-v1",
    kdf: "pbkdf2-sha256",
    iterations: iterations,
    salt: salt.base64EncodedString(),
    iv: Data(nonce).base64EncodedString(),
    tag: sealed.tag.base64EncodedString(),
    ciphertext: sealed.ciphertext.base64EncodedString(),
    exportedAtMs: payload.exportedAtMs,
    summary: .init(
      accountCount: payload.accounts.count,
      cookieAccountCount: cookieCount,
      groupCount: 0,
      skillCount: 0,
      pluginCount: 0
    )
  )
}

func decryptBackupEnvelope(_ rawData: Data, passphrase: String) throws -> BackupPayload {
  let pass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
  guard pass.count >= 4 else { throw AppError("请输入至少 4 位解密口令") }
  guard let env = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: rawData),
        env.format == "muse-switcher-backup-v1" else {
    throw AppError("不支持的备份文件格式（需要 .musebackup）")
  }
  guard let salt = Data(base64Encoded: env.salt),
        let iv = Data(base64Encoded: env.iv),
        let tag = Data(base64Encoded: env.tag),
        let ct = Data(base64Encoded: env.ciphertext) else {
    throw AppError("备份文件数据损坏")
  }
  guard (10_000...1_000_000).contains(env.iterations) else {
    throw AppError("备份加密迭代次数超出安全允许范围（10,000 ~ 1,000,000）")
  }
  let key = try pbkdf2Sha256(password: pass, salt: salt, iterations: env.iterations)
  let plain: Data
  do {
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct, tag: tag)
    plain = try AES.GCM.open(box, using: key)
  } catch {
    throw AppError("解密失败：口令不正确或文件已损坏")
  }
  do {
    return try JSONDecoder().decode(BackupPayload.self, from: plain)
  } catch {
    throw AppError("解密后备份内容解析失败：\(error.localizedDescription)")
  }
}
