import AppKit
import CryptoKit
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import WebKit

private func deterministicDataStoreUUID(for accountId: String) -> UUID {
  if let u = UUID(uuidString: accountId) { return u }
  let digest = Array(SHA256.hash(data: Data("muse-account:\(accountId)".utf8)))
  var b = Array(digest.prefix(16))
  b[6] = (b[6] & 0x0f) | 0x50
  b[8] = (b[8] & 0x3f) | 0x80
  return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
}

private func isSafeExternalHttpUrl(_ url: URL) -> Bool {
  guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
  return !(url.host ?? "").isEmpty
}

private func isMuseCredentialUrl(_ url: URL?) -> Bool {
  guard let url,
        let scheme = url.scheme?.lowercased(), scheme == "https",
        let host = url.host?.lowercased() else { return false }
  let allowedHost = host == "muse.ai" || host.hasSuffix(".muse.ai") || host == "agent.meta.ai" || host.hasSuffix(".meta.ai")
  return allowedHost && url.path.lowercased().contains("/connect/browser-credentials")
}

private func extractSiteHostFromCredentialUrl(_ url: URL?) -> String {
  guard let raw = url?.absoluteString, let hashIdx = raw.firstIndex(of: "#") else { return "" }
  let frag = String(raw[raw.index(after: hashIdx)...])
  var comps = URLComponents()
  comps.percentEncodedQuery = frag
  if let pu = comps.queryItems?.first(where: { $0.name == "page_url" })?.value,
     let parsed = URL(string: pu),
     let host = parsed.host?.lowercased(), !host.isEmpty {
    return host
  }
  return ""
}

@MainActor
private final class WeakAutoCredHandler: NSObject, WKScriptMessageHandler {
  weak var view: WarmMuseView?

  init(_ view: WarmMuseView) {
    self.view = view
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let view, let ctrl = view.controller, message.webView === view.webView else { return }
    guard let dict = message.body as? [String: Any],
          let href = dict["href"] as? String else { return }
    let siteHost = (dict["siteHost"] as? String) ?? ""
    let captureAuthId = (dict["captureAuthId"] as? String) ?? ""
    ctrl.handleAutoCredRequest(accountId: view.accountId, href: href, siteHost: siteHost, captureAuthId: captureAuthId)
  }
}

@MainActor
private final class CredPopupDelegate: NSObject, WKUIDelegate {
  var onDidClose: (() -> Void)?

  func webViewDidClose(_ webView: WKWebView) {
    onDidClose?()
  }
}

private let SIDEBAR_WIDTH: CGFloat = 256
private let TOP_BAR_HEIGHT: CGFloat = 44
private let ACCOUNT_SUBBAR_HEIGHT: CGFloat = 38
private let SPLIT_HEADER_HEIGHT: CGFloat = 30
private let SPLIT_DIVIDER_WIDTH: CGFloat = 5
private let MAX_WARM_VIEWS = 8

@MainActor
final class ShellWebView: WKWebView {
  var lastMouseDownEvent: NSEvent?

  override func mouseDown(with event: NSEvent) {
    lastMouseDownEvent = event
    super.mouseDown(with: event)
  }
}

@MainActor
final class WarmMuseView: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
  let accountId: String
  let webView: WKWebView
  let dataStore: WKWebsiteDataStore
  var ready: Bool = false
  var hasPaintedOnce: Bool = false
  var isForeground: Bool = false
  var bgSuspended: Bool = false
  var suspendTask: Task<Void, Never>?
  var lastUsedMs: Int64 = nowMs()
  var failRetryCount: Int = 0
  private var popupWindows: [NSWindow] = []
  private var pendingPopupWindows: Set<ObjectIdentifier> = []
  private var activeDownloads: [ObjectIdentifier: (id: String, url: URL)] = [:]
  weak var controller: AppController?

  init(accountId: String, account: MuseAccountRecord, enableQuotaProbe: Bool, frame: NSRect, controller: AppController) {
    self.accountId = accountId
    self.controller = controller
    let uuid = deterministicDataStoreUUID(for: accountId)
    let store = WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = account.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      store.proxyConfigurations = [proxyCfg]
    } else {
      store.proxyConfigurations = []
    }
    self.dataStore = store

    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = store
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
    cfg.preferences.isElementFullscreenEnabled = true
    cfg.mediaTypesRequiringUserActionForPlayback = []
    let ucc = WKUserContentController()
    if let tz = account.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.backgroundSuspendInitJs, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    ucc.addUserScript(WKUserScript(source: MuseScripts.runtimeInitJs(enableQuotaProbe: enableQuotaProbe), injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.userContentController = ucc

    self.webView = WKWebView(frame: frame, configuration: cfg)
    super.init()
    self.webView.configuration.userContentController.add(WeakAutoCredHandler(self), name: "museAutoCred")
    self.webView.navigationDelegate = self
    self.webView.uiDelegate = self
    self.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    self.webView.allowsBackForwardNavigationGestures = true
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    if webView !== self.webView,
       let win = popupWindows.first(where: { $0.contentView === webView }),
       pendingPopupWindows.remove(ObjectIdentifier(win)) != nil {
      win.makeKeyAndOrderFront(nil)
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if webView !== self.webView {
      if let win = popupWindows.first(where: { $0.contentView === webView }) {
        if pendingPopupWindows.remove(ObjectIdentifier(win)) != nil {
          win.makeKeyAndOrderFront(nil)
        }
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { win.title = "\(title) · Muse" }
        if isMuseCredentialUrl(webView.url) {
          controller?.handleCredentialPopupLoaded(
            accountId: accountId,
            webView: webView,
            window: win,
            initialSiteHost: extractSiteHostFromCredentialUrl(webView.url)
          )
        }
      }
      return
    }
    let finishedUrl = (webView.url?.absoluteString ?? "").lowercased()
    if finishedUrl.isEmpty || finishedUrl == "about:blank" { return }
    ready = true
    failRetryCount = 0
    let accId = self.accountId
    controller?.emitSnapshot()
    Task { @MainActor [weak self] in
      guard let self, let ctrl = self.controller else { return }
      await ctrl.syncRuntimeConfigToView(self)
      await ctrl.probeAccountView(accId, forceQuota: false)
      try? await Task.sleep(nanoseconds: 1_400_000_000)
      guard ctrl.isWarmViewCurrent(accId, view: self) else { return }
      self.hasPaintedOnce = true
      if !self.isForeground {
        ctrl.layoutWebViews()
      }
      if ctrl.accountMissingMetadata(accId) || ctrl.isActiveAccount(accId) {
        await ctrl.probeAccountView(accId, forceQuota: ctrl.shouldForceQuotaProbe(accId))
      }
      if ctrl.isWarmViewCurrent(accId, view: self) && !self.isForeground {
        ctrl.scheduleBackgroundHibernate(for: self, delaySeconds: 1.5)
      }
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    handleNavigationError(error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    handleNavigationError(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    ready = false
    hasPaintedOnce = false
    guard let ctrl = controller else { return }
    if isForeground || ctrl.isActiveAccount(accountId) {
      renderRecoveryCard(reason: "容器渲染进程意外中断，已自动尝试恢复")
      let accId = self.accountId
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard let self, let c = self.controller, c.isWarmViewCurrent(accId, view: self), !self.ready else { return }
        self.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
    } else {
      ctrl.evictBrokenWarmView(accountId, view: self)
    }
  }

  private func renderRecoveryCard(reason: String) {
    let escaped = reason
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
    let html = """
    <!doctype html><html><head><meta charset="utf-8"><style>
    body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#f8fafc;color:#0f172a;}
    .card{max-width:420px;padding:24px 26px;border-radius:14px;background:#fff;border:1px solid #e2e8f0;box-shadow:0 8px 28px rgba(15,23,42,.08);text-align:center;}
    h3{margin:0 0 8px;font-size:16px;}p{margin:0 0 18px;font-size:13px;color:#475569;line-height:1.6;}
    button{background:#2563eb;color:#fff;border:0;border-radius:8px;padding:9px 18px;font-size:13px;font-weight:600;cursor:pointer;}
    button:hover{background:#1d4ed8;}
    </style></head><body><div class="card"><h3>账号容器连接中断</h3><p>\(escaped)</p><button onclick="location.href='https://muse.ai/'">一键重载</button></div></body></html>
    """
    webView.loadHTMLString(html, baseURL: nil)
  }

  private func handleNavigationError(_ error: Error) {
    let nsErr = error as NSError
    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
    ready = false
    hasPaintedOnce = false
    guard let ctrl = controller else { return }
    if isForeground || ctrl.isActiveAccount(accountId) {
      if failRetryCount < 1 {
        failRetryCount += 1
        let accId = self.accountId
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 1_200_000_000)
          guard let self, let c = self.controller, c.isWarmViewCurrent(accId, view: self), !self.ready else { return }
          self.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        }
      } else {
        renderRecoveryCard(reason: "页面加载失败（\(nsErr.localizedDescription)）。请检查该账号的代理节点或网络连接后重试。")
      }
    } else {
      ctrl.evictBrokenWarmView(accountId, view: self)
    }
  }

  func webView(
    _ webView: WKWebView,
    requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo,
    type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
  ) {
    let host = origin.host.lowercased()
    if host == "muse.ai" || host.hasSuffix(".muse.ai") || host == "meta.com" || host.hasSuffix(".meta.com") {
      decisionHandler(.grant)
    } else {
      decisionHandler(.prompt)
    }
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    let url = navigationAction.request.url
    let urlStr = url?.absoluteString ?? ""
    let host = (url?.host ?? "").lowercased()
    let scheme = (url?.scheme ?? "").lowercased()
    let hasExplicitPopupFeatures = windowFeatures.width != nil || windowFeatures.height != nil
    let isOAuthFlowUrl = urlStr.range(
      of: #"(?i)(/oauth|/authorize|/auth/|/login|/signin|/connect|[?&](client_id|redirect_uri|response_type|oauth_token|scope)=)"#,
      options: .regularExpression
    ) != nil
    let matchesDomain: (String) -> Bool = { domain in host == domain || host.hasSuffix(".\(domain)") }
    let oauthDomains = [
      "muse.ai", "meta.ai", "meta.com", "facebook.com",
      "google.com", "googleapis.com", "googleusercontent.com",
      "apple.com", "icloud.com",
      "microsoft.com", "microsoftonline.com", "live.com", "onedrive.com", "sharepoint.com",
      "dropbox.com", "box.com", "notion.so", "notion.com",
      "github.com", "gitlab.com", "slack.com", "atlassian.com",
      "linear.app", "figma.com", "zoom.us", "discord.com",
      "x.com", "twitter.com", "spotify.com", "airtable.com",
      "calendly.com", "hubspot.com", "salesforce.com", "stripe.com"
    ]
    let isSafePopupScheme = url == nil || urlStr == "about:blank" || scheme == "https" || scheme == "http"
    let isMuseOrAuth = isSafePopupScheme && (
      url == nil || urlStr == "about:blank" || hasExplicitPopupFeatures || isOAuthFlowUrl || oauthDomains.contains(where: matchesDomain)
    )

    if !isMuseOrAuth, let externalUrl = url {
      if isSafeExternalHttpUrl(externalUrl) { NSWorkspace.shared.open(externalUrl) }
      return nil
    }
    guard isSafePopupScheme else { return nil }

    configuration.mediaTypesRequiringUserActionForPlayback = []
    configuration.preferences.isElementFullscreenEnabled = true
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
    let w = max(520, CGFloat(windowFeatures.width?.doubleValue ?? 960))
    let h = max(480, CGFloat(windowFeatures.height?.doubleValue ?? 720))
    let popWin = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: w, height: h),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    popWin.title = "Muse · 授权 / 独立窗口"
    popWin.center()
    popWin.isReleasedWhenClosed = false
    let popWv = WKWebView(frame: popWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: w, height: h), configuration: configuration)
    popWv.autoresizingMask = [.width, .height]
    popWv.customUserAgent = webView.customUserAgent
    popWv.navigationDelegate = self
    popWv.uiDelegate = self
    popWin.contentView = popWv
    popupWindows.removeAll { !$0.isVisible && !pendingPopupWindows.contains(ObjectIdentifier($0)) }
    popupWindows.append(popWin)

    if hasExplicitPopupFeatures || isOAuthFlowUrl {
      popWin.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    } else {
      pendingPopupWindows.insert(ObjectIdentifier(popWin))
      if url == nil || urlStr == "about:blank" {
        Task { @MainActor [weak self, weak popWin, weak popWv] in
          try? await Task.sleep(nanoseconds: 450_000_000)
          guard let self, let popWin, let popWv else { return }
          if self.pendingPopupWindows.contains(ObjectIdentifier(popWin)) {
            let cur = popWv.url?.absoluteString ?? ""
            if !cur.isEmpty && cur != "about:blank" {
              self.pendingPopupWindows.remove(ObjectIdentifier(popWin))
              popWin.makeKeyAndOrderFront(nil)
            }
          }
        }
      }
    }
    return popWv
  }

  private func closeDownloadOnlyPopupIfNeeded(_ webView: WKWebView) {
    guard webView !== self.webView,
          let win = popupWindows.first(where: { $0.contentView === webView }) else { return }
    let key = ObjectIdentifier(win)
    if pendingPopupWindows.remove(key) != nil || (webView.url?.absoluteString ?? "").isEmpty || webView.url?.absoluteString == "about:blank" {
      win.orderOut(nil)
      win.close()
      popupWindows.removeAll { $0 === win }
    }
  }

  func webViewDidClose(_ webView: WKWebView) {
    if let win = popupWindows.first(where: { $0.contentView === webView }) {
      pendingPopupWindows.remove(ObjectIdentifier(win))
      win.close()
      popupWindows.removeAll { $0 === win }
    }
  }

  // MARK: - Native File Upload Picker

  func webView(
    _ webView: WKWebView,
    runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor ([URL]?) -> Void
  ) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = parameters.allowsDirectories
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.resolvesAliases = true

    let finish: @MainActor (NSApplication.ModalResponse) -> Void = { [weak webView] resp in
      let urls = resp == .OK ? panel.urls : nil
      completionHandler(urls)
      guard let webView else { return }
      if let win = webView.window {
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(webView)
      }
      if urls != nil {
        Task { @MainActor [weak webView] in
          try? await Task.sleep(nanoseconds: 120_000_000)
          guard let webView else { return }
          webView.needsLayout = true
          webView.needsDisplay = true
          _ = try? await webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs)
        }
      }
    }

    if let win = webView.window ?? controller?.mainWindow {
      panel.beginSheetModal(for: win) { resp in Task { @MainActor in finish(resp) } }
    } else {
      panel.begin { resp in Task { @MainActor in finish(resp) } }
    }
  }

  // MARK: - Native Downloads

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    if navigationAction.shouldPerformDownload { decisionHandler(.download); return }
    decisionHandler(.allow)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
  ) {
    if let http = navigationResponse.response as? HTTPURLResponse,
       let cd = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
       cd.contains("attachment") {
      decisionHandler(.download)
      return
    }
    if !navigationResponse.canShowMIMEType { decisionHandler(.download); return }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    download.delegate = self
    closeDownloadOnlyPopupIfNeeded(webView)
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    download.delegate = self
    closeDownloadOnlyPopupIfNeeded(webView)
  }

  private func uniqueDownloadsDestination(suggestedFilename: String) -> URL {
    let downloadsDir = controller?.effectiveDownloadsDir()
      ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    try? FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

    let raw = URL(fileURLWithPath: suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent
    var cleaned = raw
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .replacingOccurrences(of: "\0", with: "")
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    let safeName = (cleaned.isEmpty || cleaned == "." || cleaned == "..") ? "muse-file-\(nowMs())" : cleaned

    var candidate = downloadsDir.appendingPathComponent(safeName)
    if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
    let ext = candidate.pathExtension
    let base = ext.isEmpty ? safeName : String(safeName.dropLast(ext.count + 1))
    var n = 1
    while FileManager.default.fileExists(atPath: candidate.path) && n < 999 {
      let nextName = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
      candidate = downloadsDir.appendingPathComponent(nextName)
      n += 1
    }
    if FileManager.default.fileExists(atPath: candidate.path) {
      let tsName = ext.isEmpty ? "\(base)-\(nowMs())" : "\(base)-\(nowMs()).\(ext)"
      candidate = downloadsDir.appendingPathComponent(tsName)
    }
    return candidate
  }

  func download(
    _ download: WKDownload,
    decideDestinationUsing response: URLResponse,
    suggestedFilename: String,
    completionHandler: @escaping @MainActor (URL?) -> Void
  ) {
    let dest = uniqueDownloadsDestination(suggestedFilename: suggestedFilename)
    let dlId = UUID().uuidString.lowercased()
    activeDownloads[ObjectIdentifier(download)] = (id: dlId, url: dest)
    let expected = max(response.expectedContentLength, download.progress.totalUnitCount)
    controller?.registerDownload(
      id: dlId,
      download: download,
      filename: dest.lastPathComponent,
      path: dest.path,
      totalBytes: expected > 0 ? expected : 0
    )
    completionHandler(dest)
  }

  func downloadDidFinish(_ download: WKDownload) {
    let key = ObjectIdentifier(download)
    guard let info = activeDownloads.removeValue(forKey: key) else { return }
    controller?.completeDownload(id: info.id, url: info.url)
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    let key = ObjectIdentifier(download)
    guard let info = activeDownloads.removeValue(forKey: key) else {
      controller?.handleDownloadFailed(message: error.localizedDescription)
      return
    }
    controller?.failDownload(id: info.id, message: error.localizedDescription)
  }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate, UNUserNotificationCenterDelegate {
  private var window: NSWindow!
  var mainWindow: NSWindow? { window }
  private var containerView: NSView!
  private var uiWebView: ShellWebView!
  private var hudToast = NativeHudToastView(frame: .zero)
  private var statusItem: NSStatusItem?

  private let userDataDir: URL
  private let storeUrl: URL
  private var store: MuseStoreFile

  private var activeSection: String = "accounts"
  private var activeAccountId: String?
  private var modalOpen: Bool = false
  private var sidebarCollapsed: Bool = false
  private var measuredSidebarWidth: CGFloat? = nil
  private var railHoverExpanded: Bool = false
  private var lastRailCollapsePingAt: TimeInterval = 0
  private var splitSecondaryAccountId: String? = nil
  private var splitRatio: CGFloat = 0.5
  private var notice: String?

  private var warmPool: [String: WarmMuseView] = [:]
  private var accountErrors: [String: String] = [:]
  private var accountBotStates: [String: String] = [:]
  private var syncingAccountIds: Set<String> = []
  private var typedEmailHints: [String: String] = [:]
  private var accountAutoApproveCounts: [String: Int] = [:]
  private var accountAutoCredCounts: [String: Int] = [:]
  private var handledCredAuthIds: Set<String> = []
  private var inflightCredPopups: Set<ObjectIdentifier> = []
  private var credPopupWindows: [NSWindow] = []
  private var credPopupDelegates: [ObjectIdentifier: CredPopupDelegate] = [:]

  private var probeTimer: Timer?
  private var probeIdleTickCount: Int = 0
  private var silentSyncTimer: Timer?
  private var downloadProgressTimer: Timer?
  private var downloadItems: [DownloadItemRecord] = []
  private var liveDownloads: [String: WKDownload] = [:]
  private var metaEmailProbedAtMs: [String: Int64] = [:]
  private var metaEmailProbeInflight: Set<String> = []
  private var coldSyncInflight: Bool = false
  private var prewarmInflight: Bool = false
  private var mouseDownMonitor: Any?
  private var lastWindowMouseDown: NSEvent?
  private var isQuitting = false

  override init() {
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    // Reuse original MuseSwitcher data directory so existing accounts & WKWebsiteDataStores work seamlessly!
    self.userDataDir = appSupport.appendingPathComponent("MuseSwitcher", isDirectory: true)
    self.storeUrl = userDataDir.appendingPathComponent("muse-switcher-store.json")
    try? FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
    self.store = StorePersistence.load(from: storeUrl)
    super.init()

    if let last = store.lastActiveAccountId, store.accounts.contains(where: { $0.id == last }) {
      self.activeAccountId = last
    } else {
      self.activeAccountId = store.accounts.first?.id
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    setupMainMenu()
    setupTray()
    setupNotifications()
    setupMainWindow()
    startTimers()

    if let accId = activeAccountId {
      Task { @MainActor in
        _ = try? await ensureAccountView(accId, foreground: true)
        layoutWebViews()
      }
    }

    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.refreshAllCookieExpiries()
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      guard !self.isQuitting else { return }
      await self.prewarmEligibleColdAccounts()
      if self.store.settings.enableQuotaProbe {
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        guard !self.isQuitting else { return }
        await self.syncMissingColdAccounts()
      }
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    !store.settings.minimizeToTray
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { window.makeKeyAndOrderFront(nil) }
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    isQuitting = true
    probeTimer?.invalidate()
    silentSyncTimer?.invalidate()
    downloadProgressTimer?.invalidate()
    if let mon = mouseDownMonitor {
      NSEvent.removeMonitor(mon)
      mouseDownMonitor = nil
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if !isQuitting && store.settings.minimizeToTray {
      window.orderOut(nil)
      return false
    }
    return true
  }

  func windowDidResize(_ notification: Notification) {
    positionTrafficLights()
    layoutWebViews()
  }

  func windowDidEndLiveResize(_ notification: Notification) {
    positionTrafficLights()
  }

  // MARK: - WKUIDelegate (Alert / Confirm for UI WebView)

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = "Muse Switcher Lite"
    alert.informativeText = message
    alert.alertStyle = .informational
    alert.addButton(withTitle: "确定")
    if let win = window {
      alert.beginSheetModal(for: win) { _ in completionHandler() }
    } else {
      alert.runModal()
      completionHandler()
    }
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = "请确认"
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: "确定")
    alert.addButton(withTitle: "取消")
    if let win = window {
      alert.beginSheetModal(for: win) { resp in
        completionHandler(resp == .alertFirstButtonReturn)
      }
    } else {
      let resp = alert.runModal()
      completionHandler(resp == .alertFirstButtonReturn)
    }
  }

  private func positionTrafficLights() {
    let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    let xs: [CGFloat] = [16, 36, 56]
    for (idx, kind) in buttons.enumerated() {
      guard let btn = window?.standardWindowButton(kind) else { continue }
      var f = btn.frame
      f.origin.x = xs[idx]
      f.origin.y = 1
      btn.setFrameOrigin(f.origin)
    }
  }

  // MARK: - Main Menu, Tray & Notifications

  private func setupMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu(title: "Muse Switcher Lite")
    appMenu.addItem(withTitle: "关于 Muse Switcher Lite", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "隐藏 Muse Switcher Lite", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    let quitItem = NSMenuItem(title: "退出 Muse Switcher Lite", action: #selector(quitApp), keyEquivalent: "q")
    quitItem.target = self
    appMenu.addItem(quitItem)
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: "编辑")
    editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    let switchMenuItem = NSMenuItem()
    let switchMenu = NSMenu(title: "账号")
    for idx in 1...10 {
      let key = idx == 10 ? "0" : "\(idx)"
      let item = NSMenuItem(title: "切换到账号 \(idx)", action: #selector(handleShortcutSwitch(_:)), keyEquivalent: key)
      item.tag = idx
      item.target = self
      switchMenu.addItem(item)
    }
    for idx in 11...20 {
      let key = idx == 20 ? "0" : "\(idx - 10)"
      let item = NSMenuItem(title: "切换到账号 \(idx)", action: #selector(handleShortcutSwitch(_:)), keyEquivalent: key)
      item.keyEquivalentModifierMask = [.command, .option]
      item.tag = idx
      item.target = self
      switchMenu.addItem(item)
    }
    switchMenu.addItem(.separator())
    let prevItem = NSMenuItem(title: "上一个账号", action: #selector(handleShortcutPrev), keyEquivalent: "[")
    prevItem.target = self
    switchMenu.addItem(prevItem)
    let nextItem = NSMenuItem(title: "下一个账号", action: #selector(handleShortcutNext), keyEquivalent: "]")
    nextItem.target = self
    switchMenu.addItem(nextItem)
    switchMenuItem.submenu = switchMenu
    mainMenu.addItem(switchMenuItem)

    NSApp.mainMenu = mainMenu
  }

  @objc private func quitApp() {
    isQuitting = true
    NSApp.terminate(nil)
  }

  private func currentAppVersion() -> String {
    (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
  }

  @objc private func handleShortcutSwitch(_ sender: NSMenuItem) {
    let idx = sender.tag - 1
    guard idx >= 0 && idx < store.accounts.count else { return }
    let accId = store.accounts[idx].id
    Task { @MainActor in _ = try? await selectAccount(accId) }
  }

  @objc private func handleShortcutPrev() { switchByOffset(-1) }
  @objc private func handleShortcutNext() { switchByOffset(1) }

  private func switchByOffset(_ delta: Int) {
    guard !store.accounts.isEmpty else { return }
    let cur = store.accounts.firstIndex(where: { $0.id == activeAccountId }) ?? 0
    let next = (cur + delta + store.accounts.count) % store.accounts.count
    let accId = store.accounts[next].id
    Task { @MainActor in _ = try? await selectAccount(accId) }
  }

  private func makeVectorTrayIcon() -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let img = NSImage(size: size, flipped: false) { _ in
      guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
      ctx.setAllowsAntialiasing(true)
      ctx.setShouldAntialias(true)

      let backPath = CGMutablePath()
      backPath.move(to: CGPoint(x: 5.8, y: 15.8))
      backPath.addLine(to: CGPoint(x: 13.8, y: 15.8))
      backPath.addArc(tangent1End: CGPoint(x: 16.4, y: 15.8), tangent2End: CGPoint(x: 16.4, y: 13.2), radius: 2.5)
      backPath.addLine(to: CGPoint(x: 16.4, y: 5.8))
      ctx.addPath(backPath)
      ctx.setStrokeColor(NSColor.black.cgColor)
      ctx.setLineWidth(1.45)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()

      let cardRect = CGRect(x: 1.5, y: 1.7, width: 12.2, height: 11.8)
      let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 2.8, cornerHeight: 2.8, transform: nil)
      ctx.addPath(cardPath)
      ctx.setFillColor(NSColor.black.cgColor)
      ctx.fillPath()

      let box = CGRect(x: 2.85, y: 4.15, width: 9.5, height: 6.9)
      func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
        CGPoint(x: box.minX + nx * box.width, y: box.maxY - ny * box.height)
      }
      let mPath = CGMutablePath()
      mPath.move(to: pt(0.03, 0.42))
      mPath.addCurve(to: pt(0.22, 0.12), control1: pt(0.08, 0.25), control2: pt(0.16, 0.12))
      mPath.addCurve(to: pt(0.16, 0.86), control1: pt(0.26, 0.12), control2: pt(0.17, 0.62))
      mPath.addCurve(to: pt(0.51, 0.17), control1: pt(0.22, 0.66), control2: pt(0.41, 0.17))
      mPath.addCurve(to: pt(0.45, 0.86), control1: pt(0.56, 0.17), control2: pt(0.46, 0.64))
      mPath.addCurve(to: pt(0.79, 0.26), control1: pt(0.51, 0.66), control2: pt(0.70, 0.26))
      mPath.addCurve(to: pt(0.75, 0.84), control1: pt(0.84, 0.26), control2: pt(0.73, 0.68))
      mPath.addCurve(to: pt(0.97, 0.56), control1: pt(0.78, 0.90), control2: pt(0.90, 0.72))

      ctx.saveGState()
      ctx.setBlendMode(.clear)
      ctx.addPath(mPath)
      ctx.setLineWidth(1.38)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      ctx.strokePath()
      ctx.restoreGState()
      return true
    }
    img.isTemplate = true
    return img
  }

  private func setupTray() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = makeVectorTrayIcon()
    item.button?.imageScaling = .scaleProportionallyDown
    item.button?.toolTip = "Muse Switcher Lite"
    let menu = NSMenu()
    let toggleItem = NSMenuItem(title: "显示 / 隐藏窗口", action: #selector(toggleWindow), keyEquivalent: "")
    toggleItem.target = self
    menu.addItem(toggleItem)
    menu.addItem(.separator())
    let quitItem = NSMenuItem(title: "退出 Muse Switcher Lite", action: #selector(quitApp), keyEquivalent: "q")
    quitItem.target = self
    menu.addItem(quitItem)
    item.menu = menu
    self.statusItem = item
  }

  private func setupNotifications() {
    guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
  }

  private func postDesktopNotification(title: String, body: String, accountId: String, force: Bool = false) {
    guard (force || store.settings.desktopNotifications),
          Bundle.main.bundleURL.pathExtension == "app",
          Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.userInfo = ["accountId": accountId]
    let req = UNNotificationRequest(identifier: "muse-\(accountId)-\(nowMs())", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let userInfo = response.notification.request.content.userInfo
    let revealPath = userInfo["revealFile"] as? String
    let accId = userInfo["accountId"] as? String
    Task { @MainActor [weak self] in
      if let revealPath, FileManager.default.fileExists(atPath: revealPath) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: revealPath)])
        return
      }
      guard let self else { return }
      NSApp.activate(ignoringOtherApps: true)
      self.window?.makeKeyAndOrderFront(nil)
      if let accId, self.store.accounts.contains(where: { $0.id == accId }) {
        _ = try? await self.selectAccount(accId)
      }
    }
    completionHandler()
  }

  // MARK: - Downloads

  func defaultDownloadsDir() -> URL {
    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
  }

  func validateDownloadDir(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
      throw AppError("下载目录路径包含非法控制字符")
    }
    let expanded = (trimmed as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/") else {
      throw AppError("下载目录必须是绝对路径（例如 /Users/name/Downloads）")
    }
    let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir) {
      guard isDir.boolValue else { throw AppError("该路径是一个文件而非文件夹") }
    } else {
      do {
        try FileManager.default.createDirectory(atPath: standardized, withIntermediateDirectories: true)
      } catch {
        throw AppError("无法创建或访问下载目录：\(error.localizedDescription)")
      }
    }
    return standardized
  }

  func effectiveDownloadsDir() -> URL {
    let custom = store.settings.downloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
    if !custom.isEmpty, let validated = try? validateDownloadDir(custom), !validated.isEmpty {
      return URL(fileURLWithPath: validated, isDirectory: true)
    }
    return defaultDownloadsDir()
  }

  func registerDownload(id: String, download: WKDownload, filename: String, path: String, totalBytes: Int64) {
    liveDownloads[id] = download
    let item = DownloadItemRecord(
      id: id,
      filename: filename,
      path: path,
      receivedBytes: max(0, download.progress.completedUnitCount),
      totalBytes: max(0, totalBytes),
      status: "downloading",
      error: nil,
      updatedAtMs: nowMs()
    )
    downloadItems.insert(item, at: 0)
    if downloadItems.count > 12 { downloadItems = Array(downloadItems.prefix(12)) }
    startDownloadProgressTimerIfNeeded()
    emitSnapshot()
    if sidebarCollapsed { handleDownloadStarted(filename: filename) }
  }

  func completeDownload(id: String, url: URL) {
    liveDownloads.removeValue(forKey: id)
    if liveDownloads.isEmpty { downloadProgressTimer?.invalidate(); downloadProgressTimer = nil }
    let finalSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    if let idx = downloadItems.firstIndex(where: { $0.id == id }) {
      let knownTotal = max(downloadItems[idx].totalBytes, finalSize)
      downloadItems[idx].receivedBytes = knownTotal > 0 ? knownTotal : downloadItems[idx].receivedBytes
      downloadItems[idx].totalBytes = knownTotal
      downloadItems[idx].status = "done"
      downloadItems[idx].error = nil
      downloadItems[idx].updatedAtMs = nowMs()
    }
    emitSnapshot()
    handleDownloadSaved(url: url)
  }

  func failDownload(id: String, message: String) {
    liveDownloads.removeValue(forKey: id)
    if liveDownloads.isEmpty { downloadProgressTimer?.invalidate(); downloadProgressTimer = nil }
    if let idx = downloadItems.firstIndex(where: { $0.id == id }), downloadItems[idx].status != "canceled" {
      downloadItems[idx].status = "error"
      downloadItems[idx].error = message
      downloadItems[idx].updatedAtMs = nowMs()
    }
    emitSnapshot()
    handleDownloadFailed(message: message)
  }

  private func startDownloadProgressTimerIfNeeded() {
    guard downloadProgressTimer == nil, !liveDownloads.isEmpty else { return }
    downloadProgressTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if self.liveDownloads.isEmpty {
          self.downloadProgressTimer?.invalidate()
          self.downloadProgressTimer = nil
          return
        }
        var changed = false
        for (id, dl) in self.liveDownloads {
          guard let idx = self.downloadItems.firstIndex(where: { $0.id == id }) else { continue }
          var rec = max(0, dl.progress.completedUnitCount)
          let tot = max(self.downloadItems[idx].totalBytes, max(0, dl.progress.totalUnitCount))
          if rec == 0, let attrs = try? FileManager.default.attributesOfItem(atPath: self.downloadItems[idx].path),
             let sz = (attrs[.size] as? NSNumber)?.int64Value, sz > 0 {
            rec = sz
          }
          if tot > 0 && rec > tot { rec = tot }
          if self.downloadItems[idx].receivedBytes != rec || self.downloadItems[idx].totalBytes != tot {
            self.downloadItems[idx].receivedBytes = rec
            self.downloadItems[idx].totalBytes = tot
            self.downloadItems[idx].updatedAtMs = nowMs()
            changed = true
          }
        }
        if changed { self.emitSnapshot() }
      }
    }
  }

  func handleDownloadStarted(filename: String) {
    guard let containerView else { return }
    hudToast.show(kind: .downloading, title: "正在下载文件…", subtitle: filename, revealURL: nil, autoDismissSeconds: nil, in: containerView)
  }

  func handleDownloadSaved(url: URL) {
    let name = url.lastPathComponent
    if let containerView {
      hudToast.show(kind: .saved, title: "已保存至下载目录", subtitle: name, revealURL: url, autoDismissSeconds: 6.5, in: containerView)
    }
    guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = "文件已保存"
    content.body = "已保存：\(name)（点击在访达中显示）"
    content.sound = .default
    content.userInfo = ["revealFile": url.path]
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "muse-dl-\(nowMs())", content: content, trigger: nil))
  }

  func handleDownloadFailed(message: String) {
    if let containerView {
      hudToast.show(kind: .error, title: "文件保存失败", subtitle: message, revealURL: nil, autoDismissSeconds: 6.0, in: containerView)
    }
  }

  @objc private func toggleWindow() {
    if window.isVisible && window.isKeyWindow {
      window.orderOut(nil)
    } else {
      NSApp.activate(ignoringOtherApps: true)
      window.acceptsMouseMovedEvents = true
      window.makeKeyAndOrderFront(nil)
    }
  }

  // MARK: - Window & Layout

  private func setupMainWindow() {
    let rect = NSRect(x: 0, y: 0, width: 1360, height: 880)
    window = NSWindow(
      contentRect: rect,
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.title = "Muse Switcher Lite"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.minSize = NSSize(width: 900, height: 600)
    if !window.setFrameUsingName("MuseSwitcherMainWindow") {
      window.center()
    }
    window.setFrameAutosaveName("MuseSwitcherMainWindow")
    window.delegate = self

    let initialContentRect = NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
    containerView = NSView(frame: initialContentRect)
    containerView.wantsLayer = true
    containerView.autoresizingMask = [.width, .height]
    window.contentView = containerView

    let cfg = WKWebViewConfiguration()
    let ucc = WKUserContentController()
    ucc.addScriptMessageHandler(self, contentWorld: .page, name: "museBridge")
    cfg.userContentController = ucc
    cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")

    uiWebView = ShellWebView(frame: containerView.bounds, configuration: cfg)
    uiWebView.autoresizingMask = [.width, .height]
    uiWebView.navigationDelegate = self
    uiWebView.uiDelegate = self
    containerView.addSubview(uiWebView)

    if let uiDir = Bundle.main.resourceURL?.appendingPathComponent("ui", isDirectory: true) {
      uiWebView.loadFileURL(uiDir.appendingPathComponent("index.html"), allowingReadAccessTo: uiDir)
    }

    window.acceptsMouseMovedEvents = true
    window.makeKeyAndOrderFront(nil)
    positionTrafficLights()
    NSApp.activate(ignoringOtherApps: true)

    mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .mouseMoved]) { [weak self] event in
      guard let self, event.window == self.window else { return event }
      if event.type == .leftMouseDown { self.lastWindowMouseDown = event }
      if self.railHoverExpanded,
         !self.sidebarCollapsed,
         !self.modalOpen,
         self.activeSection == "accounts",
         let w = self.measuredSidebarWidth,
         w > 120.0 {
        let loc = event.locationInWindow
        if loc.x > w + 4.0 {
          let now = ProcessInfo.processInfo.systemUptime
          if now - self.lastRailCollapsePingAt > 0.12 {
            self.lastRailCollapsePingAt = now
            self.uiWebView?.evaluateJavaScript(
              "window.__museCollapseRailIfHoverExpanded && window.__museCollapseRailIfHoverExpanded()",
              completionHandler: nil
            )
          }
        }
      }
      return event
    }
  }

  private func currentStageFrame() -> NSRect {
    guard let bounds = containerView?.bounds else {
      return NSRect(x: SIDEBAR_WIDTH, y: 0, width: 1000, height: 760)
    }
    let effectiveSidebarW = measuredSidebarWidth ?? SIDEBAR_WIDTH
    let leftW: CGFloat = sidebarCollapsed ? 0 : effectiveSidebarW
    let topInset: CGFloat = TOP_BAR_HEIGHT + ACCOUNT_SUBBAR_HEIGHT
    let w = max(200, bounds.width - leftW)
    let h = max(200, bounds.height - topInset)
    return NSRect(x: leftW, y: 0, width: w, height: h)
  }

  func setBackgroundSuspended(_ entry: WarmMuseView, _ suspended: Bool) {
    if !suspended {
      entry.suspendTask?.cancel()
      entry.suspendTask = nil
    }
    guard entry.bgSuspended != suspended else { return }
    entry.bgSuspended = suspended
    let js = "window.__museSetBgSuspended && window.__museSetBgSuspended(\(suspended ? "true" : "false"));"
    entry.webView.evaluateJavaScript(js, completionHandler: nil)
  }

  func evictBrokenWarmView(_ accountId: String, view: WarmMuseView) {
    guard warmPool[accountId] === view else { return }
    removeWarmEntry(accountId)
    emitSnapshot()
  }

  func scheduleBackgroundHibernate(for entry: WarmMuseView, delaySeconds: Double) {
    entry.suspendTask?.cancel()
    entry.suspendTask = nil
    guard store.settings.pauseBackgroundConnections else {
      setBackgroundSuspended(entry, false)
      return
    }
    let accId = entry.accountId
    let delayNs = UInt64(max(0.2, delaySeconds) * 1_000_000_000)
    entry.suspendTask = Task { @MainActor [weak self, weak entry] in
      try? await Task.sleep(nanoseconds: delayNs)
      guard let self, let entry, !Task.isCancelled, !self.isQuitting else { return }
      entry.suspendTask = nil
      guard self.store.settings.pauseBackgroundConnections,
            self.warmPool[accId] === entry,
            !entry.isForeground,
            !self.syncingAccountIds.contains(accId),
            self.accountBotStates[accId] != "working" else { return }
      self.setBackgroundSuspended(entry, true)
    }
  }

  private func verifyForegroundHealth(_ accountId: String, entry: WarmMuseView) {
    Task { @MainActor [weak self, weak entry] in
      try? await Task.sleep(nanoseconds: 4_500_000_000)
      guard let self, let entry, !self.isQuitting,
            self.warmPool[accountId] === entry,
            entry.isForeground,
            !entry.webView.isLoading else { return }
      let urlStr = entry.webView.url?.absoluteString ?? ""
      if urlStr.isEmpty || urlStr == "about:blank" {
        entry.ready = false
        entry.hasPaintedOnce = false
        entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        return
      }
      let len = (try? await entry.webView.evaluateJavaScript("(document.body && document.body.innerText || '').trim().length")) as? Int ?? -1
      if len == 0 {
        entry.ready = false
        entry.hasPaintedOnce = false
        entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      }
    }
  }

  private var isSplitActive: Bool {
    guard let secId = splitSecondaryAccountId,
          secId != activeAccountId,
          store.accounts.contains(where: { $0.id == secId }) else {
      return false
    }
    return true
  }

  func layoutWebViews(animated: Bool = false) {
    guard containerView != nil, uiWebView != nil else { return }
    let showStage = activeSection == "accounts" && !modalOpen && activeAccountId != nil
    let baseFrame = currentStageFrame()
    let splitActive = showStage && isSplitActive

    let leftFrame: NSRect
    let rightFrame: NSRect
    if splitActive {
      let paneH = max(160, baseFrame.height - SPLIT_HEADER_HEIGHT)
      let usableW = max(240, baseFrame.width - SPLIT_DIVIDER_WIDTH)
      let leftW = round(usableW * splitRatio)
      let rightW = max(120, usableW - leftW)
      leftFrame = NSRect(x: baseFrame.minX, y: 0, width: leftW, height: paneH)
      rightFrame = NSRect(x: baseFrame.minX + leftW + SPLIT_DIVIDER_WIDTH, y: 0, width: rightW, height: paneH)
    } else {
      leftFrame = baseFrame
      rightFrame = baseFrame
    }

    let frameUpdates: [(WKWebView, NSRect, Bool)] = warmPool.compactMap { (accId, entry) in
      let isPrimary = showStage && accId == activeAccountId
      let isSecondary = splitActive && accId == splitSecondaryAccountId
      let shouldShow = isPrimary || isSecondary
      let targetFrame = isSecondary ? rightFrame : leftFrame
      if (shouldShow || !entry.hasPaintedOnce) && entry.webView.frame != targetFrame {
        return (entry.webView, targetFrame, shouldShow && entry.isForeground)
      }
      return nil
    }
    for (wv, frame, _) in frameUpdates.filter({ !$0.2 }) { wv.frame = frame }
    let animatedUpdates = frameUpdates.filter { $0.2 }
    if animated && !animatedUpdates.isEmpty {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.22
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        ctx.allowsImplicitAnimation = true
        for (wv, frame, _) in animatedUpdates { wv.animator().frame = frame }
      }
    } else if !animatedUpdates.isEmpty {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0
        ctx.allowsImplicitAnimation = false
        for (wv, frame, _) in animatedUpdates { wv.animator().frame = frame }
      }
    }

    for (accId, entry) in warmPool {
      let isPrimary = showStage && accId == activeAccountId
      let isSecondary = splitActive && accId == splitSecondaryAccountId
      let shouldShow = isPrimary || isSecondary
      let becameForeground = shouldShow && !entry.isForeground
      if shouldShow {
        if entry.webView.isHidden { entry.webView.isHidden = false }
        if entry.webView.superview == nil || !entry.isForeground {
          containerView.addSubview(entry.webView, positioned: .above, relativeTo: uiWebView)
        }
        entry.isForeground = true
        setBackgroundSuspended(entry, false)
        if becameForeground {
          entry.webView.needsLayout = true
          entry.webView.needsDisplay = true
          if entry.ready {
            entry.webView.evaluateJavaScript(MuseScripts.foregroundResumeReflowJs, completionHandler: nil)
          }
          verifyForegroundHealth(accId, entry: entry)
        }
      } else {
        if entry.webView.superview == nil || entry.isForeground {
          containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
        }
        entry.isForeground = false
        let shouldHide = entry.hasPaintedOnce
        if entry.webView.isHidden != shouldHide { entry.webView.isHidden = shouldHide }
        if entry.ready && !entry.bgSuspended && entry.suspendTask == nil && store.settings.pauseBackgroundConnections {
          scheduleBackgroundHibernate(for: entry, delaySeconds: 2.0)
        }
      }
    }
    hudToast.reposition(in: containerView)
  }

  // MARK: - Snapshot & Push to UI

  func makeSnapshot() -> ManagerSnapshot {
    let errs = accountErrors.map { AccountPageError(accountId: $0.key, message: $0.value) }
    let allBotAccIds = Set(accountBotStates.keys)
      .union(accountAutoApproveCounts.keys)
      .union(accountAutoCredCounts.keys)
    let botStates = allBotAccIds.map { id in
      AccountBotState(
        accountId: id,
        status: accountBotStates[id] ?? "idle",
        autoApproveCount: accountAutoApproveCounts[id],
        autoCredCount: accountAutoCredCounts[id]
      )
    }
    return ManagerSnapshot(
      platform: "darwin",
      appVersion: currentAppVersion(),
      activeSection: activeSection,
      accounts: store.accounts,
      activeAccountId: activeAccountId,
      warmAccountIds: warmPool.filter { $0.value.ready || $0.key == activeAccountId }.map(\.key),
      accountErrors: errs,
      accountBotStates: botStates,
      syncingAccountIds: Array(syncingAccountIds),
      settings: store.settings,
      notice: notice,
      userDataDir: userDataDir.path,
      downloads: downloadItems
    )
  }

  @discardableResult
  func persistAndEmit() -> ManagerSnapshot {
    StorePersistence.saveAtomic(store, to: storeUrl)
    let snap = makeSnapshot()
    emitSnapshot(snap)
    return snap
  }

  func emitSnapshot(_ snap: ManagerSnapshot? = nil) {
    let s = snap ?? makeSnapshot()
    guard let data = try? JSONEncoder().encode(s),
          let json = String(data: data, encoding: .utf8) else { return }
    uiWebView?.evaluateJavaScript("window.__museOnSnapshot && window.__museOnSnapshot(\(json));", completionHandler: nil)
  }

  // MARK: - WKWebView Pool, Auto-Approve Sync & Probing

  private func effectiveSameProxyWarmLimit() -> Int {
    if store.settings.isolateSameProxyKeepAlive { return 1 }
    return max(1, min(MAX_WARM_VIEWS, store.settings.sameProxyWarmLimit))
  }

  private func normalizedProxyKey(for account: MuseAccountRecord) -> String {
    (account.proxyUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private func normalizedProxyKey(forAccountId accountId: String) -> String {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return "" }
    return normalizedProxyKey(for: acc)
  }

  private func removeWarmEntry(_ accountId: String) {
    if let entry = warmPool.removeValue(forKey: accountId) {
      entry.suspendTask?.cancel()
      entry.suspendTask = nil
      entry.webView.configuration.userContentController.removeScriptMessageHandler(forName: "museAutoCred")
      entry.webView.stopLoading()
      entry.webView.removeFromSuperview()
    }
  }

  private func releaseSameProxyPeers(for target: MuseAccountRecord, reservingNewSlot: Bool = false) {
    let limit = effectiveSameProxyWarmLimit()
    let tp = normalizedProxyKey(for: target)
    let extraSlot = (reservingNewSlot && warmPool[target.id] == nil) ? 1 : 0
    while true {
      let groupIds = warmPool.keys.filter { normalizedProxyKey(forAccountId: $0) == tp }
      if groupIds.count + extraSlot <= limit { break }
      let evictable = groupIds
        .filter { $0 != target.id && $0 != activeAccountId && $0 != splitSecondaryAccountId }
        .compactMap { warmPool[$0] }
        .min(by: { $0.lastUsedMs < $1.lastUsedMs })
      guard let victim = evictable else { break }
      removeWarmEntry(victim.accountId)
    }
  }

  func ensureAccountView(
    _ accountId: String,
    foreground: Bool,
    initialCookies: [CookieSpec]? = nil,
    clearBeforeImport: Bool = false
  ) async throws -> WarmMuseView {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { throw AppError("账号不存在") }
    if let existing = warmPool[accountId], initialCookies == nil {
      existing.lastUsedMs = nowMs()
      if foreground { releaseSameProxyPeers(for: acc, reservingNewSlot: false) }
      return existing
    }
    removeWarmEntry(accountId)
    releaseSameProxyPeers(for: acc, reservingNewSlot: true)
    if warmPool.count >= MAX_WARM_VIEWS {
      if let oldest = warmPool.values
        .filter({ $0.accountId != accountId && $0.accountId != activeAccountId && $0.accountId != splitSecondaryAccountId })
        .min(by: { $0.lastUsedMs < $1.lastUsedMs }) {
        removeWarmEntry(oldest.accountId)
      }
    }
    let entry = WarmMuseView(
      accountId: accountId,
      account: acc,
      enableQuotaProbe: store.settings.enableQuotaProbe,
      frame: currentStageFrame(),
      controller: self
    )
    warmPool[accountId] = entry
    entry.webView.isHidden = false
    if foreground {
      entry.isForeground = true
      containerView.addSubview(entry.webView, positioned: .above, relativeTo: uiWebView)
    } else {
      entry.isForeground = false
      containerView.addSubview(entry.webView, positioned: .below, relativeTo: uiWebView)
    }

    if clearBeforeImport {
      await entry.dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
    if let cookies = initialCookies, !cookies.isEmpty {
      for spec in cookies {
        if let hc = makeHTTPCookie(from: spec) {
          await entry.dataStore.httpCookieStore.setCookie(hc)
        }
      }
    }

    entry.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
    layoutWebViews()
    return entry
  }

  private func hasSameProxyWarmConflict(for account: MuseAccountRecord) -> Bool {
    let limit = effectiveSameProxyWarmLimit()
    let tp = normalizedProxyKey(for: account)
    var count = warmPool.keys.filter { $0 != account.id && normalizedProxyKey(forAccountId: $0) == tp }.count
    if let activeId = activeAccountId,
       activeId != account.id,
       warmPool[activeId] == nil,
       normalizedProxyKey(forAccountId: activeId) == tp {
      count += 1
    }
    return count >= limit
  }

  private func prewarmEligibleColdAccounts() async {
    guard !prewarmInflight && !isQuitting else { return }
    guard !store.settings.pauseBackgroundConnections else { return }
    prewarmInflight = true
    defer { prewarmInflight = false }

    let candidates = store.accounts.filter { $0.authState != "logged_out" && warmPool[$0.id] == nil }
    for acc in candidates {
      if isQuitting || warmPool.count >= MAX_WARM_VIEWS { break }
      if warmPool[acc.id] != nil || hasSameProxyWarmConflict(for: acc) { continue }
      _ = try? await ensureAccountView(acc.id, foreground: false)
      emitSnapshot()
      try? await Task.sleep(nanoseconds: 1_200_000_000)
    }
  }

  @discardableResult
  private func reclaimIdleBackgroundViews(forceAll: Bool = false) -> Int {
    if !forceAll && !store.settings.pauseBackgroundConnections { return 0 }
    let now = nowMs()
    let idleThresholdMs: Int64 = forceAll ? 0 : 4 * 60 * 1000
    var toEvict: [String] = []
    for (accId, entry) in warmPool {
      if accId == activeAccountId || accId == splitSecondaryAccountId { continue }
      if entry.isForeground || syncingAccountIds.contains(accId) { continue }
      let bot = accountBotStates[accId] ?? "idle"
      if !forceAll && (bot == "working" || bot == "needs_auth") { continue }
      if forceAll || (now - entry.lastUsedMs >= idleThresholdMs) {
        toEvict.append(accId)
      }
    }
    for id in toEvict { removeWarmEntry(id) }
    if !toEvict.isEmpty {
      layoutWebViews()
      emitSnapshot()
    }
    return toEvict.count
  }

  func syncRuntimeConfigToView(_ entry: WarmMuseView) async {
    let st = store.settings
    let js = """
    (() => {
      const prevAutoFill = window.__museAutoFillCreds === true;
      window.__museQuotaProbeEnabled = \(st.enableQuotaProbe ? "true" : "false");
      window.__museAutoApprove = \(st.autoApprove ? "true" : "false");
      window.__museAutoApprovePreferAlways = \(st.autoApprovePreferAlways ? "true" : "false");
      window.__museAutoApproveAllPermissions = \(st.autoApproveAllPermissions ? "true" : "false");
      window.__museAutoApproveCooldownMs = \(max(1200, st.autoApproveCooldownMs));
      window.__museAutoApproveExtraDanger = \(MuseScripts.jsonString(st.autoApproveExtraDanger));
      window.__museAutoFillCreds = \(st.autoFillCreds ? "true" : "false");
      if (!prevAutoFill && window.__museAutoFillCreds && typeof window.__museSyncCredSeen === 'function') {
        window.__museSyncCredSeen();
      }
    })();
    """
    _ = try? await entry.webView.evaluateJavaScript(js)
  }

  func syncRuntimeConfigToAllViews() async {
    for entry in warmPool.values { await syncRuntimeConfigToView(entry) }
  }

  // MARK: - Secure Storage Credential Autofill

  private func makeIsolatedCredentialWebView(for accountId: String, frame: NSRect) -> WKWebView? {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return nil }
    let uuid = deterministicDataStoreUUID(for: accountId)
    let ds = warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      ds.proxyConfigurations = [proxyCfg]
    } else {
      ds.proxyConfigurations = []
    }
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = ds
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
    let ucc = WKUserContentController()
    if let tz = acc.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    cfg.userContentController = ucc
    let wv = WKWebView(frame: frame, configuration: cfg)
    wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    return wv
  }

  func handleAutoCredRequest(accountId: String, href: String, siteHost: String, captureAuthId: String) {
    guard store.settings.autoFillCreds else { return }
    guard let url = URL(string: href), isMuseCredentialUrl(url) else { return }
    let dedupeKey = captureAuthId.isEmpty ? href : captureAuthId
    guard !handledCredAuthIds.contains(dedupeKey) else { return }

    let fallbackHost = siteHost.isEmpty ? extractSiteHostFromCredentialUrl(url) : siteHost
    let hasAnyCred = store.settings.resolveCredential(forSiteHost: fallbackHost) != nil
      || !store.settings.autoFillCredsPassword.isEmpty
      || store.settings.autoFillCredsRules.contains(where: { !$0.password.isEmpty })
    guard hasAnyCred else {
      notice = "检测到安全存储登录请求，请先在「设置 → 自动化」中填写默认账号和密码"
      emitSnapshot()
      if let containerView {
        hudToast.show(kind: .error, title: "尚未配置安全存储自动填充密码", subtitle: "请前往「设置 → 自动化」填写默认账号密码", revealURL: nil, autoDismissSeconds: 5.5, in: containerView)
      }
      return
    }

    handledCredAuthIds.insert(dedupeKey)
    if handledCredAuthIds.count > 400 {
      handledCredAuthIds.removeAll()
      handledCredAuthIds.insert(dedupeKey)
    }

    let useSilentRunner = store.settings.autoFillCredsSilent && store.settings.autoFillCredsAutoSubmit
    if useSilentRunner {
      guard let bgWv = makeIsolatedCredentialWebView(for: accountId, frame: NSRect(x: 0, y: 0, width: 520, height: 640)) else { return }
      // Attach below uiWebView with isHidden=false so WebKit keeps React timers & layout active without stealing focus.
      bgWv.isHidden = false
      containerView.addSubview(bgWv, positioned: .below, relativeTo: uiWebView)
      let delegate = CredPopupDelegate()
      var closedByPage = false
      delegate.onDidClose = { closedByPage = true }
      bgWv.uiDelegate = delegate
      let wvKey = ObjectIdentifier(bgWv)
      credPopupDelegates[wvKey] = delegate
      bgWv.load(URLRequest(url: url))
      Task { @MainActor [weak self, weak bgWv] in
        guard let self, let bgWv else { return }
        defer {
          self.credPopupDelegates.removeValue(forKey: wvKey)
          bgWv.stopLoading()
          bgWv.removeFromSuperview()
        }
        await self.runCredentialFillLoop(
          accountId: accountId,
          webView: bgWv,
          initialSiteHost: fallbackHost,
          popupWindow: nil,
          isBackgroundRunner: true,
          wasClosedByPage: { closedByPage }
        )
      }
    } else {
      let popWin = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 540, height: 620),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
      )
      popWin.title = "Muse · 安全存储自动填充"
      popWin.center()
      popWin.isReleasedWhenClosed = false
      guard let popWv = makeIsolatedCredentialWebView(for: accountId, frame: popWin.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 540, height: 620)) else { return }
      popWv.autoresizingMask = [.width, .height]
      let delegate = CredPopupDelegate()
      var closedByPage = false
      delegate.onDidClose = { [weak popWin] in
        closedByPage = true
        popWin?.orderOut(nil)
        popWin?.close()
      }
      popWv.uiDelegate = delegate
      let wvKey = ObjectIdentifier(popWv)
      credPopupDelegates[wvKey] = delegate
      popWin.contentView = popWv
      credPopupWindows.removeAll { !$0.isVisible }
      credPopupWindows.append(popWin)
      popWin.makeKeyAndOrderFront(nil)
      popWv.load(URLRequest(url: url))
      Task { @MainActor [weak self, weak popWv, weak popWin] in
        guard let self, let popWv else { return }
        defer { self.credPopupDelegates.removeValue(forKey: wvKey) }
        await self.runCredentialFillLoop(
          accountId: accountId,
          webView: popWv,
          initialSiteHost: fallbackHost,
          popupWindow: popWin,
          isBackgroundRunner: false,
          wasClosedByPage: { closedByPage }
        )
      }
    }
  }

  func handleCredentialPopupLoaded(accountId: String, webView: WKWebView, window: NSWindow?, initialSiteHost: String) {
    guard store.settings.autoFillCreds else { return }
    let key = ObjectIdentifier(webView)
    guard !inflightCredPopups.contains(key) else { return }
    Task { @MainActor [weak self, weak webView, weak window] in
      guard let self, let webView else { return }
      await self.runCredentialFillLoop(
        accountId: accountId,
        webView: webView,
        initialSiteHost: initialSiteHost,
        popupWindow: window,
        isBackgroundRunner: false,
        wasClosedByPage: { false }
      )
    }
  }

  private func recordAutoCredSuccess(accountId: String, siteHost: String, isBackgroundRunner: Bool) {
    accountAutoCredCounts[accountId, default: 0] += 1
    let alias = store.accounts.first(where: { $0.id == accountId })?.alias ?? "Muse"
    let siteLabel = siteHost.isEmpty ? "安全存储" : siteHost
    notice = "已为「\(alias)」自动提交 \(siteLabel) 安全存储凭证"
    emitSnapshot()

    let isHiddenOrBg = isBackgroundRunner
      || (accountId != activeAccountId && accountId != splitSecondaryAccountId)
      || !NSApp.isActive
      || !(window?.isVisible ?? true)
    if let containerView, window?.isVisible == true {
      hudToast.show(
        kind: .saved,
        title: "已自动提交安全存储凭证",
        subtitle: "\(alias) · \(siteLabel)",
        revealURL: nil,
        autoDismissSeconds: 4.5,
        in: containerView
      )
    }
    if isHiddenOrBg {
      postDesktopNotification(
        title: "安全存储已自动完成",
        body: "已为「\(alias)」自动填充并提交 \(siteLabel) 登录凭证",
        accountId: accountId
      )
    }
  }

  private func runCredentialFillLoop(
    accountId: String,
    webView: WKWebView,
    initialSiteHost: String,
    popupWindow: NSWindow?,
    isBackgroundRunner: Bool,
    wasClosedByPage: @escaping () -> Bool
  ) async {
    let key = ObjectIdentifier(webView)
    guard !inflightCredPopups.contains(key) else { return }
    inflightCredPopups.insert(key)
    defer { inflightCredPopups.remove(key) }

    var resolvedHost = initialSiteHost
    var didSubmit = false

    for tick in 0..<58 {
      if isQuitting { return }
      if wasClosedByPage() {
        if didSubmit { recordAutoCredSuccess(accountId: accountId, siteHost: resolvedHost, isBackgroundRunner: isBackgroundRunner) }
        return
      }
      if let popWin = popupWindow, tick > 3 && !popWin.isVisible {
        if didSubmit { recordAutoCredSuccess(accountId: accountId, siteHost: resolvedHost, isBackgroundRunner: isBackgroundRunner) }
        return
      }

      if !isMuseCredentialUrl(webView.url) {
        try? await Task.sleep(nanoseconds: 350_000_000)
        continue
      }

      if let probeRaw = (try? await webView.evaluateJavaScript(MuseScripts.extractCredentialFormSiteHostJs)) as? String,
         let probeData = probeRaw.data(using: .utf8),
         let probeObj = try? JSONSerialization.jsonObject(with: probeData) as? [String: Any] {
        let ready = (probeObj["ready"] as? Bool) == true
        let detectedHost = ((probeObj["siteHost"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !detectedHost.isEmpty { resolvedHost = detectedHost }
        if !ready {
          try? await Task.sleep(nanoseconds: 350_000_000)
          continue
        }
      }

      guard let cred = store.settings.resolveCredential(forSiteHost: resolvedHost) else {
        let targetName = resolvedHost.isEmpty ? "当前网站" : resolvedHost
        notice = "检测到「\(targetName)」安全存储请求，请先在「设置 → 自动化」中配置密码"
        emitSnapshot()
        if let containerView, window?.isVisible == true {
          hudToast.show(kind: .error, title: "未配置匹配的安全存储密码", subtitle: targetName, revealURL: nil, autoDismissSeconds: 5.5, in: containerView)
        }
        return
      }

      let fillJs = MuseScripts.buildCredentialFormFillJs(
        username: cred.username,
        password: cred.password,
        saveToStore: store.settings.autoFillCredsSaveToStore,
        autoSubmit: store.settings.autoFillCredsAutoSubmit
      )
      guard let raw = (try? await webView.evaluateJavaScript(fillJs)) as? String,
            let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let state = obj["state"] as? String else {
        try? await Task.sleep(nanoseconds: 350_000_000)
        continue
      }
      let message = (obj["message"] as? String) ?? ""

      switch state {
      case "done":
        recordAutoCredSuccess(accountId: accountId, siteHost: resolvedHost, isBackgroundRunner: isBackgroundRunner)
        try? await Task.sleep(nanoseconds: 900_000_000)
        if let popWin = popupWindow {
          popWin.orderOut(nil)
          popWin.close()
          credPopupWindows.removeAll { $0 === popWin }
        }
        return

      case "filled_only":
        notice = "已自动填好安全存储账号密码，请确认后点击「保存并继续」"
        emitSnapshot()
        if let popWin = popupWindow {
          popWin.makeKeyAndOrderFront(nil)
          NSApp.activate(ignoringOtherApps: true)
        }
        return

      case "skipped_otp":
        let alias = store.accounts.first(where: { $0.id == accountId })?.alias ?? "Muse"
        notice = "检测到验证码或敏感卡片，已跳过自动填充，请手动处理"
        emitSnapshot()
        postDesktopNotification(title: "需要手动输入验证码", body: "「\(alias)」出现验证码或敏感卡片请求，请前往处理", accountId: accountId, force: isBackgroundRunner)
        return

      case "error":
        let errText = message.isEmpty ? "安全存储凭证未能提交" : message
        notice = "安全存储自动填充提示：\(errText)"
        emitSnapshot()
        if let containerView, window?.isVisible == true {
          hudToast.show(kind: .error, title: "安全存储自动填充未成功", subtitle: errText, revealURL: nil, autoDismissSeconds: 6.0, in: containerView)
        }
        if isBackgroundRunner {
          let alias = store.accounts.first(where: { $0.id == accountId })?.alias ?? "Muse"
          postDesktopNotification(title: "安全存储自动填充失败", body: "「\(alias)」：\(errText)", accountId: accountId, force: true)
        }
        return

      case "submitting":
        didSubmit = true
        try? await Task.sleep(nanoseconds: 400_000_000)

      default:
        try? await Task.sleep(nanoseconds: 350_000_000)
      }
    }

    if didSubmit {
      recordAutoCredSuccess(accountId: accountId, siteHost: resolvedHost, isBackgroundRunner: isBackgroundRunner)
      if let popWin = popupWindow {
        popWin.orderOut(nil)
        popWin.close()
        credPopupWindows.removeAll { $0 === popWin }
      }
    } else if isBackgroundRunner {
      notice = "安全存储后台自动填充超时，可点击卡片上的「添加」手动重试"
      emitSnapshot()
    }
  }

  /// Recreates warm views cleanly when `enableQuotaProbe` toggles so `document_start` script switches
  /// cleanly between quota-hook mode and zero-hook pure mode.
  private func rebuildWarmViewsForQuotaToggle() async {
    let activeId = activeAccountId
    let secId = splitSecondaryAccountId
    for id in Array(warmPool.keys) { removeWarmEntry(id) }
    if let activeId { _ = try? await ensureAccountView(activeId, foreground: true) }
    if let secId, secId != activeId { _ = try? await ensureAccountView(secId, foreground: true) }
    layoutWebViews()
    emitSnapshot()
  }

  private func writeCookies(_ cookies: [CookieSpec], toAccountId accountId: String) async -> Int {
    let uuid = deterministicDataStoreUUID(for: accountId)
    let dataStore = warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
    var count = 0
    for spec in cookies where isMuseAllowedCookieDomain(spec.domain) {
      if let hc = makeHTTPCookie(from: spec) {
        await dataStore.httpCookieStore.setCookie(hc)
        count += 1
      }
    }
    return count
  }

  private func readCookies(fromAccountId accountId: String) async -> [CookieSpec] {
    let uuid = deterministicDataStoreUUID(for: accountId)
    let dataStore = warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
    let all = await dataStore.httpCookieStore.allCookies()
    return all.filter { isMuseAllowedCookieDomain($0.domain) }.map(cookieSpec(from:))
  }

  func isWarmViewCurrent(_ accountId: String, view: WarmMuseView) -> Bool {
    warmPool[accountId] === view
  }

  func isActiveAccount(_ accountId: String) -> Bool {
    activeAccountId == accountId
  }

  func accountMissingMetadata(_ accountId: String) -> Bool {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { return false }
    if acc.authState == "logged_out" { return false }
    if store.settings.enableQuotaProbe && acc.quotaDetail == nil { return true }
    return acc.email == nil || acc.avatarUrl == nil
  }

  func shouldForceQuotaProbe(_ accountId: String) -> Bool {
    guard store.settings.enableQuotaProbe,
          let acc = store.accounts.first(where: { $0.id == accountId }) else { return false }
    return acc.authState != "logged_out" && acc.quotaDetail == nil
  }

  private func refreshAllCookieExpiries() async {
    var changed = false
    for idx in store.accounts.indices {
      let accId = store.accounts[idx].id
      if store.accounts[idx].authState == "logged_out" { continue }
      let cookies = await readCookies(fromAccountId: accId)
      if store.accounts[idx].email == nil, let hint = extractEmailHintFromCookies(cookies) {
        store.accounts[idx].email = hint
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
          store.accounts[idx].alias = hint
        }
        changed = true
      }
      let exp = summarizeCookieExpiry(cookies)
      let expChanged: Bool = {
        switch (store.accounts[idx].cookieExpiresAtMs, exp.expiresAtMs) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= 3_600_000
        default: return true
        }
      }()
      if expChanged || store.accounts[idx].cookieSessionOnly != exp.sessionOnly {
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        changed = true
      }
    }
    if changed { persistAndEmit() }
  }

  func probeAccountView(_ accountId: String, forceQuota: Bool, customWebView: WKWebView? = nil) async {
    guard let targetWv = customWebView ?? warmPool[accountId]?.webView,
          store.accounts.contains(where: { $0.id == accountId }) else { return }

    let effectiveForceQuota = forceQuota && store.settings.enableQuotaProbe
    let warmEntryForWake = (customWebView == nil && effectiveForceQuota) ? warmPool[accountId] : nil
    if let warmEntryForWake, warmEntryForWake.bgSuspended {
      setBackgroundSuspended(warmEntryForWake, false)
    }
    defer {
      if let warmEntryForWake, !warmEntryForWake.isForeground, store.settings.pauseBackgroundConnections {
        scheduleBackgroundHibernate(for: warmEntryForWake, delaySeconds: 2.0)
      }
    }

    if effectiveForceQuota {
      let triggerJs = """
      (() => {
        try {
          if (typeof window.__museVerifySession === 'function') window.__museVerifySession(true);
          if (typeof window.__museRefreshIdentity === 'function') window.__museRefreshIdentity();
          if (typeof window.__museRefreshBackendQuota === 'function') window.__museRefreshBackendQuota(true);
        } catch (_) {}
      })();
      """
      _ = try? await targetWv.evaluateJavaScript(triggerJs)
      for _ in 0..<5 {
        try? await Task.sleep(nanoseconds: 720_000_000)
        let ready = (try? await targetWv.evaluateJavaScript("Boolean(window.__museQuotaDetail && !window.__museQuotaInflight)")) as? Bool ?? false
        if ready { break }
      }
    }

    guard let raw = (try? await targetWv.evaluateJavaScript(MuseScripts.identityProbeJs)) as? String,
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let idx = store.accounts.firstIndex(where: { $0.id == accountId }) else { return }

    var changed = false
    var transientChanged = false
    let pageErr = (obj["pageError"] as? String) ?? ""
    if !pageErr.isEmpty {
      if accountErrors[accountId] != pageErr { accountErrors[accountId] = pageErr; transientChanged = true }
    } else if accountErrors.removeValue(forKey: accountId) != nil {
      transientChanged = true
    }

    if let typed = obj["typed"] as? String, !typed.isEmpty {
      typedEmailHints[accountId] = typed
    }

    let nextBotStatus = (obj["botStatus"] as? String) ?? "idle"
    if updateBotStatus(accountId, nextStatus: nextBotStatus, allowNotify: customWebView == nil) {
      transientChanged = true
    }
    if let cnt = (obj["autoApproveCount"] as? NSNumber)?.intValue, cnt >= 0 {
      if accountAutoApproveCounts[accountId] != cnt {
        accountAutoApproveCounts[accountId] = cnt
        transientChanged = true
      }
    }

    if (obj["loggedOut"] as? Bool) == true {
      if store.accounts[idx].authState != "logged_out" {
        store.accounts[idx].authState = "logged_out"
        store.accounts[idx].quotaText = nil
        store.accounts[idx].quotaPercent = nil
        store.accounts[idx].quotaDetail = nil
        store.accounts[idx].cookieExpiresAtMs = nil
        store.accounts[idx].cookieSessionOnly = false
        changed = true
      }
    } else if (obj["auth"] as? Bool) == true {
      if store.accounts[idx].authState != "authenticated" {
        store.accounts[idx].authState = "authenticated"
        changed = true
      }
      if store.accounts[idx].alias.hasPrefix("待登录账号") {
        let fallback = store.accounts[idx].alias.replacingOccurrences(of: "待登录账号", with: "Muse 账号")
        store.accounts[idx].alias = store.accounts[idx].email ?? typedEmailHints[accountId] ?? store.accounts[idx].displayName ?? fallback
        store.accounts[idx].autoAlias = true
        changed = true
      }
    }

    let emailAuthoritative = (obj["emailAuthoritative"] as? Bool) == true
    let typedEmail = ((obj["auth"] as? Bool) == true) ? typedEmailHints[accountId] : nil
    let detectedEmail = (obj["email"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? typedEmail
    let isAuthoritative = emailAuthoritative || (typedEmail != nil && detectedEmail == typedEmail)
    if let email = detectedEmail {
      let canUpdate = (store.accounts[idx].email == nil) || (isAuthoritative && !store.accounts[idx].emailLocked)
      if canUpdate && store.accounts[idx].email != email {
        store.accounts[idx].email = email
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
          store.accounts[idx].alias = email
          store.accounts[idx].autoAlias = true
        }
        changed = true
      }
    }
    if let dn = obj["displayName"] as? String, !dn.isEmpty, store.accounts[idx].displayName != dn {
      store.accounts[idx].displayName = dn
      if (store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号")) && store.accounts[idx].email == nil {
        store.accounts[idx].alias = dn
      }
      changed = true
    }
    if let av = obj["avatar"] as? String, !av.isEmpty, store.accounts[idx].avatarUrl != av {
      store.accounts[idx].avatarUrl = av
      changed = true
    }
    if store.settings.enableQuotaProbe {
      if let qdObj = obj["quotaDetail"], !(qdObj is NSNull),
         let qdData = try? JSONSerialization.data(withJSONObject: qdObj),
         let qd = try? JSONDecoder().decode(QuotaDetail.self, from: qdData) {
        if store.accounts[idx].quotaDetail != qd {
          store.accounts[idx].quotaDetail = qd
          store.accounts[idx].quotaText = (obj["quotaText"] as? String) ?? qd.planValue
          store.accounts[idx].quotaPercent = obj["quotaPct"] as? Int
          store.accounts[idx].lastSyncedAtMs = nowMs()
          changed = true
        }
      } else if let qt = obj["quotaText"] as? String, !qt.isEmpty, qt != "正在同步额度…", store.accounts[idx].quotaDetail == nil {
        if store.accounts[idx].quotaText != qt {
          store.accounts[idx].quotaText = qt
          store.accounts[idx].quotaPercent = obj["quotaPct"] as? Int
          changed = true
        }
      }
    }

    let cookies = await readCookies(fromAccountId: accountId)
    if store.accounts[idx].email == nil, let hint = extractEmailHintFromCookies(cookies) {
      store.accounts[idx].email = hint
      if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") || store.accounts[idx].alias.hasPrefix("Muse 账号") {
        store.accounts[idx].alias = hint
      }
      changed = true
    }

    if store.accounts[idx].authState != "logged_out" {
      let exp = summarizeCookieExpiry(cookies)
      let expChanged: Bool = {
        switch (store.accounts[idx].cookieExpiresAtMs, exp.expiresAtMs) {
        case (nil, nil): return false
        case let (a?, b?): return abs(a - b) >= 3_600_000
        default: return true
        }
      }()
      if expChanged || store.accounts[idx].cookieSessionOnly != exp.sessionOnly {
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        changed = true
      }
    }
    if changed { persistAndEmit() }
    else if transientChanged { emitSnapshot() }

    if store.accounts[idx].authState == "authenticated" && store.accounts[idx].email == nil {
      scheduleSilentMetaEmailProbe(accountId: accountId, cookies: cookies)
    }
  }

  private func syncColdAccountInBackground(_ accountId: String) async {
    guard store.settings.enableQuotaProbe,
          warmPool[accountId] == nil,
          let acc = store.accounts.first(where: { $0.id == accountId }),
          acc.authState != "logged_out" else { return }

    syncingAccountIds.insert(accountId)
    emitSnapshot()
    defer {
      syncingAccountIds.remove(accountId)
      emitSnapshot()
    }

    let uuid = deterministicDataStoreUUID(for: accountId)
    let ds = WKWebsiteDataStore(forIdentifier: uuid)
    if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
      ds.proxyConfigurations = [proxyCfg]
    } else {
      ds.proxyConfigurations = []
    }
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = ds
    let ucc = WKUserContentController()
    if let tz = acc.timezone, !tz.isEmpty {
      ucc.addUserScript(WKUserScript(source: MuseScripts.timezoneOverrideJs(tz), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
    ucc.addUserScript(WKUserScript(source: MuseScripts.runtimeInitJs(enableQuotaProbe: true), injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.userContentController = ucc

    let tempWv = WKWebView(frame: NSRect(x: -2400, y: -2400, width: 1024, height: 768), configuration: cfg)
    tempWv.isHidden = true
    tempWv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    containerView.addSubview(tempWv)
    defer {
      tempWv.stopLoading()
      tempWv.removeFromSuperview()
    }

    tempWv.load(URLRequest(url: URL(string: "https://muse.ai/")!))
    for attempt in 0..<10 {
      try? await Task.sleep(nanoseconds: attempt == 0 ? 2_200_000_000 : 1_300_000_000)
      if isQuitting || warmPool[accountId] != nil || !store.settings.enableQuotaProbe { break }
      let shouldForce = (attempt == 1 || attempt == 4)
      await probeAccountView(accountId, forceQuota: shouldForce, customWebView: tempWv)
      guard let cur = store.accounts.first(where: { $0.id == accountId }) else { break }
      if cur.authState == "logged_out" { break }
      if cur.quotaDetail != nil && cur.avatarUrl != nil { break }
    }
  }

  private func syncMissingColdAccounts() async {
    guard store.settings.enableQuotaProbe, !coldSyncInflight else { return }
    coldSyncInflight = true
    defer { coldSyncInflight = false }

    let targets = store.accounts
      .filter { $0.authState != "logged_out" && warmPool[$0.id] == nil && ($0.quotaDetail == nil || $0.avatarUrl == nil || $0.email == nil) }
      .map(\.id)
    for id in targets {
      if isQuitting || !store.settings.enableQuotaProbe { break }
      await syncColdAccountInBackground(id)
      try? await Task.sleep(nanoseconds: 800_000_000)
    }
  }

  private func refreshAllAccounts(includeCold: Bool) async {
    await refreshAllCookieExpiries()
    guard store.settings.enableQuotaProbe else { return }
    for id in Array(warmPool.keys) {
      if isQuitting { break }
      syncingAccountIds.insert(id)
      emitSnapshot()
      await probeAccountView(id, forceQuota: true)
      syncingAccountIds.remove(id)
      emitSnapshot()
      try? await Task.sleep(nanoseconds: 600_000_000)
    }
    if includeCold && !coldSyncInflight {
      coldSyncInflight = true
      defer { coldSyncInflight = false }
      let coldAccounts = store.accounts.filter { $0.authState != "logged_out" && warmPool[$0.id] == nil }
      for acc in coldAccounts {
        if isQuitting { break }
        await syncColdAccountInBackground(acc.id)
        try? await Task.sleep(nanoseconds: 600_000_000)
      }
    }
  }

  private func scheduleSilentMetaEmailProbe(accountId: String, cookies: [CookieSpec]) {
    guard !metaEmailProbeInflight.contains(accountId) else { return }
    let now = nowMs()
    if let prev = metaEmailProbedAtMs[accountId], now - prev < 180_000 { return }
    let hasMetaCookies = cookies.contains { hostMatchesDomain($0.domain, "meta.com") }
    guard hasMetaCookies, let acc = store.accounts.first(where: { $0.id == accountId }) else { return }

    metaEmailProbeInflight.insert(accountId)
    metaEmailProbedAtMs[accountId] = now

    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.metaEmailProbeInflight.remove(accountId) }

      let uuid = deterministicDataStoreUUID(for: accountId)
      let ds = self.warmPool[accountId]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
      if let proxyUrl = acc.proxyUrl, let proxyCfg = makeProxyConfiguration(from: proxyUrl) {
        ds.proxyConfigurations = [proxyCfg]
      }
      let cfg = WKWebViewConfiguration()
      cfg.websiteDataStore = ds
      let tempWv = WKWebView(frame: NSRect(x: -2000, y: -2000, width: 800, height: 600), configuration: cfg)
      tempWv.isHidden = true
      tempWv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
      self.containerView.addSubview(tempWv)
      defer {
        tempWv.stopLoading()
        tempWv.removeFromSuperview()
      }

      tempWv.load(URLRequest(url: URL(string: "https://accountscenter.meta.com/")!))
      for attempt in 0..<15 {
        try? await Task.sleep(nanoseconds: attempt == 0 ? 1_000_000_000 : 700_000_000)
        guard let curIdx = self.store.accounts.firstIndex(where: { $0.id == accountId }),
              self.store.accounts[curIdx].email == nil else { break }
        guard let raw = (try? await tempWv.evaluateJavaScript(MuseScripts.identityProbeJs)) as? String,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        if (obj["loggedOut"] as? Bool) == true { break }
        if let email = obj["email"] as? String, !email.isEmpty {
          self.store.accounts[curIdx].email = email
          if self.store.accounts[curIdx].autoAlias || self.store.accounts[curIdx].alias.hasPrefix("待登录账号") || self.store.accounts[curIdx].alias.hasPrefix("Muse 账号") {
            self.store.accounts[curIdx].alias = email
            self.store.accounts[curIdx].autoAlias = true
          }
          self.persistAndEmit()
          break
        }
      }
    }
  }

  private func updateBotStatus(_ accountId: String, nextStatus: String, allowNotify: Bool) -> Bool {
    let prev = accountBotStates[accountId] ?? "idle"
    guard prev != nextStatus else { return false }
    accountBotStates[accountId] = nextStatus
    updateTrayTooltip()
    if allowNotify {
      let isBackgroundOrHidden = (accountId != activeAccountId && accountId != splitSecondaryAccountId) || !NSApp.isActive || !(window?.isVisible ?? true)
      if isBackgroundOrHidden, let alias = store.accounts.first(where: { $0.id == accountId })?.alias {
        if prev == "working" && nextStatus == "idle" {
          postDesktopNotification(title: "Muse 任务已完成", body: "「\(alias)」已完成回复，点击前往查看", accountId: accountId)
        } else if nextStatus == "needs_auth" {
          postDesktopNotification(title: "Muse 等待确认 / 批准", body: "「\(alias)」正在等待确认执行，点击前往处理", accountId: accountId)
        }
      }
    }
    return true
  }

  private func updateTrayTooltip() {
    let pendingCount = accountBotStates.values.filter { $0 == "needs_auth" }.count
    statusItem?.button?.toolTip = pendingCount > 0 ? "Muse Switcher Lite · \(pendingCount) 个账号等待确认" : "Muse Switcher Lite"
  }

  private func probeBackgroundBotStatus(_ accountId: String) async {
    guard let entry = warmPool[accountId], entry.ready else { return }
    guard let raw = (try? await entry.webView.evaluateJavaScript(MuseScripts.lightBotStatusProbeJs)) as? String else { return }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var st = ""
    var cnt: Int? = nil
    if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let s = obj["status"] as? String { st = s }
      if let n = (obj["autoApproveCount"] as? NSNumber)?.intValue, n >= 0 { cnt = n }
    } else {
      st = trimmed
    }
    var changed = false
    if ["idle", "working", "needs_auth"].contains(st) {
      changed = updateBotStatus(accountId, nextStatus: st, allowNotify: true)
    }
    if let cnt, accountAutoApproveCounts[accountId] != cnt {
      accountAutoApproveCounts[accountId] = cnt
      changed = true
    }
    if changed { emitSnapshot() }
  }

  private func startTimers() {
    probeTimer?.invalidate()
    probeIdleTickCount = 0
    probeTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        let windowHidden = (self.window == nil) || !self.window.isVisible || self.window.isMiniaturized
        let hasActiveWork = self.store.settings.autoApprove
          || self.store.settings.autoFillCreds
          || self.accountBotStates.values.contains(where: { $0 == "working" || $0 == "needs_auth" })
        if windowHidden && !hasActiveWork {
          self.probeIdleTickCount += 1
          if self.probeIdleTickCount % 4 != 0 { return }
        } else {
          self.probeIdleTickCount = 0
        }
        if let id = self.activeAccountId, self.warmPool[id] != nil {
          await self.probeAccountView(id, forceQuota: false)
        }
        for (bgId, entry) in self.warmPool where bgId != self.activeAccountId && entry.ready {
          await self.probeBackgroundBotStatus(bgId)
        }
        self.reclaimIdleBackgroundViews(forceAll: false)
      }
    }
    restartSilentSyncTimer()
  }

  private func restartSilentSyncTimer() {
    silentSyncTimer?.invalidate()
    silentSyncTimer = nil
    let mins = store.settings.silentSyncIntervalMins
    guard store.settings.enableQuotaProbe && mins > 0 else { return }
    silentSyncTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(mins * 60), repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        await self.refreshAllAccounts(includeCold: true)
      }
    }
  }

  private func normalizeTags(_ raw: Any?) -> [String] {
    var list: [String] = []
    if let arr = raw as? [String] {
      list = arr
    } else if let str = raw as? String {
      list = str.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
    }
    var out: [String] = []
    var seen: Set<String> = []
    for item in list {
      let clean = String(item.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
      if !clean.isEmpty && !seen.contains(clean.lowercased()) {
        seen.insert(clean.lowercased())
        out.append(clean)
        if out.count >= 6 { break }
      }
    }
    return out
  }

  // MARK: - Account Switching

  func selectAccount(_ accountId: String) async throws -> ManagerSnapshot {
    guard let acc = store.accounts.first(where: { $0.id == accountId }) else { throw AppError("账号不存在") }
    let prevActive = activeAccountId
    if splitSecondaryAccountId == accountId {
      splitSecondaryAccountId = (prevActive != nil && prevActive != accountId) ? prevActive : nil
    }
    activeAccountId = accountId
    store.lastActiveAccountId = accountId
    activeSection = "accounts"
    notice = nil

    if let existing = warmPool[accountId] {
      existing.lastUsedMs = nowMs()
      releaseSameProxyPeers(for: acc)
      layoutWebViews()
      let snap = makeSnapshot()
      emitSnapshot(snap)
      StorePersistence.saveAtomic(store, to: storeUrl)
      Task { @MainActor [weak self] in
        guard let self, !self.isQuitting else { return }
        await self.probeAccountView(accountId, forceQuota: false)
      }
      return snap
    }

    _ = try await ensureAccountView(accountId, foreground: true)
    layoutWebViews()
    let snap = persistAndEmit()
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      guard let self, !self.isQuitting else { return }
      await self.prewarmEligibleColdAccounts()
    }
    return snap
  }

  // MARK: - Shell WebView Origin Guard & Bridge Router

  private func isBundledUiUrl(_ url: URL?) -> Bool {
    guard let url, url.isFileURL,
          let uiDir = Bundle.main.resourceURL?.appendingPathComponent("ui", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath() else {
      return false
    }
    let targetPath = url.standardizedFileURL.resolvingSymlinksInPath().path
    let basePath = uiDir.path.hasSuffix("/") ? uiDir.path : uiDir.path + "/"
    return targetPath.hasPrefix(basePath)
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
    if webView === uiWebView {
      if isBundledUiUrl(navigationAction.request.url) {
        decisionHandler(.allow)
      } else {
        if let u = navigationAction.request.url, isSafeExternalHttpUrl(u) { NSWorkspace.shared.open(u) }
        decisionHandler(.cancel)
      }
      return
    }
    decisionHandler(.allow)
  }

  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
    guard message.webView === uiWebView,
          message.frameInfo.isMainFrame,
          isBundledUiUrl(message.frameInfo.request.url) else {
      return (nil, "拒绝非受信任来源的桥接调用")
    }
    guard let body = message.body as? [String: Any],
          let method = body["method"] as? String else {
      return (nil, "无效的桥接请求")
    }
    let args = (body["args"] as? [Any]) ?? []
    do {
      let result = try await dispatch(method: method, args: args)
      return (result, nil)
    } catch {
      return (nil, error.localizedDescription)
    }
  }

  private func toJsonObj<T: Encodable>(_ value: T) throws -> Any {
    let data = try JSONEncoder().encode(value)
    return try JSONSerialization.jsonObject(with: data)
  }

  private func dispatch(method: String, args: [Any]) async throws -> Any {
    switch method {
    case "getSnapshot":
      return try toJsonObj(makeSnapshot())

    case "setSection":
      let next = (args.first as? String) ?? "accounts"
      activeSection = (next == "settings") ? "settings" : "accounts"
      notice = nil
      layoutWebViews()
      let snap = makeSnapshot()
      emitSnapshot(snap)
      return try toJsonObj(snap)

    case "setModalOpen":
      modalOpen = (args.first as? Bool) ?? false
      layoutWebViews()
      return true

    case "setSidebarCollapsed":
      sidebarCollapsed = (args.first as? Bool) ?? false
      layoutWebViews()
      return true

    case "reportStageLayout":
      if let dict = args.first as? [String: Any] {
        if let expanded = dict["railHoverExpanded"] as? Bool { railHoverExpanded = expanded }
        let rawW = (dict["sidebarWidth"] as? Double) ?? (dict["sidebarWidth"] as? NSNumber)?.doubleValue
        let nextW: CGFloat? = rawW.map { CGFloat(min(max($0, 56.0), 420.0)) }
        let changed: Bool = {
          switch (measuredSidebarWidth, nextW) {
          case (nil, nil): return false
          case let (a?, b?): return abs(a - b) >= 1.0
          default: return true
          }
        }()
        if changed {
          measuredSidebarWidth = nextW
          layoutWebViews(animated: true)
        }
      }
      return true

    case "startWindowDrag":
      let ev = lastWindowMouseDown ?? uiWebView.lastMouseDownEvent ?? NSApp.currentEvent
      if let ev, (NSEvent.pressedMouseButtons & 1) != 0 {
        DispatchQueue.main.async { [weak self] in
          guard let self, (NSEvent.pressedMouseButtons & 1) != 0 else { return }
          self.window.performDrag(with: ev)
        }
      }
      return true

    case "toggleWindowZoom":
      window.performZoom(nil)
      return true

    case "setSplitView":
      let rawId = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let rawRatio = (args.count > 1 ? (args[1] as? NSNumber)?.doubleValue : nil) ?? -1
      if rawRatio > 0 { splitRatio = CGFloat(max(0.28, min(0.72, rawRatio))) }
      if rawId.isEmpty {
        splitSecondaryAccountId = nil
      } else if store.accounts.contains(where: { $0.id == rawId }), rawId != activeAccountId {
        splitSecondaryAccountId = rawId
        _ = try? await ensureAccountView(rawId, foreground: true)
      }
      layoutWebViews()
      return ["secondaryAccountId": splitSecondaryAccountId as Any, "ratio": Double(splitRatio)]

    case "setActiveMuseZoom":
      let delta = (args.first as? NSNumber)?.doubleValue ?? 0
      guard let id = activeAccountId, let entry = warmPool[id] else { return ["zoomPercent": 100] }
      let nextZoom: CGFloat = delta == 0 ? 1.0 : max(0.6, min(1.8, entry.webView.pageZoom + CGFloat(delta)))
      entry.webView.pageZoom = nextZoom
      return ["zoomPercent": Int(round(nextZoom * 100))]

    case "freeBackgroundMemory":
      let freed = reclaimIdleBackgroundViews(forceAll: true)
      return ["freed": freed, "warmCount": warmPool.count]

    case "sendTestNotification":
      guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else {
        return ["ok": false, "error": "仅在 .app 安装包运行时支持 macOS 系统通知"]
      }
      postDesktopNotification(
        title: "Muse Switcher Lite 测试通知",
        body: "系统桌面通知已正常工作，后台任务完成或等待授权时会在这里提醒你。",
        accountId: activeAccountId ?? "test",
        force: true
      )
      return ["ok": true]

    // MARK: Account CRUD & Controls

    case "createAccount":
      let p = (args.first as? [String: Any]) ?? [:]
      let proxy = try normalizeAccountProxy(p["proxyUrl"] as? String)
      let tz = ((p["timezone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let cookieText = ((p["cookieText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let cookies = cookieText.isEmpty ? [] : try parseCookieInput(cookieText)
      let emailHint = cookies.isEmpty ? nil : extractEmailHintFromCookies(cookies)
      let id = UUID().uuidString.lowercased()
      let rawAlias = ((p["alias"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let autoAlias = rawAlias.isEmpty
      let alias = !rawAlias.isEmpty ? rawAlias : (emailHint ?? (cookies.isEmpty ? "待登录账号 \(store.accounts.count + 1)" : "Muse 账号 \(store.accounts.count + 1)"))
      let exp = cookies.isEmpty ? CookieExpirySummary(expiresAtMs: nil, sessionOnly: false) : summarizeCookieExpiry(cookies)
      let rec = MuseAccountRecord(
        id: id, alias: alias, email: emailHint, displayName: nil,
        note: String(((p["note"] as? String) ?? "").prefix(120)),
        createdAtMs: nowMs(), autoAlias: autoAlias, proxyUrl: proxy,
        timezone: tz.isEmpty ? nil : tz, avatarUrl: nil, quotaText: nil, quotaPercent: nil, quotaDetail: nil,
        authState: cookies.isEmpty ? "unknown" : "authenticated",
        cookieExpiresAtMs: exp.expiresAtMs, cookieSessionOnly: exp.sessionOnly, lastSyncedAtMs: nil,
        pinned: (p["pinned"] as? Bool) ?? false, tags: normalizeTags(p["tags"])
      )
      store.accounts.append(rec)
      activeAccountId = id
      store.lastActiveAccountId = id
      activeSection = "accounts"
      notice = cookies.isEmpty ? "已创建「\(alias)」，请在右侧完成登录" : "已创建「\(alias)」并导入 \(cookies.count) 条 Cookie"
      let snap = persistAndEmit()
      _ = try await ensureAccountView(id, foreground: true, initialCookies: cookies.isEmpty ? nil : cookies, clearBeforeImport: false)
      if !cookies.isEmpty && emailHint == nil {
        scheduleSilentMetaEmailProbe(accountId: id, cookies: cookies)
      }
      layoutWebViews()
      return try toJsonObj(snap)

    case "selectAccount":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      return try toJsonObj(try await selectAccount(id))

    case "updateAccount":
      let p = (args.first as? [String: Any]) ?? [:]
      guard let id = p["accountId"] as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      var needsRecreate = false
      if let a = (p["alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
        let nextAlias = String(a.prefix(48))
        if nextAlias != store.accounts[idx].alias && !nextAlias.hasPrefix("待登录账号") {
          store.accounts[idx].alias = nextAlias
          store.accounts[idx].autoAlias = false
        }
      }
      if let n = p["note"] as? String { store.accounts[idx].note = String(n.prefix(120)) }
      if p.keys.contains("email") {
        let rawEmail = ((p["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rawEmail.isEmpty {
          store.accounts[idx].email = nil
          store.accounts[idx].emailLocked = false
          metaEmailProbedAtMs.removeValue(forKey: id)
        } else if rawEmail != store.accounts[idx].email {
          store.accounts[idx].email = String(rawEmail.prefix(120))
          store.accounts[idx].emailLocked = true
        }
      }
      if p.keys.contains("tags") { store.accounts[idx].tags = normalizeTags(p["tags"]) }
      if let pin = p["pinned"] as? Bool { store.accounts[idx].pinned = pin }
      if p.keys.contains("proxyUrl") {
        let np = try normalizeAccountProxy(p["proxyUrl"] as? String)
        if store.accounts[idx].proxyUrl != np { store.accounts[idx].proxyUrl = np; needsRecreate = true }
      }
      if p.keys.contains("timezone") {
        let ntz = ((p["timezone"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTz = ntz.isEmpty ? nil : ntz
        if store.accounts[idx].timezone != cleanTz { store.accounts[idx].timezone = cleanTz; needsRecreate = true }
      }
      var importedCookies: [CookieSpec]? = nil
      if let ck = (p["cookieText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ck.isEmpty {
        let parsed = try parseCookieInput(ck)
        importedCookies = parsed
        let eh = extractEmailHintFromCookies(parsed)
        store.accounts[idx].email = eh
        store.accounts[idx].displayName = nil
        store.accounts[idx].avatarUrl = nil
        store.accounts[idx].quotaText = nil
        store.accounts[idx].quotaPercent = nil
        store.accounts[idx].quotaDetail = nil
        if store.accounts[idx].autoAlias || store.accounts[idx].alias.hasPrefix("待登录账号") {
          let fallback = store.accounts[idx].alias.replacingOccurrences(of: "待登录账号", with: "Muse 账号")
          store.accounts[idx].alias = eh ?? fallback
          store.accounts[idx].autoAlias = true
        }
        let exp = summarizeCookieExpiry(parsed)
        store.accounts[idx].cookieExpiresAtMs = exp.expiresAtMs
        store.accounts[idx].cookieSessionOnly = exp.sessionOnly
        store.accounts[idx].authState = "authenticated"
        accountErrors.removeValue(forKey: id)
        notice = "已清空旧会话并为「\(store.accounts[idx].alias)」导入 \(parsed.count) 条 Cookie"
        needsRecreate = true
      }
      if let importedCookies {
        metaEmailProbedAtMs.removeValue(forKey: id)
        _ = try await ensureAccountView(id, foreground: activeAccountId == id, initialCookies: importedCookies, clearBeforeImport: true)
        if store.accounts[idx].email == nil { scheduleSilentMetaEmailProbe(accountId: id, cookies: importedCookies) }
      } else if needsRecreate, let old = warmPool.removeValue(forKey: id) {
        old.webView.removeFromSuperview()
        if activeAccountId == id || splitSecondaryAccountId == id {
          _ = try await ensureAccountView(id, foreground: true)
        }
      }
      return try toJsonObj(persistAndEmit())

    case "deleteAccount":
      guard let id = args.first as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      let removed = store.accounts.remove(at: idx)
      removeWarmEntry(id)
      accountBotStates.removeValue(forKey: id)
      accountAutoApproveCounts.removeValue(forKey: id)
      accountAutoCredCounts.removeValue(forKey: id)
      accountErrors.removeValue(forKey: id)
      let uuid = deterministicDataStoreUUID(for: id)
      try? await WKWebsiteDataStore.remove(forIdentifier: uuid)
      if splitSecondaryAccountId == id { splitSecondaryAccountId = nil }
      if activeAccountId == id {
        activeAccountId = store.accounts.first?.id
        store.lastActiveAccountId = activeAccountId
        if let nextId = activeAccountId { _ = try? await ensureAccountView(nextId, foreground: true) }
      }
      notice = "已删除账号「\(removed.alias)」"
      layoutWebViews()
      return try toJsonObj(persistAndEmit())

    case "clearAccountSession":
      guard let id = args.first as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      let uuid = deterministicDataStoreUUID(for: id)
      let ds = warmPool[id]?.dataStore ?? WKWebsiteDataStore(forIdentifier: uuid)
      await ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
      accountAutoApproveCounts.removeValue(forKey: id)
      accountAutoCredCounts.removeValue(forKey: id)
      store.accounts[idx].authState = "logged_out"
      store.accounts[idx].email = nil
      store.accounts[idx].emailLocked = false
      store.accounts[idx].displayName = nil
      store.accounts[idx].avatarUrl = nil
      store.accounts[idx].quotaText = nil
      store.accounts[idx].quotaPercent = nil
      store.accounts[idx].quotaDetail = nil
      store.accounts[idx].cookieExpiresAtMs = nil
      store.accounts[idx].cookieSessionOnly = false
      accountErrors.removeValue(forKey: id)
      warmPool[id]?.webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
      notice = "已清理「\(store.accounts[idx].alias)」会话数据，请重新登录"
      return try toJsonObj(persistAndEmit())

    case "reorderAccounts":
      let orderedIds = (args.first as? [String]) ?? []
      guard !orderedIds.isEmpty else { return try toJsonObj(makeSnapshot()) }
      var byId: [String: MuseAccountRecord] = [:]
      for acc in store.accounts { byId[acc.id] = acc }
      var next: [MuseAccountRecord] = []
      var seen: Set<String> = []
      for id in orderedIds {
        if let acc = byId[id], !seen.contains(id) { next.append(acc); seen.insert(id) }
      }
      for acc in store.accounts where !seen.contains(acc.id) { next.append(acc) }
      store.accounts = next
      return try toJsonObj(persistAndEmit())

    case "refreshAccountQuota":
      guard store.settings.enableQuotaProbe else {
        notice = "单号额度探测已关闭，可在「设置」中开启"
        return try toJsonObj(makeSnapshot())
      }
      if let id = args.first as? String, !id.isEmpty {
        syncingAccountIds.insert(id)
        emitSnapshot()
        _ = try await ensureAccountView(id, foreground: id == activeAccountId)
        await probeAccountView(id, forceQuota: true)
        syncingAccountIds.remove(id)
        notice = "已同步当前账号额度、头像与状态"
        return try toJsonObj(persistAndEmit())
      } else {
        notice = "正在逐个同步所有账号的额度与状态…"
        let snap = makeSnapshot()
        emitSnapshot(snap)
        Task { @MainActor [weak self] in
          guard let self else { return }
          await self.refreshAllAccounts(includeCold: true)
          self.notice = "已完成全部 \(self.store.accounts.count) 个账号的额度与状态同步"
          self.persistAndEmit()
        }
        return try toJsonObj(snap)
      }

    case "copyAccountCookies":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      let fmt = (args.count > 1 ? args[1] as? String : nil) ?? "netscape"
      let cookies = await readCookies(fromAccountId: id)
      guard !cookies.isEmpty else { throw AppError("该账号隔离容器内暂无 Muse/Meta Cookie") }
      let text: String
      if fmt == "json" {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        text = String(data: try enc.encode(cookies), encoding: .utf8) ?? "[]"
      } else if fmt == "header" {
        text = formatCookiesAsHeader(cookies)
      } else {
        text = formatCookiesAsNetscape(cookies)
      }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      notice = "已复制 \(cookies.count) 条 Cookie（\(fmt.uppercased())）"
      emitSnapshot()
      return ["count": cookies.count, "format": fmt]

    case "testProxy":
      return try toJsonObj(try await testAccountProxy(args.first as? String))

    case "togglePinAccount":
      guard let id = args.first as? String,
            let idx = store.accounts.firstIndex(where: { $0.id == id }) else { throw AppError("账号不存在") }
      store.accounts[idx].pinned.toggle()
      notice = store.accounts[idx].pinned ? "已置顶账号「\(store.accounts[idx].alias)」" : "已取消置顶「\(store.accounts[idx].alias)」"
      return try toJsonObj(persistAndEmit())

    case "reloadActiveMuse":
      if let id = activeAccountId { warmPool[id]?.webView.reloadFromOrigin() }
      return true

    case "navigateActiveMuse":
      let action = (args.first as? String) ?? "home"
      guard let id = activeAccountId, let wv = warmPool[id]?.webView else { return false }
      if action == "back" { if wv.canGoBack { wv.goBack() } }
      else if action == "forward" { if wv.canGoForward { wv.goForward() } }
      else { wv.load(URLRequest(url: URL(string: "https://muse.ai/")!)) }
      return true

    case "copyActiveMuseUrl":
      guard let id = activeAccountId, let wv = warmPool[id]?.webView else { throw AppError("请先选中一个 Muse 账号") }
      let url = wv.url?.absoluteString ?? "https://muse.ai/"
      if (args.first as? Bool) ?? true {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        notice = "已复制当前页面链接"
        emitSnapshot()
      }
      return ["url": url]

    case "openMetaAccountCenter":
      guard let id = args.first as? String else { throw AppError("缺少账号 ID") }
      if let idx = store.accounts.firstIndex(where: { $0.id == id }) { store.accounts[idx].emailLocked = false }
      activeAccountId = id
      activeSection = "accounts"
      let entry = try await ensureAccountView(id, foreground: true)
      entry.webView.load(URLRequest(url: URL(string: "https://accountscenter.meta.com/")!))
      layoutWebViews()
      notice = "已打开 Meta 账户中心（将自动同步真实登录邮箱）"
      return try toJsonObj(persistAndEmit())

    case "openExternalUrl":
      if let s = args.first as? String, let u = URL(string: s), isSafeExternalHttpUrl(u) {
        NSWorkspace.shared.open(u)
      }
      return true

    case "revealDownload":
      let p = ((args.first as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !p.isEmpty && FileManager.default.fileExists(atPath: p) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
      } else {
        NSWorkspace.shared.open(effectiveDownloadsDir())
      }
      return true

    case "openDataDir":
      NSWorkspace.shared.open(userDataDir)
      return true

    case "pickDownloadDir":
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = true
      panel.directoryURL = effectiveDownloadsDir()
      panel.prompt = "选择下载目录"
      if panel.runModal() == .OK, let dir = panel.url { return dir.path }
      return NSNull()

    case "cancelDownload":
      guard let id = args.first as? String else { return try toJsonObj(makeSnapshot()) }
      if let idx = downloadItems.firstIndex(where: { $0.id == id }) {
        downloadItems[idx].status = "canceled"
        downloadItems[idx].updatedAtMs = nowMs()
      }
      if let dl = liveDownloads.removeValue(forKey: id) { _ = await dl.cancel() }
      if liveDownloads.isEmpty { downloadProgressTimer?.invalidate(); downloadProgressTimer = nil }
      return try toJsonObj(makeSnapshot())

    case "clearFinishedDownloads":
      downloadItems.removeAll { $0.status != "downloading" }
      return try toJsonObj(makeSnapshot())

    // MARK: Settings

    case "updateSettings":
      let p = (args.first as? [String: Any]) ?? [:]
      var quotaToggleChanged = false
      if let t = p["theme"] as? String { store.settings.theme = t }
      if let m = p["minimizeToTray"] as? Bool { store.settings.minimizeToTray = m }
      if let eq = p["enableQuotaProbe"] as? Bool, store.settings.enableQuotaProbe != eq {
        store.settings.enableQuotaProbe = eq
        quotaToggleChanged = true
      }
      if let a = p["autoApprove"] as? Bool { store.settings.autoApprove = a }
      if let pa = p["autoApprovePreferAlways"] as? Bool { store.settings.autoApprovePreferAlways = pa }
      if let aa = p["autoApproveAllPermissions"] as? Bool { store.settings.autoApproveAllPermissions = aa }
      if let cd = (p["autoApproveCooldownMs"] as? NSNumber)?.intValue {
        store.settings.autoApproveCooldownMs = max(1200, min(60_000, cd))
      }
      if let ed = p["autoApproveExtraDanger"] as? String {
        store.settings.autoApproveExtraDanger = String(ed.prefix(500))
      }
      if let afc = p["autoFillCreds"] as? Bool { store.settings.autoFillCreds = afc }
      if let afu = p["autoFillCredsUsername"] as? String {
        store.settings.autoFillCredsUsername = String(afu.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
      }
      if let afp = p["autoFillCredsPassword"] as? String {
        store.settings.autoFillCredsPassword = String(afp.prefix(300))
      }
      if let afs = p["autoFillCredsSaveToStore"] as? Bool { store.settings.autoFillCredsSaveToStore = afs }
      if let afa = p["autoFillCredsAutoSubmit"] as? Bool { store.settings.autoFillCredsAutoSubmit = afa }
      if let afsi = p["autoFillCredsSilent"] as? Bool { store.settings.autoFillCredsSilent = afsi }
      if let rawRules = p["autoFillCredsRules"] as? [[String: Any]] {
        var parsedRules: [CredentialFillRule] = []
        for item in rawRules.prefix(40) {
          let dom = String(((item["domainPattern"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
          let usr = String(((item["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
          let pwd = String(((item["password"] as? String) ?? "").prefix(300))
          guard !dom.isEmpty && !pwd.isEmpty else { continue }
          let ridRaw = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          let rid = ridRaw.isEmpty ? UUID().uuidString.lowercased() : String(ridRaw.prefix(64))
          parsedRules.append(CredentialFillRule(id: rid, domainPattern: dom, username: usr, password: pwd))
        }
        store.settings.autoFillCredsRules = parsedRules
      }

      var warmLimitChanged = false
      if let lim = (p["sameProxyWarmLimit"] as? NSNumber)?.intValue {
        let clamped = max(1, min(MAX_WARM_VIEWS, lim))
        if store.settings.sameProxyWarmLimit != clamped {
          store.settings.sameProxyWarmLimit = clamped
          store.settings.isolateSameProxyKeepAlive = (clamped <= 1)
          warmLimitChanged = true
        }
      } else if let iso = p["isolateSameProxyKeepAlive"] as? Bool, store.settings.isolateSameProxyKeepAlive != iso {
        store.settings.isolateSameProxyKeepAlive = iso
        store.settings.sameProxyWarmLimit = iso ? 1 : max(2, store.settings.sameProxyWarmLimit)
        warmLimitChanged = true
      }
      if warmLimitChanged {
        for acc in store.accounts where warmPool[acc.id] != nil {
          releaseSameProxyPeers(for: acc, reservingNewSlot: false)
        }
        if effectiveSameProxyWarmLimit() > 1 {
          Task { @MainActor [weak self] in
            guard let self, !self.isQuitting else { return }
            await self.prewarmEligibleColdAccounts()
          }
        }
      }

      if let pcam = p["proxyConflictAlertMode"] as? String, ["soft", "strict", "off"].contains(pcam) {
        store.settings.proxyConflictAlertMode = pcam
      }
      if let pbg = p["pauseBackgroundConnections"] as? Bool {
        store.settings.pauseBackgroundConnections = pbg
        for (_, entry) in warmPool {
          if !pbg { setBackgroundSuspended(entry, false) }
          else if !entry.isForeground && entry.ready { scheduleBackgroundHibernate(for: entry, delaySeconds: 0.5) }
        }
      }
      if let dn = p["desktopNotifications"] as? Bool { store.settings.desktopNotifications = dn }
      if let iv = (p["silentSyncIntervalMins"] as? NSNumber)?.intValue {
        store.settings.silentSyncIntervalMins = max(0, min(120, iv))
      }
      if let dl = p["downloadDir"] as? String {
        store.settings.downloadDir = try validateDownloadDir(dl)
      }

      restartSilentSyncTimer()
      if quotaToggleChanged {
        notice = store.settings.enableQuotaProbe
          ? "已开启单号额度探测，正在重载已打开页面…"
          : "已关闭单号额度探测（零侵入纯切号模式），正在重载已打开页面…"
        StorePersistence.saveAtomic(store, to: storeUrl)
        await rebuildWarmViewsForQuotaToggle()
        return try toJsonObj(makeSnapshot())
      } else {
        await syncRuntimeConfigToAllViews()
        return try toJsonObj(persistAndEmit())
      }

    // MARK: Local Encrypted Backup (.musebackup)

    case "exportEncryptedBackup":
      let pass = (args.first as? String) ?? ""
      let payload = await buildBackupPayload()
      let env = try encryptBackupPayload(payload, passphrase: pass)
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "muse-switcher-backup.musebackup"
      if panel.runModal() == .OK, let url = panel.url {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        try enc.encode(env).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        notice = "已加密导出 \(env.summary.accountCount) 个账号"
        emitSnapshot()
        return ["savedPath": url.path, "accountCount": env.summary.accountCount, "cookieAccountCount": env.summary.cookieAccountCount]
      }
      return ["savedPath": NSNull(), "accountCount": env.summary.accountCount, "cookieAccountCount": env.summary.cookieAccountCount]

    case "importEncryptedBackup":
      let pass = (args.first as? String) ?? ""
      let panel = NSOpenPanel()
      if panel.runModal() == .OK, let url = panel.url {
        let raw = try Data(contentsOf: url)
        let payload = try decryptBackupEnvelope(raw, passphrase: pass)
        let summary = await mergeBackupPayload(payload)
        notice = "导入完成：新增 \(summary.addedAccounts) 个账号、更新 \(summary.updatedAccounts) 个账号（含 \(summary.importedCookieAccounts) 个会话）"
        let snap = persistAndEmit()
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 1_000_000_000)
          await self?.prewarmEligibleColdAccounts()
        }
        return ["snapshot": try toJsonObj(snap), "summary": try toJsonObj(summary)]
      }
      return ["snapshot": try toJsonObj(makeSnapshot()), "summary": NSNull()]

    default:
      throw AppError("未知方法: \(method)")
    }
  }

  private func buildBackupPayload() async -> BackupPayload {
    var ckMap: [String: [CookieSpec]] = [:]
    for acc in store.accounts { ckMap[acc.id] = await readCookies(fromAccountId: acc.id) }
    return BackupPayload(version: 1, exportedAtMs: nowMs(), accounts: store.accounts, accountCookies: ckMap)
  }

  private func mergeBackupPayload(_ payload: BackupPayload) async -> SyncImportSummary {
    var s = SyncImportSummary(addedAccounts: 0, updatedAccounts: 0, importedCookieAccounts: 0)
    for acc in payload.accounts {
      if let idx = store.accounts.firstIndex(where: { $0.id == acc.id }) {
        store.accounts[idx].email = acc.email ?? store.accounts[idx].email
        store.accounts[idx].proxyUrl = acc.proxyUrl ?? store.accounts[idx].proxyUrl
        store.accounts[idx].timezone = acc.timezone ?? store.accounts[idx].timezone
        s.updatedAccounts += 1
      } else {
        store.accounts.append(acc)
        s.addedAccounts += 1
      }
      if let cookies = payload.accountCookies[acc.id], !cookies.isEmpty {
        let n = await writeCookies(cookies, toAccountId: acc.id)
        if n > 0 { s.importedCookieAccounts += 1 }
      }
    }
    if activeAccountId == nil { activeAccountId = store.accounts.first?.id }
    await syncRuntimeConfigToAllViews()
    return s
  }
}
