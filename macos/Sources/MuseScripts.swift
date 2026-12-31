import Foundation

enum MuseScripts {
  static func jsonString<T: Encodable>(_ value: T) -> String {
    let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
    return String(data: data, encoding: .utf8) ?? "{}"
  }

  static func timezoneOverrideJs(_ tz: String) -> String {
    let tzJson = jsonString(tz)
    return """
    (() => {
      try {
        const tz = \(tzJson);
        if (!tz) return;
        const OrigDTF = Intl.DateTimeFormat;
        const PatchedDTF = function(locales, options) {
          const nextOpts = Object.assign({}, options || {});
          if (!nextOpts.timeZone) nextOpts.timeZone = tz;
          return new OrigDTF(locales, nextOpts);
        };
        PatchedDTF.prototype = OrigDTF.prototype;
        PatchedDTF.supportedLocalesOf = OrigDTF.supportedLocalesOf;
        Intl.DateTimeFormat = PatchedDTF;
      } catch (_) {}
    })();
    """
  }

  /// Safe background quiet mode: ONLY suppresses pure third-party analytics/telemetry beacons while hidden.
  static let backgroundSuspendInitJs: String = #"""
  (() => {
    try {
      if (window.__museBgSuspendInstalled) return;
      window.__museBgSuspendInstalled = true;
      window.__museBgSuspended = false;

      const BG_NOISE_FETCH_RE = /google-analytics|googletagmanager|\/cdn-cgi\/rum|\/otlp\/|\/pixel\//i;

      if (typeof window.fetch === 'function') {
        const prevFetch = window.fetch.bind(window);
        window.fetch = function(input, init) {
          try {
            if (window.__museBgSuspended) {
              const url = typeof input === 'string' ? input : (input && input.url ? String(input.url) : '');
              if (url && BG_NOISE_FETCH_RE.test(url)) {
                return Promise.resolve(new Response('{}', { status: 200, headers: { 'Content-Type': 'application/json' } }));
              }
            }
          } catch (_) {}
          return prevFetch(input, init);
        };
      }

      window.__museSetBgSuspended = (suspend) => {
        const next = Boolean(suspend);
        if (next === window.__museBgSuspended) return;
        window.__museBgSuspended = next;
      };
    } catch (_) {}
  })();
  """#

  /// Core runtime script injected at document_start on muse.ai.
  /// - When `enableQuotaProbe == false`: installs ZERO Turbopack / fetch / WebSocket hooks (pure non-invasive mode),
  ///   keeping only login-form email capture and the Auto-Approve v2.3 watcher.
  /// - When `enableQuotaProbe == true`: additionally enables single-account quota & identity detection hooks.
  static func runtimeInitJs(enableQuotaProbe: Bool) -> String {
    let quotaFlag = enableQuotaProbe ? "true" : "false"
    return """
    (() => {
      try {
        if (location.protocol !== 'https:') return;
        if (window !== window.top) return;
        if (window.__museRuntimeInstalled) return;
        window.__museRuntimeInstalled = true;
        window.__museQuotaProbeEnabled = \(quotaFlag);

        const initHost = (location.hostname || '').toLowerCase();
        const isMuseHost = initHost === 'muse.ai' || initHost.endsWith('.muse.ai');
        const origFetch = window.fetch;
        const authCheck = window.__museAuthCheck || { status: 'unknown', reason: '', checkedAt: 0, inflight: false, failCount: 0 };
        window.__museAuthCheck = authCheck;

        const BAD_EMAIL_RE = /^(?:support|privacy|help|legal|press|noreply|no-reply|info|security|contact|abuse|feedback|sales|terms|hello|team|admin|postmaster|notifications)@/i;
        const EMAIL_RE = /^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}$/;
        const PROVIDER_EMAIL_RE = /@(?:[a-z0-9-]+\\.)?(?:muse\\.ai|meta\\.com|facebook\\.com)$/i;
        const BAD_NAME_RE = /^(?:Meta|Muse|Button|Settings|Profile|Account|User|Avatar|Loading|Unknown|Hatch|Home|Chat|New Chat|Log in|Sign up|待登录账号|已登录账号|通用|设置)$/i;
        const isGoodEmail = (s) => typeof s === 'string' && EMAIL_RE.test(s.trim().toLowerCase()) && !BAD_EMAIL_RE.test(s.trim().toLowerCase()) && !s.toLowerCase().endsWith('@example.com') && !s.toLowerCase().endsWith('@sentry.io');

        // Track email typed into login form (pure passive listener)
        document.addEventListener('input', (ev) => {
          try {
            const el = ev.target;
            if (!el || el.tagName !== 'INPUT') return;
            const t = (el.type || '').toLowerCase();
            const n = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '')).toLowerCase();
            if (t === 'email' || /email|邮箱|mail/.test(n)) {
              const v = (el.value || '').trim();
              if (isGoodEmail(v)) window.__museTypedEmail = v.toLowerCase();
            }
          } catch (_) {}
        }, true);

        // Optional quota & identity network/Turbopack hooks (only installed when enabled in Settings)
        if (isMuseHost && window.__museQuotaProbeEnabled === true) {
          const markAuthInvalid = (reason) => {
            authCheck.failCount = (authCheck.failCount || 0) + 1;
            authCheck.reason = String(reason || 'unauthorized');
            authCheck.checkedAt = Date.now();
            if (authCheck.failCount >= 2) {
              authCheck.status = 'invalid';
              window.__museQuota = null; window.__museQuotaDetail = null;
              try {
                localStorage.removeItem('__muse_cached_quota__');
                localStorage.removeItem('__muse_cached_quota_detail_v2__');
              } catch (_) {}
            }
          };
          const markAuthOk = () => { authCheck.failCount = 0; authCheck.status = 'ok'; authCheck.reason = ''; authCheck.checkedAt = Date.now(); };

          const recordApiEmail = (raw) => {
            if (!isGoodEmail(raw)) return;
            const clean = raw.trim().toLowerCase();
            if (!window.__museApiEmail || (PROVIDER_EMAIL_RE.test(window.__museApiEmail) && !PROVIDER_EMAIL_RE.test(clean))) window.__museApiEmail = clean;
          };
          const recordApiName = (raw) => {
            if (typeof raw !== 'string') return;
            const clean = raw.replace(/\\s+/g, ' ').trim();
            if (clean.length < 2 || clean.length > 60 || /^https?:\\/\\//i.test(clean) || /^\\d+$/.test(clean) || BAD_NAME_RE.test(clean)) return;
            if (!window.__museApiName) window.__museApiName = clean;
          };

          const setQuota = (text, pct) => {
            if (!text) return;
            const cleanPct = typeof pct === 'number' && Number.isFinite(pct) ? Math.max(0, Math.min(100, Math.round(pct))) : null;
            const obj = { text: String(text).slice(0, 48), pct: cleanPct };
            window.__museQuota = obj;
            try { localStorage.setItem('__muse_cached_quota__', JSON.stringify(obj)); } catch (_) {}
          };
          const saveDetail = (detail, isAuthoritative) => {
            if (!detail || !detail.planLabel) return;
            if (!isAuthoritative && window.__museQuotaDetail && window.__museQuotaAuthAt && (Date.now() - window.__museQuotaAuthAt) < 600000) {
              const curPct = window.__museQuotaDetail.planUsedPercent;
              const nextPct = detail.planUsedPercent;
              if (typeof curPct === 'number' && (typeof nextPct !== 'number' || nextPct < curPct)) return;
            }
            if (isAuthoritative) window.__museQuotaAuthAt = Date.now();
            window.__museQuotaDetail = detail;
            try { localStorage.setItem('__muse_cached_quota_detail_v2__', JSON.stringify(detail)); } catch (_) {}
            const rem = typeof detail.planUsedPercent === 'number' ? Math.max(0, Math.min(100, 100 - detail.planUsedPercent)) : null;
            setQuota(detail.planValue || detail.planLabel, rem);
          };

          const mapMuseSub = (node, strict) => {
            if (!node || typeof node !== 'object') return null;
            const s = (node.subscription && typeof node.subscription === 'object' && node.subscription.usage) ? node.subscription : node;
            const u = s.usage;
            if (!u || typeof u !== 'object') return null;
            if (!('state' in u) && !('percentUsed' in u) && !('percent_used' in u) && !('quotaStatus' in u) && !('quota_status' in u)) return null;
            if (strict) {
              const hasSubMarker = Boolean(
                s.subscriptionType || s.subscription_type ||
                s.usageRowLabel || s.usage_row_label ||
                s.usageRowValueLabel || s.usage_row_value_label ||
                s.statusSubtitle || s.topupRowLabel || s.topupRowValueLabel ||
                (s.tier && typeof s.tier === 'object') ||
                u.quotaStatus || u.quota_status || u.resetsAt || u.resets_at
              );
              if (!hasSubMarker) return null;
            }
            const subType = s.subscriptionType || s.subscription_type || '';
            const tierName = (s.tier && typeof s.tier.name === 'string' && s.tier.name.trim()) || '';
            const planLabel = (typeof s.usageRowLabel === 'string' && s.usageRowLabel.trim()) || (typeof s.usage_row_label === 'string' && s.usage_row_label.trim()) || tierName || (subType === 'PAID' ? '订阅版' : subType === 'FREE' ? '免费版' : '基础额度');
            const rawPct = typeof u.percentUsed === 'number' ? u.percentUsed : u.percent_used;
            const qStatus = u.quotaStatus || u.quota_status || '';
            let planUsedPercent = null;
            if (u.state !== 'UNLIMITED' && typeof rawPct === 'number' && Number.isFinite(rawPct)) planUsedPercent = Math.max(0, Math.min(100, Math.round(rawPct)));
            else if (qStatus === 'DEPLETED') planUsedPercent = 100;
            const rawVal = (typeof s.usageRowValueLabel === 'string' && s.usageRowValueLabel.trim()) || (typeof s.usage_row_value_label === 'string' && s.usage_row_value_label.trim()) || '';
            const planValue = rawVal || (u.state === 'UNLIMITED' ? '无限额度' : planUsedPercent !== null ? ('已使用 ' + planUsedPercent + '%') : qStatus === 'DEPLETED' ? '已用尽' : qStatus === 'LOW' ? '额度偏低' : '额度充足');
            let planSubtext = (typeof s.statusSubtitle === 'string' && s.statusSubtitle.trim()) || (typeof s.usageRowFooter === 'string' && s.usageRowFooter.trim()) || null;
            if (!planSubtext) {
              const rawReset = u.resetsAt ?? u.resets_at;
              if (typeof rawReset === 'number' && rawReset > 1000000000) {
                const d = new Date(rawReset > 100000000000 ? rawReset : rawReset * 1000);
                if (!Number.isNaN(d.getTime())) planSubtext = '将在 ' + (d.getMonth() + 1) + '月' + d.getDate() + '日重置';
              }
            }
            const topupVal = (typeof s.topupRowValueLabel === 'string' && s.topupRowValueLabel.trim()) || '';
            const topupBal = typeof s.topupBalance === 'number' ? s.topupBalance : s.topup_balance;
            const topupTot = typeof s.topupTotal === 'number' ? s.topupTotal : s.topup_total;
            let extraLabel = null, extraValue = null, extraSubtext = null, extraUsedPercent = null;
            if (topupVal || (typeof topupTot === 'number' && topupTot > 0)) {
              extraLabel = (typeof s.topupRowLabel === 'string' && s.topupRowLabel.trim()) || '额外的使用额度';
              if (typeof topupTot === 'number' && topupTot > 0 && typeof topupBal === 'number') extraUsedPercent = Math.max(0, Math.min(100, Math.round(((topupTot - topupBal) / topupTot) * 100)));
              else if (topupVal) {
                const mp = topupVal.match(/(\\d{1,3})\\s*%/);
                if (mp) extraUsedPercent = Math.max(0, Math.min(100, parseInt(mp[1], 10)));
              }
              extraValue = topupVal || (extraUsedPercent !== null ? ('已使用 ' + extraUsedPercent + '%') : null);
              extraSubtext = '从不过期';
            }
            return { planLabel, planValue, planSubtext, planUsedPercent, extraLabel, extraValue, extraSubtext, extraUsedPercent };
          };

          const SKIP_INSPECT_KEYS = new Set([
            'messages', 'message', 'conversation', 'conversations', 'turns', 'history', 'content', 'contents',
            'prompt', 'prompts', 'choices', 'parts', 'examples', 'samples', 'suggestions', 'tool_calls', 'toolCalls', 'delta', 'deltas',
            'integrations', 'integration', 'connectors', 'connector', 'connected_accounts', 'connectedAccounts',
            'linked_accounts', 'linkedAccounts', 'third_party_accounts', 'thirdPartyAccounts',
            'oauth_accounts', 'oauthAccounts', 'external_accounts', 'externalAccounts',
            'mailboxes', 'mailbox', 'mail_accounts', 'mailAccounts', 'gmail', 'smtp', 'imap',
            'connections', 'connection', 'apps', 'tools', 'plugins', 'mcp', 'mcp_servers', 'mcpServers',
            'channels', 'channel', 'webhooks', 'recipients', 'senders', 'emails', 'from', 'to', 'cc', 'bcc'
          ]);
          const INTEGRATION_VAL_RE = /gmail|outlook|imap|smtp|oauth|connector|integration|mcp|calendar|drive|slack|notion|github|discord|telegram|whatsapp|mailbox|mail_account|email_tool/i;
          const isIntegrationObj = (node) => {
            if ('provider' in node || 'provider_id' in node || 'providerId' in node || 'connector_id' in node || 'connectorId' in node ||
                'integration_id' in node || 'integrationId' in node || 'oauth_provider' in node || 'oauthProvider' in node ||
                'scopes' in node || 'smtp_host' in node || 'imap_host' in node || 'mailbox_id' in node || 'mailboxId' in node ||
                'mcp_server' in node || 'mcpServer' in node || 'connection_id' in node || 'connectionId' in node) return true;
            for (const k of ['type', 'kind', 'service', 'app', 'source', 'tool', 'tool_name', 'toolName', 'connector', 'integration']) {
              if (typeof node[k] === 'string' && INTEGRATION_VAL_RE.test(node[k])) return true;
            }
            return false;
          };
          const EXPLICIT_EMAIL_KEYS = [
            'user_email', 'userEmail', 'primary_email', 'primaryEmail',
            'billing_email', 'billingEmail', 'customer_email', 'customerEmail',
            'login_email', 'loginEmail', 'account_email', 'accountEmail',
            'verified_email', 'verifiedEmail'
          ];
          const inspectNode = (node, depth, skipSub) => {
            if (!node || typeof node !== 'object' || depth > 10) return;
            if (Array.isArray(node)) { for (let i = 0; i < node.length && i < 30; i++) inspectNode(node[i], depth + 1, skipSub); return; }
            const integrationNode = isIntegrationObj(node);
            const looksLikeUserObj = !integrationNode && (
              'user_id' in node || 'userId' in node || 'viewer_id' in node || 'viewerId' in node ||
              'subscription' in node || 'subscriptionType' in node || 'subscription_type' in node ||
              'is_authenticated' in node || 'authenticated' in node
            );
            if (!integrationNode) {
              for (const ek of EXPLICIT_EMAIL_KEYS) {
                if (typeof node[ek] === 'string' && node[ek].includes('@')) recordApiEmail(node[ek]);
              }
              if (looksLikeUserObj && typeof node.email === 'string' && node.email.includes('@')) recordApiEmail(node.email);
            }
            if (looksLikeUserObj) {
              for (const nk of ['display_name', 'displayName', 'full_name', 'fullName', 'username', 'user_name', 'userName', 'preferred_username']) {
                if (typeof node[nk] === 'string') recordApiName(node[nk]);
              }
              if (typeof node.avatar_url === 'string' && node.avatar_url.startsWith('http')) window.__museApiAvatar = node.avatar_url;
              if (typeof node.picture === 'string' && node.picture.startsWith('http')) window.__museApiAvatar = node.picture;
            }
            let nextSkip = Boolean(skipSub);
            if (!nextSkip) { const mapped = mapMuseSub(node, true); if (mapped) { saveDetail(mapped, false); nextSkip = true; } }
            const remCredits = node.remaining_credits ?? node.credits_remaining ?? node.credit_balance ?? node.quota_remaining;
            if (typeof remCredits === 'number' && Number.isFinite(remCredits)) {
              const total = node.total_credits ?? node.monthly_limit ?? node.quota_limit;
              if (typeof total === 'number' && total > 0) {
                setQuota('剩余 ' + remCredits + '/' + total, Math.max(0, Math.min(100, Math.round((remCredits / total) * 100))));
              } else {
                setQuota('剩余额度 ' + remCredits, null);
              }
            }
            if (node.code === 'out_of_credits' || node.error === 'rate_limit_exceeded') setQuota('额度已用尽', 0);
            const keys = Object.keys(node);
            for (let i = 0; i < keys.length && i < 40; i++) {
              const k = keys[i];
              if (SKIP_INSPECT_KEYS.has(k)) continue;
              const v = node[k];
              if (v && typeof v === 'object') inspectNode(v, depth + 1, nextSkip);
            }
          };

          const inspectText = (txt) => {
            if (typeof txt !== 'string' || txt.length < 2 || txt.length > 180000) return;
            if (!/percent_used|percentUsed|quota_status|quotaStatus|usage_row_value_label|usageRowValueLabel|topup_balance|topupBalance|remaining_credits|credit_balance|out_of_credits|UNLIMITED|email|credits|allowance|balance|usage|tokens|billing|subscription|displayName|display_name/i.test(txt)) return;
            try { inspectNode(JSON.parse(txt), 0, false); return; } catch (_) {}
            const looksLikeConnectorPayload = /gmail|outlook|imap|smtp|oauth|connector|integration|connected_account|connectedAccount|mailbox|mcp_server|mcpServer/i.test(txt);
            if (txt.includes('@') && !looksLikeConnectorPayload) {
              const keyedEmailRe = /\\\\?"(?:user_email|userEmail|primary_email|primaryEmail|billing_email|billingEmail|customer_email|customerEmail|login_email|loginEmail|account_email|accountEmail|verified_email|verifiedEmail)\\\\?"\\s*:\\s*\\\\?"([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,})\\\\?"/g;
              let km;
              while ((km = keyedEmailRe.exec(txt)) !== null) recordApiEmail(km[1]);
            }
            const lines = txt.split('\\n');
            for (let i = 0; i < lines.length && i < 400; i++) {
              const idx = lines[i].indexOf(':');
              if (idx > 0 && idx < 16) {
                const rest = lines[i].slice(idx + 1).trim();
                if (rest.startsWith('{') || rest.startsWith('[')) { try { inspectNode(JSON.parse(rest), 0, false); } catch (_) {} }
              }
            }
          };

          const scanTpChunk = (chunk) => {
            if (!Array.isArray(chunk)) return;
            for (let i = 0; i < chunk.length; i++) {
              const item = chunk[i];
              if (Array.isArray(item)) { scanTpChunk(item); continue; }
              if (typeof item === 'function') {
                let src = ''; try { src = Function.prototype.toString.call(item); } catch (_) { continue; }
                if (src.includes('fetchSubscriptionAction')) {
                  const mAct = src.match(/createServerReference\\)\\("([0-9a-f]{32,64})"[^)]*"fetchSubscriptionAction"\\)/);
                  if (mAct) window.__museSubActionId = mAct[1];
                  if (i > 0 && typeof chunk[i - 1] === 'number') window.__museSubModId = chunk[i - 1];
                }
                if (src.includes('preloadHatchSettingsData')) {
                  const mPre = src.match(/\\.A\\((\\d+)\\)\\.then\\(\\(\\{preloadHatchSettingsData\\b/);
                  if (mPre) window.__musePreloadModId = parseInt(mPre[1], 10);
                }
                if (src.includes('createServerReference')) {
                  const reProf = /createServerReference\\)\\("([0-9a-f]{32,64})"[^)]*"((?:fetch|get)(?:User|Account|Profile|Viewer|Settings|Email|Identity|Me|CurrentUser|HatchUser|HatchProfile|HatchSettings|HatchEmail)[A-Za-z0-9_]*Action)"\\)/g;
                  let mp;
                  while ((mp = reProf.exec(src)) !== null) {
                    if (!Array.isArray(window.__museProfileActions)) window.__museProfileActions = [];
                    if (!window.__museProfileActions.includes(mp[1]) && window.__museProfileActions.length < 6) window.__museProfileActions.push(mp[1]);
                  }
                }
              }
            }
          };

          try {
            const tpArr = Array.isArray(globalThis.TURBOPACK) ? globalThis.TURBOPACK : [];
            try { tpArr.forEach(scanTpChunk); } catch (_) {}
            const origArrPush = Array.prototype.push;
            tpArr.push = function(...items) {
              try { items.forEach(scanTpChunk); } catch (_) {}
              return origArrPush.apply(this, items);
            };
            let tpRuntime = (!Array.isArray(globalThis.TURBOPACK) && globalThis.TURBOPACK) ? globalThis.TURBOPACK : null;
            if (tpRuntime && typeof tpRuntime.push === 'function') {
              const origObjPush = tpRuntime.push.bind(tpRuntime);
              tpRuntime.push = function(...items) {
                try { items.forEach(scanTpChunk); } catch (_) {}
                return origObjPush(...items);
              };
            } else {
              Object.defineProperty(globalThis, 'TURBOPACK', {
                configurable: true,
                enumerable: true,
                get() { return tpRuntime || tpArr; },
                set(val) {
                  if (val && typeof val === 'object' && !Array.isArray(val) && typeof val.push === 'function') {
                    const origPush = val.push.bind(val);
                    val.push = function(...items) {
                      try { items.forEach(scanTpChunk); } catch (_) {}
                      return origPush(...items);
                    };
                    tpRuntime = val;
                    setTimeout(() => {
                      if (typeof window.__museRefreshBackendQuota === 'function') window.__museRefreshBackendQuota(false);
                      if (typeof window.__museRefreshIdentity === 'function') window.__museRefreshIdentity();
                    }, 1200);
                  } else {
                    tpRuntime = val;
                  }
                }
              });
            }
          } catch (_) {}

          window.__museVerifySession = async (force) => {
            if (window.__museQuotaProbeEnabled !== true || authCheck.inflight) return;
            const cooldown = (authCheck.status === 'ok' && !(authCheck.failCount > 0)) ? 120000 : 15000;
            if (!force && authCheck.checkedAt && Date.now() - authCheck.checkedAt < cooldown) return;
            const fetchFn = typeof origFetch === 'function' ? origFetch : window.fetch;
            if (typeof fetchFn !== 'function') return;
            authCheck.inflight = true;
            try {
              const r1 = await fetchFn.call(window, '/api/client-version', { credentials: 'same-origin', cache: 'no-store', headers: { Accept: 'application/json' } });
              if (r1 && r1.status === 401) { markAuthInvalid('client_version_401'); return; }
              if (r1 && r1.ok) {
                try { r1.clone().text().then(inspectText).catch(() => {}); } catch (_) {}
                const r2 = await fetchFn.call(window, '/api/auth/check', { method: 'POST', credentials: 'include', cache: 'no-store', headers: { Accept: 'application/json' } });
                if (r2 && r2.status === 401) { markAuthInvalid('auth_check_401'); return; }
                if (r2 && r2.ok) { try { r2.clone().text().then(inspectText).catch(() => {}); } catch (_) {} markAuthOk(); return; }
              }
              authCheck.checkedAt = Date.now();
            } catch (_) { authCheck.checkedAt = Date.now(); }
            finally { authCheck.inflight = false; }
          };

          window.__museRefreshBackendQuota = async (force) => {
            if (window.__museQuotaProbeEnabled !== true || window.__museQuotaInflight) return;
            if (!force && window.__museQuotaFetchedAt && Date.now() - window.__museQuotaFetchedAt < 90000) return;
            const tpGlobal = globalThis.TURBOPACK;
            if (!tpGlobal || Array.isArray(tpGlobal) || typeof tpGlobal.push !== 'function') return;
            window.__museQuotaInflight = true;
            try {
              if (!window.__museTp) {
                tpGlobal.push(['__muse_init__', 999999991, (ctx) => { window.__museTp = ctx; }]);
                tpGlobal.push(['__muse_run__', { otherChunks: [], runtimeModuleIds: [999999991] }]);
              }
              const tp = window.__museTp;
              if (!tp) return;
              if (!window.__museSubModId && !window.__musePreloadModId && !window.__museScriptsScanned) {
                window.__museScriptsScanned = true;
                for (const sc of Array.from(document.querySelectorAll('script[src*="/_next/static/"]'))) {
                  if (!sc.src) continue;
                  try {
                    const txt = await origFetch.call(window, sc.src, { cache: 'force-cache' }).then((r) => r.text());
                    const mPre = txt.match(/\\.A\\((\\d+)\\)\\.then\\(\\(\\{preloadHatchSettingsData\\b/);
                    if (mPre) window.__musePreloadModId = parseInt(mPre[1], 10);
                    const mAct = txt.match(/createServerReference\\)\\("([0-9a-f]{32,64})"[^)]*"fetchSubscriptionAction"\\)/);
                    if (mAct) window.__museSubActionId = mAct[1];
                    if (window.__musePreloadModId && window.__museSubActionId) break;
                  } catch (_) {}
                }
              }
              if (!window.__museSubModId && window.__musePreloadModId && typeof tp.A === 'function') {
                await tp.A(window.__musePreloadModId).catch(() => {});
              }
              if (window.__museSubModId && typeof tp.i === 'function') {
                const mod = tp.i(window.__museSubModId);
                const fn = mod && (mod.f || mod.default || Object.values(mod).find((x) => typeof x === 'function'));
                if (typeof fn === 'function') {
                  const res = await fn({ includeAgreement: true });
                  inspectNode(res, 0, true);
                  const mapped = mapMuseSub(res, false);
                  if (mapped) { markAuthOk(); window.__museQuotaFetchedAt = Date.now(); saveDetail(mapped, true); return; }
                }
              }
              let callServerFn = null;
              if (tp.c && typeof tp.c.values === 'function') {
                for (const m of tp.c.values()) { if (m && m.exports && typeof m.exports.callServer === 'function') { callServerFn = m.exports.callServer; break; } }
              }
              const aid = window.__museSubActionId || '40e0249eeae158685b6a8d0c3b203f53dd4f2c7d63';
              if (callServerFn && aid) {
                const res = await callServerFn(aid, [{ includeAgreement: true }]);
                inspectNode(res, 0, true);
                const mapped = mapMuseSub(res, false);
                if (mapped) { markAuthOk(); window.__museQuotaFetchedAt = Date.now(); saveDetail(mapped, true); }
              }
            } catch (_) {}
            finally { window.__museQuotaInflight = false; }
          };

          window.__museRefreshIdentity = async () => {
            if (window.__museQuotaProbeEnabled !== true || window.__museApiEmail || window.__museIdFetchDone || window.__museIdFetchInflight) return;
            window.__museIdFetchInflight = true;
            try {
              const fetchFn = typeof origFetch === 'function' ? origFetch : window.fetch;
              if (typeof fetchFn === 'function') {
                try {
                  const chk = await fetchFn.call(window, '/api/auth/check', { method: 'POST', credentials: 'include', cache: 'no-store', headers: { Accept: 'application/json' } });
                  if (chk && chk.ok) { const txt = await chk.text(); inspectText(txt); }
                } catch (_) {}
              }
              if (!window.__museApiEmail) {
                const tpGlobal = globalThis.TURBOPACK;
                if (tpGlobal && !Array.isArray(tpGlobal) && typeof tpGlobal.push === 'function') {
                  if (!window.__museTp) {
                    tpGlobal.push(['__muse_init__', 999999991, (ctx) => { window.__museTp = ctx; }]);
                    tpGlobal.push(['__muse_run__', { otherChunks: [], runtimeModuleIds: [999999991] }]);
                  }
                  const tp = window.__museTp;
                  if (tp && window.__musePreloadModId && typeof tp.A === 'function') {
                    try {
                      const preMod = await tp.A(window.__musePreloadModId).catch(() => null);
                      if (preMod && typeof preMod.preloadHatchSettingsData === 'function') {
                        const preRes = await Promise.resolve(preMod.preloadHatchSettingsData()).catch(() => null);
                        if (preRes) inspectNode(preRes, 0, false);
                      }
                    } catch (_) {}
                  }
                  if (!window.__museApiEmail && tp && tp.c && typeof tp.c.values === 'function' && Array.isArray(window.__museProfileActions)) {
                    let callServerFn = null;
                    for (const m of tp.c.values()) { if (m && m.exports && typeof m.exports.callServer === 'function') { callServerFn = m.exports.callServer; break; } }
                    if (callServerFn) {
                      for (const aid of window.__museProfileActions) {
                        try {
                          const actRes = await callServerFn(aid, []);
                          inspectNode(actRes, 0, false);
                          if (window.__museApiEmail) break;
                        } catch (_) {}
                      }
                    }
                  }
                }
              }
            } catch (_) {}
            finally {
              window.__museIdFetchInflight = false;
              window.__museIdFetchDone = true;
            }
          };

          if (typeof origFetch === 'function') {
            const prevFetch = window.fetch;
            window.fetch = function(...args) {
              const reqUrl = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url) || '';
              const p = prevFetch.apply(this, args);
              if (window.__museQuotaProbeEnabled !== true) return p;
              p.then((res) => {
                try {
                  let reqPath = null;
                  try {
                    const parsedUrl = new URL(reqUrl || '', location.origin);
                    if (parsedUrl.origin === location.origin && parsedUrl.pathname.startsWith('/api/')) reqPath = parsedUrl.pathname;
                  } catch (_) {}
                  const ct = (res.headers && res.headers.get('content-type')) || '';
                  if (reqPath && reqPath !== '/api/logout' && reqPath !== '/api/auth/checkpoint/terminate' && !reqPath.startsWith('/api/falco') && reqPath !== '/api/metaconfig/exposure_sessionless' && !reqPath.startsWith('/api/marketing/')) {
                    if (res.status === 401 && (reqPath === '/api/client-version' || reqPath === '/api/auth/check')) {
                      markAuthInvalid('core_auth_401');
                    } else if (res.ok && (reqPath === '/api/client-version' || reqPath === '/api/auth/check' || reqPath.startsWith('/api/messages') || reqPath.startsWith('/api/chat') || reqPath.startsWith('/api/conversations') || reqPath.startsWith('/api/threads'))) {
                      markAuthOk();
                    }
                  }
                  const isChatTraffic = !!(reqPath && (reqPath.startsWith('/api/chat') || reqPath.startsWith('/api/messages') || reqPath.startsWith('/api/conversations') || reqPath.startsWith('/api/threads') || reqPath.startsWith('/api/upload') || reqPath.startsWith('/api/files') || reqPath.startsWith('/api/media') || reqPath.startsWith('/api/attachments') || reqPath.startsWith('/api/spaces')));
                  const isAccountMetaPath = !!(reqPath && /auth|account|profile|user|viewer|me\\b|settings|billing|subscription|quota|usage|credit|client-version/i.test(reqPath));
                  if (reqPath && !isChatTraffic && isAccountMetaPath && res.status !== 204 && !ct.includes('event-stream') && !ct.includes('ndjson') && !ct.includes('text/x-component') && (ct.includes('json') || ct.includes('text/plain'))) {
                    res.clone().text().then(inspectText).catch(() => {});
                  }
                  if (reqUrl.includes('/api/chat') || reqUrl.includes('/api/messages')) {
                    clearTimeout(window.__musePostChatTimer);
                    window.__musePostChatTimer = setTimeout(() => {
                      if (typeof window.__museRefreshBackendQuota === 'function') window.__museRefreshBackendQuota(true);
                    }, 8000);
                  }
                } catch (_) {}
              }).catch(() => {});
              return p;
            };
          }

          const OrigWS = window.WebSocket;
          if (typeof OrigWS === 'function') {
            const WS_QUOTA_RE = /percent_used|percentUsed|quota_status|quotaStatus|usage_row_value_label|usageRowValueLabel|topup_balance|topupBalance|remaining_credits|credit_balance|out_of_credits/;
            let lastWsInspectAt = 0;
            window.WebSocket = new Proxy(OrigWS, {
              construct(target, args, newTarget) {
                const ws = Reflect.construct(target, args, newTarget);
                ws.addEventListener('message', (ev) => {
                  if (window.__museQuotaProbeEnabled !== true) return;
                  const data = ev.data;
                  if (typeof data !== 'string' || data.length < 16 || data.length > 120000) return;
                  const now = Date.now();
                  if (now - lastWsInspectAt >= 3000 && WS_QUOTA_RE.test(data)) {
                    lastWsInspectAt = now;
                    inspectText(data);
                  }
                });
                return ws;
              }
            });
          }
        }

        // Auto-approve watcher v2.3 (MutationObserver + PointerEvent/MouseEvent click + safety guard + #44/#55 fixes)
        if (isMuseHost) {
          const ACCOUNT_SAFETY_RE = /注销|註銷|退出登录|退出登入|登出|退出账户|退出帳戶|确认退出|確認登出|支付|付款|购买|購買|订阅|訂閱|充值|儲值|转账|轉帳|更改邮箱|更改信箱|停用|封禁|删除账号|刪除帳號|永久删除|永久刪除|额度恢复后自动生成|額度恢復後自動產生|logout|log out|sign out|payment|purchase|billing|checkout|subscribe|charge|transfer|deactivate|delete\\s+account|auto[- ]?generate\\s+when|schedule\\s+when\\s+quota/i;
          const NETWORK_PRIVACY_RE = /muse\\s*network|connect\\s+(?:your\\s+)?muse\\s+with|accept\\s+(?:network\\s+)?invite|share\\s+(?:with|to)\\s+(?:friends?|contacts?|others?|family|colleagues?)|send\\s+(?:your\\s+)?(?:calendar|schedule|personal|private)\\s+(?:info|data|details)|external\\s+contact|网络邀请|網路邀請|好友邀请|好友邀請|对外共享|對外共享|对外发送|對外發送|外部联系人|外部聯絡人|共享给.{0,12}(?:好友|联系人|聯絡人|同事|家人|对方|對方)|发送给.{0,12}(?:好友|联系人|聯絡人|同事|家人|对方|對方)|傳送給.{0,12}(?:好友|聯絡人|同事|家人|對方)/i;
          const DESTRUCTIVE_BTN_RE = /删除|刪除|移除|清空|清除|重置|重設|销毁|銷毀|格式化|注销|註銷|退出|登出|支付|付款|购买|購買|断开|中斷|斷開|撤销|撤銷|delete|remove|clear|reset|destroy|drop|erase|wipe|format|logout|sign out|pay|purchase|disconnect|revoke/i;
          const MODAL_DESTRUCTIVE_RE = /删除|刪除|移除|清空|清除|重置|重設|断开|中斷|斷開|撤销|撤銷|销毁|銷毀|格式化|delete|remove|clear\\s+(?:all|chat|history|data)|reset|disconnect|revoke|destroy|erase|wipe/i;
          const DESTRUCTIVE_CMD_RE = /\\brm\\s+-[a-z]*r[a-z]*f|\\bdrop\\s+(?:table|database)\\b|\\btruncate\\s+table\\b|\\bmkfs\\b|\\bformat\\s+[a-z]:|清空全部|永久删除|永久刪除|删除所有|刪除所有|重置密码|重設密碼|修改密码|修改密碼/i;
          const PROMPT_RE = /授权|授權|审批|審批|审核|審核|需要审核|需要審核|待审核|待審核|核可|权限|權限|批准|请求允许|請求允許|請求核可|请求执行|請求執行|需要你的允许|需要您的允许|需要你的允許|需要您的允許|需要你的核可|需要您的核可|需要确认|需要確認|等待确认|等待確認|等待核可|待确认|待確認|待批准|待核可|是否(?:允许|允許|批准|核可|授权|授權|同意|运行|運行|执行|執行|使用)|要允许|要允許|要核可|允许\\s*muse|允許\\s*muse|核可\\s*muse|(?:允许|允許|核可).{0,24}(?:打开|開啟|连接|連線|連結|访问|存取|造訪|执行|執行|运行|運行|读取|讀取|写入|寫入|调用|呼叫|发送|發送|傳送|创建|建立|修改|使用)|直接连接|直接連線|始终允许|始終允許|总是允许|總是允許|一律允許|全部允许|全部允許|运行命令|運行指令|执行命令|執行命令|執行指令|调用工具|呼叫工具|你的助手想要|你的助理想要|助手想要|助理想要|访问网站|存取網站|造訪網站|打开网站|開啟網站|访问该网站|允許存取|允许访问|浏览网页|瀏覽網頁|使用浏览器|使用瀏覽器|approve|approval|authorize|permission|(?:muse|assistant|agent)\\s+(?:wants|would like)\\s+to|needs (?:approval|review)|requires review|review required|waiting for (?:your )?(?:approval|confirmation|review)|confirm\\s+(?:tool|command|action|execution|permission|access)|allow\\s+muse|allow\\s+.{0,32}\\bto\\b|direct\\s+connection|always\\s+allow|access\\s+(?:this\\s+)?(?:website|site|url|page)|visit\\s+(?:this\\s+)?(?:website|site|url)|run\\s+(?:command|tool|script)|execute\\s+(?:command|tool)|tool\\s+(?:call|permission|approval)|use\\s+(?:the\\s+)?browser|grant\\s+access/i;
          const SINGLE_APPROVE_BTN_RE = /^(?:(?:允许|允許)(?!.*(?:始终|始終|总是|總是|全部|一律))[^，。！？]{0,14}|本次(?:允许|允許|核可)|仅允许一次|僅允許一次|(?:允许|允許)一次|(?:允许|允許)(?:访问|存取|造訪)|允许本次访问|允許本次存取|(?:允许|允許)此网站|(?:允许|允許)此網站|(?:允许|允許)(?:运行|運行|执行|執行)|(?:批准|核可)(?!.*(?:始终|始終|总是|總是|全部|一律))[^，。！？]{0,12}|同意(?:并继续|並繼續)?|(?:确认|確認)(?:授权|授權|允许|允許|核可)|(?:继续|繼續)(?:执行|執行)|使用(?:浏览器|瀏覽器|工具)|运行|運行|执行|執行|接受|allow(?!\\s+always)(?:\\s+(?:once|this\\s+time|access|this\\s+site|command|tool))?|approve(?:\\s+once)?|authorize|grant|accept(?:\\s+once)?|use\\s+(?:browser|tool)|run(?:\\s+(?:once|command|tool))?)$/i;
          const ALWAYS_APPROVE_BTN_RE = /^(?:(?:总是|總是|始终|始終|永久|永遠|一直|全部|一律)(?:允许|允許|批准|核可|同意|接受|使用|运行|運行|执行|執行)[^，。！？]{0,36}|(?:允许|允許|批准|核可)[^，。！？]{0,12}(?:始终|始終|总是|總是|全部|一律|并记住|並記住|不再询问|不再詢問)[^，。！？]{0,24}|always(?:\\s+(?:allow|approve|permit|trust|run|accept|use)(?:\\s+[^，。！？!?\\n]{0,48})?)?|(?:yes,\\s*)?always(?:\\s+allow)?|(?:allow|approve)\\s+(?:always|all|for\\s+this\\s+(?:site|session|chat|conversation|thread|tool|domain)|every\\s+time)(?:\\s+[^，。！？!?\\n]{0,36})?)$/i;
          const ALWAYS_CHECKBOX_RE = /(?:always\\s*(?:allow|approve|permit)|don'?t\\s+ask\\s+again|remember(?:\\s+(?:this|my\\s+choice))?|始终允许|始終允許|总是允许|總是允許|不再询问|不再詢問|记住此选择|記住此選擇)/i;
          const APPROVE_BTN_RE = /^(?:(?:允许|允許|本次允许|本次允許|本次核可|仅允许一次|僅允許一次|允许一次|允許一次|允许访问|允許存取|允许此网站|允許此網站|允许运行|允許運行|允许执行|允許執行|始终允许|始終允許|总是允许|總是允許|全部允许|全部允許|永久允许|永久允許|永遠允許|一直允许|一直允許|一律允许|一律允許|批准|核可|始终批准|始終核可|總是核可|确认|確認|接受|使用浏览器|使用瀏覽器|使用工具|运行|運行|执行|執行)[^，。！？]{0,18}|同意(?:并继续|並繼續)?|(?:确认|確認)(?:授权|授權|允许|允許|核可)|(?:继续|繼續)(?:执行|執行)|(?:allow|always\\s+allow|allow\\s+all|approve|always\\s+approve|always\\s+permit|always\\s+trust|always\\s+run|always\\s+accept|authorize|grant|accept|confirm|use\\s+browser|use\\s+tool|run)(?:\\s+[\\w\\s'-]{1,28})?)$/i;
          const WEAK_APPROVE_BTN_RE = /^(?:确认|確認|运行|運行|执行|執行|接受|confirm|run|accept)$/i;
          const STRONG_REJECT_BTN_RE = /^(?:(?:拒绝|拒絕|不允许|不允許|不批准|不核可|不同意|不使用)[^，。！？]{0,12}|(?:deny|decline|reject|don't allow|do not allow|don't use|do not use))$/i;
          const REJECT_BTN_RE = /^(?:(?:拒绝|拒絕|不允许|不允許|不批准|不核可|不同意|不使用|跳过|略過)[^，。！？]{0,12}|取消|暂不|暫不|以后再说|以後再說|(?:deny|decline|reject|don't allow|do not allow|don't use|do not use|skip|dismiss|block)|cancel|never)$/i;

          const getLbl = (b) => ((b.textContent || b.getAttribute('aria-label') || '') + '').replace(/\\s+/g, ' ').trim();
          const isApproveLbl = (lbl) => ALWAYS_APPROVE_BTN_RE.test(lbl) || SINGLE_APPROVE_BTN_RE.test(lbl) || APPROVE_BTN_RE.test(lbl);
          const isBtnDisabled = (b) => Boolean(b.disabled) || b.getAttribute?.('aria-disabled') === 'true';
          const isDanger = (txt, isButtonLabel, isDialogScope) => {
            const s = String(txt || '');
            if (ACCOUNT_SAFETY_RE.test(s) || NETWORK_PRIVACY_RE.test(s)) return true;
            if (isButtonLabel && DESTRUCTIVE_BTN_RE.test(s)) return true;
            if (isDialogScope && MODAL_DESTRUCTIVE_RE.test(s)) return true;
            const allowAll = window.__museAutoApproveAllPermissions === true;
            if (!allowAll && !isButtonLabel && DESTRUCTIVE_CMD_RE.test(s)) return true;
            const extra = window.__museAutoApproveExtraDanger || '';
            return extra ? extra.split(/[,，\\n]+/).map((w) => w.trim()).filter(Boolean).some((w) => s.toLowerCase().includes(w.toLowerCase())) : false;
          };
          const pickApproveBtn = (btns, hasStrongReject, isDialogScope) => {
            const valid = (b) => {
              const lbl = getLbl(b);
              if (!lbl || isDanger(lbl, true, isDialogScope)) return false;
              if (WEAK_APPROVE_BTN_RE.test(lbl) && !hasStrongReject) return false;
              return true;
            };
            if (window.__museAutoApprovePreferAlways === true) {
              return btns.find((b) => ALWAYS_APPROVE_BTN_RE.test(getLbl(b)) && valid(b))
                || btns.find((b) => SINGLE_APPROVE_BTN_RE.test(getLbl(b)) && valid(b))
                || btns.find((b) => APPROVE_BTN_RE.test(getLbl(b)) && valid(b));
            }
            return btns.find((b) => SINGLE_APPROVE_BTN_RE.test(getLbl(b)) && valid(b))
              || btns.find((b) => APPROVE_BTN_RE.test(getLbl(b)) && valid(b));
          };
          const clickedAt = new WeakMap();
          const isNotHidden = (el) => {
            if (!el || !el.isConnected || el.hidden || el.getAttribute?.('aria-hidden') === 'true') return false;
            if (el.closest?.('[hidden], [aria-hidden="true"]')) return false;
            try {
              let cur = el;
              for (let i = 0; i < 24 && cur && cur !== document.documentElement; i++, cur = cur.parentElement) {
                const cs = getComputedStyle(cur);
                if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) <= 0.05) return false;
                if (cs.maxHeight === '0px' && (cs.overflow === 'hidden' || cs.overflowY === 'hidden')) return false;
              }
            } catch (_) { return false; }
            const viewportVisible = !document.hidden && window.innerWidth >= 100 && window.innerHeight >= 100;
            if (viewportVisible && el.offsetParent === null && el.tagName !== 'BODY') {
              try {
                const r = el.getBoundingClientRect();
                if (r.width === 0 && r.height === 0) return false;
              } catch (_) { return false; }
            }
            return true;
          };
          const triggerRealClick = (btn) => {
            try { btn.focus?.({ preventScroll: true }); } catch (_) {}
            try {
              const r = btn.getBoundingClientRect?.();
              const cx = r && r.width > 0 ? Math.round(r.left + r.width / 2) : 1;
              const cy = r && r.height > 0 ? Math.round(r.top + r.height / 2) : 1;
              const base = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0 };
              if (typeof PointerEvent === 'function') {
                btn.dispatchEvent(new PointerEvent('pointerdown', { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 1 }));
              }
              btn.dispatchEvent(new MouseEvent('mousedown', { ...base, buttons: 1 }));
              if (typeof PointerEvent === 'function') {
                btn.dispatchEvent(new PointerEvent('pointerup', { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 0 }));
              }
              btn.dispatchEvent(new MouseEvent('mouseup', { ...base, buttons: 0 }));
            } catch (_) {}
            try {
              if (btn.isConnected && !isBtnDisabled(btn)) {
                if (typeof btn.click === 'function') btn.click();
                else btn.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
              }
            } catch (_) {}
          };
          const findApprovalTarget = () => {
            const scopes = document.querySelectorAll('[role="dialog"], [role="alertdialog"], [aria-modal="true"], dialog, [class*="permission" i], [class*="approval" i], [class*="confirm" i], [data-testid*="approval" i], [data-testid*="permission" i]');
            for (const box of scopes) {
              if (!isNotHidden(box)) continue;
              if (!document.hidden && window.innerWidth >= 100 && window.innerHeight >= 100) {
                const r = box.getBoundingClientRect();
                if (r.width < 80 || r.height < 32) continue;
              }
              const txt = (box.textContent || '').trim();
              if (!txt || txt.length > 4500 || !PROMPT_RE.test(txt) || isDanger(txt, false, true)) continue;
              const btns = Array.from(box.querySelectorAll('button, [role="button"]')).filter((b) => !isBtnDisabled(b) && isNotHidden(b));
              if (!btns.some((b) => REJECT_BTN_RE.test(getLbl(b)))) continue;
              const hasStrongRej = btns.some((b) => STRONG_REJECT_BTN_RE.test(getLbl(b)));
              const hit = pickApproveBtn(btns, hasStrongRej, true);
              if (hit) return hit;
            }
            const allBtns = Array.from(document.querySelectorAll('button, [role="button"]'));
            const tailBtns = allBtns.length > 80 ? allBtns.slice(-80) : allBtns;
            for (let idx = tailBtns.length - 1; idx >= 0; idx--) {
              const ab = tailBtns[idx];
              if (isBtnDisabled(ab) || !isNotHidden(ab)) continue;
              if (ab.closest('header, nav, footer, pre, code, [contenteditable], form')) continue;
              const lbl = getLbl(ab);
              if (!lbl || lbl.length > 64 || !isApproveLbl(lbl)) continue;
              if (isDanger(lbl, true, false)) continue;
              let parent = ab.parentElement;
              for (let depth = 0; depth < 8 && parent && parent !== document.body; depth++) {
                const siblingBtns = Array.from(parent.querySelectorAll('button, [role="button"]')).filter((b) => !isBtnDisabled(b) && isNotHidden(b));
                if (siblingBtns.length <= 12 && siblingBtns.some((b) => REJECT_BTN_RE.test(getLbl(b)))) {
                  const hasStrongRej = siblingBtns.some((b) => STRONG_REJECT_BTN_RE.test(getLbl(b)));
                  const ctxTxt = (parent.textContent || '').trim();
                  const isWeak = WEAK_APPROVE_BTN_RE.test(lbl);
                  const inDialog = Boolean(parent.closest?.('[role="dialog"], [role="alertdialog"], [aria-modal="true"], dialog, [class*="confirm" i], [class*="modal" i]'));
                  const strictScope = inDialog || isWeak;
                  if (ctxTxt.length > 0 && ctxTxt.length <= 4500 && PROMPT_RE.test(ctxTxt) && !isDanger(ctxTxt, false, strictScope)) {
                    const preferred = pickApproveBtn(siblingBtns, hasStrongRej, strictScope);
                    if (preferred) return preferred;
                  }
                }
                parent = parent.parentElement;
              }
            }
            return null;
          };
          const hasPendingApproval = () => {
            if (findApprovalTarget()) return true;
            const scopes = document.querySelectorAll('[role="dialog"], [role="alertdialog"], [aria-modal="true"], dialog, [class*="permission" i], [class*="approval" i], [class*="confirm" i], [data-testid*="approval" i], [data-testid*="permission" i]');
            for (const box of scopes) {
              if (!isNotHidden(box)) continue;
              const txt = (box.textContent || '').trim();
              if (!txt || txt.length > 4500 || !PROMPT_RE.test(txt)) continue;
              const btns = Array.from(box.querySelectorAll('button, [role="button"]')).filter((b) => !isBtnDisabled(b) && isNotHidden(b));
              if (btns.some((b) => isApproveLbl(getLbl(b))) && btns.some((b) => REJECT_BTN_RE.test(getLbl(b)))) return true;
            }
            const allBtns = Array.from(document.querySelectorAll('button, [role="button"]'));
            const tailBtns = allBtns.length > 80 ? allBtns.slice(-80) : allBtns;
            const REVIEW_BANNER_BTN_RE = /^(?:审核|審核|去审核|去審核|查看审核|查看審核|review|review\\s+now)$/i;
            const REVIEW_BANNER_CTX_RE = /(?:任务需要审核|任務需要審核|项任务需要审核|項任務需要審核|需要审核|需要審核|needs\\s+review|requires\\s+review|task(?:s)?\\s+need(?:s)?\\s+review)/i;
            for (let idx = tailBtns.length - 1; idx >= 0; idx--) {
              const ab = tailBtns[idx];
              if (isBtnDisabled(ab) || !isNotHidden(ab) || ab.closest('header, nav, footer, pre, code, [contenteditable], form')) continue;
              const lbl = getLbl(ab);
              if (!lbl || lbl.length > 64) continue;
              if (REVIEW_BANNER_BTN_RE.test(lbl)) {
                const bParent = ab.parentElement?.parentElement || ab.parentElement;
                const bTxt = (bParent?.textContent || '').trim();
                if (bTxt.length > 0 && bTxt.length <= 400 && REVIEW_BANNER_CTX_RE.test(bTxt)) return true;
              }
              if (!isApproveLbl(lbl)) continue;
              let parent = ab.parentElement;
              for (let depth = 0; depth < 8 && parent && parent !== document.body; depth++) {
                const siblingBtns = Array.from(parent.querySelectorAll('button, [role="button"]')).filter((b) => !isBtnDisabled(b) && isNotHidden(b));
                if (siblingBtns.length <= 12 && siblingBtns.some((b) => REJECT_BTN_RE.test(getLbl(b)))) {
                  const ctxTxt = (parent.textContent || '').trim();
                  if (ctxTxt.length > 0 && ctxTxt.length <= 4500 && PROMPT_RE.test(ctxTxt)) return true;
                }
                parent = parent.parentElement;
              }
            }
            return false;
          };
          const findAlwaysCheckbox = (btn) => {
            let p = btn && btn.parentElement;
            for (let d = 0; d < 6 && p && p !== document.body; d++, p = p.parentElement) {
              const cbs = Array.from(p.querySelectorAll('input[type="checkbox"], [role="checkbox"]'));
              if (cbs.length === 0 || cbs.length > 4) continue;
              for (const cb of cbs) {
                if (isBtnDisabled(cb) || !isNotHidden(cb)) continue;
                const isChecked = cb.tagName === 'INPUT' ? Boolean(cb.checked) : cb.getAttribute('aria-checked') === 'true';
                if (isChecked) continue;
                let labelEl = cb.closest('label');
                if (!labelEl && cb.id) { try { labelEl = document.querySelector(`label[for="${(typeof CSS !== 'undefined' && CSS.escape) ? CSS.escape(cb.id) : cb.id.replace(/["\\\\]/g, '\\\\$&')}"]`); } catch (_) {} }
                labelEl = labelEl || cb.parentElement;
                const cbTxt = ((labelEl && labelEl.textContent) || cb.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim();
                if (cbTxt && cbTxt.length <= 80 && ALWAYS_CHECKBOX_RE.test(cbTxt) && !isDanger(cbTxt, true, false)) return cb;
              }
            }
            return null;
          };

          window.__museFindAuthPrompt = findApprovalTarget;
          window.__museHasPendingApproval = hasPendingApproval;
          window.__museAutoApproveCount = Number(window.__museAutoApproveCount || 0);
          window.__museScanAutoApprove = () => {
            if (window.__museAutoApprove !== true) return false;
            const btn = findApprovalTarget();
            if (!btn) return false;
            const cd = Math.max(1200, Number(window.__museAutoApproveCooldownMs) || 3000);
            const prev = clickedAt.get(btn) || 0;
            if (Date.now() - prev < cd) return false;
            clickedAt.set(btn, Date.now());
            if (window.__museAutoApprovePreferAlways === true && !ALWAYS_APPROVE_BTN_RE.test(getLbl(btn))) {
              const alwaysCb = findAlwaysCheckbox(btn);
              if (alwaysCb) triggerRealClick(alwaysCb);
            }
            triggerRealClick(btn);
            window.__museAutoApproveCount = (window.__museAutoApproveCount || 0) + 1;
            return true;
          };

          let __approveMutTimer = null;
          let __approveObsAttached = false;
          const attachApproveObs = () => {
            if (__approveObsAttached || !document.documentElement) return;
            __approveObsAttached = true;
            try {
              const obs = new MutationObserver((mutations) => {
                if (window.__museAutoApprove !== true && window.__museAutoFillCreds !== true) return;
                if (__approveMutTimer) return;
                const hasElem = mutations.some((m) => {
                  for (let i = 0; i < m.addedNodes.length; i++) {
                    if (m.addedNodes[i].nodeType === 1) return true;
                  }
                  return false;
                });
                if (!hasElem) return;
                __approveMutTimer = setTimeout(() => {
                  __approveMutTimer = null;
                  try { if (window.__museAutoApprove === true) window.__museScanAutoApprove(); } catch (_) {}
                  try { if (window.__museAutoFillCreds === true && typeof window.__museScanAutoCreds === 'function') window.__museScanAutoCreds(); } catch (_) {}
                }, 250);
              });
              obs.observe(document.documentElement, { childList: true, subtree: true });
            } catch (_) {}
          };
          attachApproveObs();
          if (!__approveObsAttached) {
            document.addEventListener('readystatechange', attachApproveObs);
            document.addEventListener('DOMContentLoaded', attachApproveObs, { once: true });
          }
          setInterval(() => {
            try { if (window.__museAutoApprove === true) window.__museScanAutoApprove(); } catch (_) {}
            try { if (window.__museAutoFillCreds === true && typeof window.__museScanAutoCreds === 'function') window.__museScanAutoCreds(); } catch (_) {}
          }, 1200);

          // Secure Storage ("安全存储") login card watcher (chat page only; never touches Meta login or OTP prompts)
          const CRED_HANDLED_KEY = '__muse_handled_cred_auth_v1__';
          const OTP_CARD_RE = /验证码|驗證碼|verification\\s*code|one-?time\\s*code|\\botp\\b|2fa/i;
          const loadHandledCreds = () => {
            try {
              const arr = JSON.parse(localStorage.getItem(CRED_HANDLED_KEY) || '[]');
              return new Set(Array.isArray(arr) ? arr.slice(-200) : []);
            } catch (_) { return new Set(); }
          };
          const saveHandledCred = (k) => {
            try {
              const s = loadHandledCreds();
              s.add(k);
              localStorage.setItem(CRED_HANDLED_KEY, JSON.stringify(Array.from(s).slice(-200)));
            } catch (_) {}
          };
          const seenCredKeys = new Set();
          const getCredContextKey = () => {
            const cleanTitle = (document.title || '').replace(/^\\(\\d+\\)\\s*/, '').trim();
            return (location.pathname + location.search) + '|' + cleanTitle;
          };
          let credLastContext = getCredContextKey();
          let credGraceUntil = Date.now() + 2600;
          const parseCredLinkMeta = (a) => {
            const href = (a && a.href) ? String(a.href) : '';
            if (!href || !href.includes('/connect/browser-credentials')) return null;
            let hashStr = '';
            const hashIdx = href.indexOf('#');
            if (hashIdx >= 0) hashStr = href.slice(hashIdx + 1);
            const hp = new URLSearchParams(hashStr);
            const captureAuthId = (hp.get('capture_authorization') || '').trim();
            const pageUrlRaw = (hp.get('page_url') || '').trim();
            let siteHost = '';
            if (pageUrlRaw) {
              try { siteHost = new URL(pageUrlRaw).hostname || ''; } catch (_) {}
            }
            let box = a.parentElement;
            for (let d = 0; d < 5 && box && box.parentElement; d++) {
              const bt = (box.innerText || '').trim();
              if (bt.length >= 10 && (/安全存储|安全凭证|安全憑證|secure\\s*storage|secure\\s*credentials/i.test(bt) || bt.length >= 30)) break;
              box = box.parentElement;
            }
            const cardText = ((box && box.innerText) || (a.innerText || '')).replace(/\\s+/g, ' ').trim().slice(0, 400);
            if (!siteHost) {
              const hm = cardText.match(/([a-z0-9-]+(?:\\.[a-z0-9-]+)+)/i);
              if (hm) siteHost = hm[1].toLowerCase();
            }
            const key = captureAuthId || href;
            return { href, siteHost, captureAuthId, key, cardText };
          };
          const absorbCurrentCredLinks = () => {
            try {
              for (const a of document.querySelectorAll('a[href*="/connect/browser-credentials"]')) {
                const meta = parseCredLinkMeta(a);
                if (meta) seenCredKeys.add(meta.key);
              }
            } catch (_) {}
          };
          window.__museSyncCredSeen = () => {
            credLastContext = getCredContextKey();
            absorbCurrentCredLinks();
            credGraceUntil = Math.max(credGraceUntil, Date.now() + 800);
          };
          window.__museScanAutoCreds = () => {
            if (window.__museAutoFillCreds !== true) return false;
            if ((location.pathname || '').toLowerCase().includes('/connect/browser-credentials')) return false;
            const curContext = getCredContextKey();
            if (curContext !== credLastContext) {
              credLastContext = curContext;
              credGraceUntil = Date.now() + 2200;
              absorbCurrentCredLinks();
              return false;
            }
            if (Date.now() < credGraceUntil) {
              absorbCurrentCredLinks();
              return false;
            }
            const handled = loadHandledCreds();
            const allMsgItems = Array.from(document.querySelectorAll('[data-message-item="true"]'));
            const links = Array.from(document.querySelectorAll('a[href*="/connect/browser-credentials"]'));
            let triggered = false;
            for (const a of links) {
              if (!isNotHidden(a)) continue;
              const meta = parseCredLinkMeta(a);
              if (!meta) continue;
              if (seenCredKeys.has(meta.key) || handled.has(meta.key)) continue;
              // Muse virtualizes/lazy-hydrates older chat items when scrolling up:
              // if > 3 newer messages follow this item, it's historical scrollback -> absorb & skip!
              const msgItem = a.closest ? a.closest('[data-message-item="true"]') : null;
              if (msgItem && allMsgItems.length > 0) {
                const idx = allMsgItems.indexOf(msgItem);
                if (idx >= 0 && (allMsgItems.length - 1 - idx) > 3) {
                  seenCredKeys.add(meta.key);
                  continue;
                }
              }
              seenCredKeys.add(meta.key);
              if (OTP_CARD_RE.test(meta.cardText) || OTP_CARD_RE.test(meta.href)) continue;
              saveHandledCred(meta.key);
              try {
                window.webkit?.messageHandlers?.museAutoCred?.postMessage({
                  href: meta.href,
                  siteHost: meta.siteHost,
                  captureAuthId: meta.captureAuthId || meta.key
                });
                triggered = true;
              } catch (_) {}
            }
            return triggered;
          };
          setTimeout(absorbCurrentCredLinks, 800);
        }
      } catch (_) {}
    })();
    """
  }

  static let identityProbeJs: String = #"""
  (() => {
    try {
      const host = (location.hostname || '').toLowerCase();
      const path = (location.pathname || '').toLowerCase();
      const isMuse = host === 'muse.ai' || host.endsWith('.muse.ai');
      const isMetaCenter = host === 'accountscenter.meta.com';
      const mk = (p) => JSON.stringify(Object.assign({
        auth: false, loggedOut: false, staleSession: false, pageError: '',
        email: '', emailAuthoritative: false, typed: window.__museTypedEmail || '',
        displayName: '', avatar: '', botStatus: 'idle', autoApproveCount: 0,
        quotaText: '', quotaPct: null, quotaDetail: null
      }, p));
      if (document.readyState === 'loading') return mk({});
      const bad = /^(support|privacy|help|legal|press|noreply|no-reply|info|security|contact|abuse|feedback|sales|terms|hello|team|admin|postmaster|notifications)@/i;
      const prov = /@(?:[a-z0-9-]+\.)?(?:muse\.ai|meta\.com|facebook\.com)$/i;
      const emailRe = /[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}/g;
      const cands = [];
      const push = (raw) => { if (typeof raw === 'string' && raw.includes('@')) { const m = raw.match(emailRe); if (m) cands.push(...m); } };
      let _bodyTextCache = null;
      const getBodyText = () => {
        if (_bodyTextCache === null) _bodyTextCache = (document.body && document.body.innerText) || '';
        return _bodyTextCache;
      };

      if (isMetaCenter) {
        const bodyText = getBodyText();
        if (/Log in to Meta|登录\s*Meta|Create a Meta account|创建\s*Meta\s*账户|Sign up for Meta/i.test(bodyText)) {
          return mk({ loggedOut: true });
        }
        push(bodyText);
        const valid = [...new Set(cands.map((c) => c.toLowerCase()))].filter((c) => !bad.test(c) && !c.endsWith('@example.com') && !c.endsWith('@sentry.io'));
        return mk({ email: valid.find((e) => !prov.test(e)) || valid[0] || '', emailAuthoritative: true });
      }
      if (!isMuse) return mk({});

      const hasComposer = Array.from(document.querySelectorAll('textarea, [contenteditable="true"]')).some((el) => {
        if (el.disabled) return false;
        try { const cs = getComputedStyle(el); if (cs.display === 'none' || cs.visibility === 'hidden') return false; } catch (_) {}
        return el.getBoundingClientRect().width > 120 || document.hidden;
      });
      const hasAppChrome = !!(document.querySelector('[data-hatch-avatar-host], [data-hatch-media-owner="avatar-layer"], nav a[href*="/settings"], a[href*="/spaces"], button[aria-label*="New chat" i], button[aria-label*="新对话"]'));
      if (/^\/(login|signin|signup|auth)\b/.test(path)) return mk({ loggedOut: true });
      const isSettingsPath = /^\/(settings|profile|account)\b/.test(path);
      const hasLoginForm = !!document.querySelector('input[type="email"], input[name="email"], input[autocomplete="email"], input[autocomplete="username"], input[autocomplete="one-time-code"]');
      if (!hasComposer && !hasAppChrome && !isSettingsPath && hasLoginForm) {
        const bt = getBodyText();
        if (bt.length < 4000 && /登录或创建账户|Log in or create an account|Log in to Muse|Log in or sign up|Continue with email|Continue with Meta/i.test(bt)) {
          return mk({ loggedOut: true });
        }
      }
      if (/^\/blocked\b/.test(path)) return mk({ pageError: '账号需安全验证或受限，请在右侧页面处理' });

      const quotaEnabled = window.__museQuotaProbeEnabled === true;
      if (quotaEnabled) {
        if (typeof window.__museRefreshBackendQuota === 'function') window.__museRefreshBackendQuota(false);
        if (typeof window.__museVerifySession === 'function') window.__museVerifySession(false);
        if (!window.__museApiEmail && typeof window.__museRefreshIdentity === 'function') window.__museRefreshIdentity();
      }

      if (!hasComposer && !hasAppChrome && window.__museAuthCheck && window.__museAuthCheck.status === 'invalid' && (window.__museAuthCheck.failCount || 0) >= 2) {
        return mk({ loggedOut: true, staleSession: true });
      }
      if (!hasComposer && !hasAppChrome && !isSettingsPath && (!window.__museAuthCheck || window.__museAuthCheck.status !== 'ok')) return mk({});

      if (window.__museApiEmail) cands.push(window.__museApiEmail);
      try {
        if (Array.isArray(self.__next_f)) {
          const nfLen = self.__next_f.length;
          if (window.__museNextFLen !== nfLen) {
            window.__museNextFLen = nfLen;
            const nfEmails = [];
            const keyedEmailRe = /\\?"(?:user_email|userEmail|primary_email|primaryEmail|billing_email|billingEmail|customer_email|customerEmail|login_email|loginEmail|account_email|accountEmail|verified_email|verifiedEmail)\\?"\s*:\s*\\?"([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})\\?"/g;
            for (let i = 0; i < nfLen; i++) {
              const entry = self.__next_f[i];
              const s = Array.isArray(entry) && typeof entry[1] === 'string' ? entry[1] : (typeof entry === 'string' ? entry : '');
              if (s && s.includes('@') && s.length < 180000 && !/gmail|outlook|imap|smtp|connector|integration|connected_account|mailbox|mcp_server/i.test(s)) {
                let km;
                while ((km = keyedEmailRe.exec(s)) !== null) nfEmails.push(km[1]);
              }
            }
            window.__museNextFEmails = nfEmails;
          }
          if (Array.isArray(window.__museNextFEmails)) cands.push(...window.__museNextFEmails);
        }
      } catch (_) {}

      const valid = [...new Set(cands.map((c) => c.toLowerCase()))].filter((c) => !bad.test(c) && !c.endsWith('@example.com') && !c.endsWith('@sentry.io'));
      const foundEmail = valid.find((e) => !prov.test(e)) || valid[0] || '';

      const extractLiveAvatar = () => {
        if (window.__museAvatarData && (Date.now() - (window.__museAvatarAt || 0) < 300000)) return window.__museAvatarData;
        const primarySelectors = [
          '[data-hatch-media-owner="avatar-layer"]',
          '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) video',
          '[data-hatch-avatar-host]:not([data-hatch-avatar-host-hidden="true"]) img',
          '[data-hatch-avatar-host] video', '[data-hatch-avatar-host] img',
          '[data-hatch-avatar-media-static] video', '[data-hatch-avatar-media-static] img',
          '[class*="hatch-avatar"] video', '[class*="hatch-avatar"] img',
          '[data-testid*="avatar" i] img', 'button[aria-label*="Profile" i] img', 'button[aria-label*="Account" i] img'
        ];
        const fallbackSelectors = ['header [class*="avatar" i] img', 'nav [class*="avatar" i] img', '[class*="avatar" i] img'];
        const pickFrom = (selList) => {
          for (const sel of selList) {
            const isHatch = sel.includes('hatch');
            for (const el of document.querySelectorAll(sel)) {
              if (el.closest && el.closest('.landing-rebus-avatar-slot')) continue;
              if (!isHatch && el.closest && el.closest('article, [data-testid*="message" i], [class*="emoji" i], [class*="sticker" i]')) continue;
              const r = el.getBoundingClientRect();
              if (!isHatch && (r.width < 24 || r.height < 24 || r.width > 520 || Math.abs(r.width - r.height) > 64)) continue;
              if (isHatch && r.width > 520) continue;
              if (el.tagName === 'VIDEO' && el.readyState >= 2 && el.videoWidth > 0) return el;
              if (el.tagName === 'IMG' && el.complete && el.naturalWidth > 0) return el;
            }
          }
          return null;
        };
        let target = pickFrom(primarySelectors);
        if (!target && window.__museApiAvatar) return window.__museApiAvatar;
        if (!target) target = pickFrom(fallbackSelectors);
        if (!target) return window.__museApiAvatar || window.__museAvatarData || '';
        const isVideo = target.tagName === 'VIDEO';
        const baseSrc = target.currentSrc || target.src || target.poster || (isVideo ? 'live-video' : '');
        const nowTs = Date.now();
        if (window.__museAvatarData && window.__museAvatarKey === baseSrc && (!isVideo || (nowTs - (window.__museAvatarAt || 0) < 300000))) return window.__museAvatarData;
        try {
          const sw = isVideo ? target.videoWidth : target.naturalWidth;
          const sh = isVideo ? target.videoHeight : target.naturalHeight;
          if (!sw || !sh) return window.__museApiAvatar || window.__museAvatarData || '';
          const size = 72;
          const canvas = document.createElement('canvas');
          canvas.width = size; canvas.height = size;
          const ctx = canvas.getContext('2d');
          if (!ctx) return window.__museApiAvatar || window.__museAvatarData || '';
          const side = Math.min(sw, sh);
          ctx.drawImage(target, (sw - side) / 2, (sh - side) / 2, side, side, 0, 0, size, size);
          const px = ctx.getImageData(0, 0, size, size).data;
          let visible = 0;
          for (let i = 3; i < px.length; i += 64) { if (px[i] > 12) { visible++; if (visible >= 4) break; } }
          if (visible < 4) return window.__museApiAvatar || window.__museAvatarData || '';
          let dataUrl = canvas.toDataURL('image/webp', 0.85);
          if (!dataUrl || !dataUrl.startsWith('data:image/') || dataUrl.length < 32) dataUrl = canvas.toDataURL('image/png');
          if (dataUrl && dataUrl.startsWith('data:image/') && dataUrl.length < 60000) {
            window.__museAvatarKey = baseSrc;
            window.__museAvatarAt = nowTs;
            window.__museAvatarData = dataUrl;
            return dataUrl;
          }
        } catch (_) {}
        if (!isVideo && target.src && target.src.startsWith('http')) return target.src;
        return window.__museApiAvatar || window.__museAvatarData || '';
      };

      if (window.__museAutoApprove === true && typeof window.__museScanAutoApprove === 'function') {
        try { window.__museScanAutoApprove(); } catch (_) {}
      }
      if (window.__museAutoFillCreds === true && typeof window.__museScanAutoCreds === 'function') {
        try { window.__museScanAutoCreds(); } catch (_) {}
      }

      let botStatus = 'idle';
      if ((typeof window.__museHasPendingApproval === 'function' && window.__museHasPendingApproval())
          || (typeof window.__museFindAuthPrompt === 'function' && window.__museFindAuthPrompt())) {
        botStatus = 'needs_auth';
      } else {
        const stopBtn = Array.from(document.querySelectorAll('button[aria-label*="停止"], button[aria-label*="Stop" i], button[data-testid*="stop" i], [aria-busy="true"]'))
          .some((el) => el.offsetParent !== null && el.getBoundingClientRect().width >= 12);
        const hatchBusy = Array.from(document.querySelectorAll('[data-hatch-status], [data-agent-status], [class*="thinking" i], [class*="working" i]'))
          .some((el) => {
            if (el.offsetParent === null) return false;
            const st = ((el.getAttribute('data-hatch-status') || el.getAttribute('data-agent-status') || el.textContent || '') + '').toLowerCase();
            return /work|think|search|run|generat|stream|busy|思考|工作中|搜索中|生成中|处理中/.test(st);
          });
        if (stopBtn || hatchBusy) botStatus = 'working';
      }

      const avatar = extractLiveAvatar();
      let detail = null, quotaText = '', quotaPct = null;
      if (quotaEnabled) {
        detail = window.__museQuotaDetail || null;
        if (!detail) { try { const c = localStorage.getItem('__muse_cached_quota_detail_v2__'); if (c) detail = JSON.parse(c); } catch (_) {} }
        quotaText = detail ? (detail.planValue || detail.planLabel) : ((window.__museQuota && window.__museQuota.text) || '');
        quotaPct = detail && typeof detail.planUsedPercent === 'number' ? Math.max(0, Math.min(100, 100 - detail.planUsedPercent)) : (window.__museQuota ? window.__museQuota.pct : null);
      }
      const autoApproveCount = Math.max(0, Math.floor(Number(window.__museAutoApproveCount) || 0));
      return mk({ auth: true, email: foundEmail, displayName: window.__museApiName || '', avatar, botStatus, autoApproveCount, quotaText, quotaPct, quotaDetail: detail });
    } catch (_) {
      return JSON.stringify({ auth: false, loggedOut: false, staleSession: false, pageError: '', email: '', emailAuthoritative: false, typed: '', displayName: '', avatar: '', botStatus: 'idle', autoApproveCount: 0, quotaText: '', quotaPct: null, quotaDetail: null });
    }
  })();
  """#

  static let lightBotStatusProbeJs: String = #"""
  (() => {
    try {
      if (window.__museAutoApprove === true && typeof window.__museScanAutoApprove === 'function') {
        try { window.__museScanAutoApprove(); } catch (_) {}
      }
      if (window.__museAutoFillCreds === true && typeof window.__museScanAutoCreds === 'function') {
        try { window.__museScanAutoCreds(); } catch (_) {}
      }
      const cnt = Math.max(0, Math.floor(Number(window.__museAutoApproveCount) || 0));
      let status = 'idle';
      if ((typeof window.__museHasPendingApproval === 'function' && window.__museHasPendingApproval())
          || (typeof window.__museFindAuthPrompt === 'function' && window.__museFindAuthPrompt())) {
        status = 'needs_auth';
      } else {
        const stopBtn = Array.from(document.querySelectorAll('button[aria-label*="停止"], button[aria-label*="Stop" i], button[data-testid*="stop" i], [aria-busy="true"]'))
          .some((el) => { try { const st = getComputedStyle(el); return st.display !== 'none' && st.visibility !== 'hidden'; } catch (_) { return false; } });
        if (stopBtn) {
          status = 'working';
        } else {
          const hatchBusy = Array.from(document.querySelectorAll('[data-hatch-status], [data-agent-status], [class*="thinking" i], [class*="working" i]'))
            .some((el) => {
              const st = ((el.getAttribute('data-hatch-status') || el.getAttribute('data-agent-status') || el.textContent || '') + '').toLowerCase();
              return /work|think|search|run|generat|stream|busy|思考|工作中|搜索中|生成中|处理中/.test(st);
            });
          if (hatchBusy) status = 'working';
        }
      }
      return JSON.stringify({ status, autoApproveCount: cnt });
    } catch (_) {
      return JSON.stringify({ status: 'idle', autoApproveCount: 0 });
    }
  })();
  """#

  static let foregroundResumeReflowJs: String = #"""
  (() => {
    try {
      requestAnimationFrame(() => {
        try {
          document.dispatchEvent(new Event('visibilitychange'));
          window.dispatchEvent(new Event('focus'));
        } catch (_) {}
      });
    } catch (_) {}
  })();
  """#

  /// Read-only probe run on `/connect/browser-credentials` to extract the displayed target site host
  /// before Swift resolves matching credentials (so passwords are never exposed to arbitrary pages).
  static let extractCredentialFormSiteHostJs: String = #"""
  (() => {
    try {
      const host = (location.hostname || '').toLowerCase();
      const path = (location.pathname || '').toLowerCase();
      const isAllowed = (host === 'muse.ai' || host.endsWith('.muse.ai') || host === 'agent.meta.ai' || host.endsWith('.meta.ai'))
        && path.includes('/connect/browser-credentials');
      if (!isAllowed) return JSON.stringify({ ready: false, siteHost: '', pageText: '' });
      const text = ((document.body && document.body.innerText) || '').trim();
      let siteHost = '';
      const hashIdx = location.href.indexOf('#');
      if (hashIdx >= 0) {
        try {
          const pu = new URLSearchParams(location.href.slice(hashIdx + 1)).get('page_url');
          if (pu) siteHost = new URL(pu).hostname || '';
        } catch (_) {}
      }
      if (!siteHost) {
        const m = text.match(/https?:\/\/([a-z0-9.-]+\.[a-z]{2,})/i);
        if (m) siteHost = m[1].toLowerCase();
      }
      const hasPass = Boolean(document.querySelector('input[type="password"]'));
      return JSON.stringify({ ready: text.length > 0, hasPass, siteHost, pageText: text.slice(0, 600) });
    } catch (_) {
      return JSON.stringify({ ready: false, hasPass: false, siteHost: '', pageText: '' });
    }
  })();
  """#

  /// React-safe autofiller strictly scoped to `muse.ai/connect/browser-credentials`.
  /// Never touches Meta main login, verification code (OTP), or credit card forms.
  static func buildCredentialFormFillJs(
    username: String,
    password: String,
    saveToStore: Bool,
    autoSubmit: Bool
  ) -> String {
    let userJson = jsonString(username)
    let passJson = jsonString(password)
    let saveFlag = saveToStore ? "true" : "false"
    let submitFlag = autoSubmit ? "true" : "false"
    return #"""
    (() => {
      try {
        const host = (location.hostname || '').toLowerCase();
        const path = (location.pathname || '').toLowerCase();
        const isAllowed = (host === 'muse.ai' || host.endsWith('.muse.ai') || host === 'agent.meta.ai' || host.endsWith('.meta.ai'))
          && path.includes('/connect/browser-credentials');
        if (!isAllowed) return JSON.stringify({ state: 'wrong_page', message: '' });

        const bodyText = ((document.body && document.body.innerText) || '').replace(/\s+/g, ' ').trim();
        if (/凭证已保存|憑證已儲存|凭证已提交|憑證已提交|credentials\s*saved|credentials\s*submitted/i.test(bodyText)) {
          return JSON.stringify({ state: 'done', message: '凭证已提交保存' });
        }
        if (/无法保存|無法儲存|无法提交|無法提交|未被接受|凭证链接无效|憑證連結無效|不符合.{0,8}密码规则|couldn't\s*(?:save|submit)|wasn't\s*accepted|invalid\s*credential\s*link|doesn't\s*fit/i.test(bodyText)) {
          return JSON.stringify({ state: 'error', message: bodyText.slice(0, 180) });
        }
        if (/输入验证码|輸入驗證碼|提交验证码|提交驗證碼|此临时验证码|enter\s*verification\s*code|submit\s*code|信用卡|credit\s*card/i.test(bodyText)) {
          return JSON.stringify({ state: 'skipped_otp', message: '检测到验证码或敏感卡片，已跳过自动填充' });
        }
        if (window.__museCredSubmitted === true) {
          return JSON.stringify({ state: 'submitting', message: '正在提交凭证…' });
        }

        const isVis = (el) => {
          if (!el || !el.isConnected || el.hidden) return false;
          try {
            const cs = getComputedStyle(el);
            if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) <= 0.05) return false;
          } catch (_) { return false; }
          return true;
        };

        const inputs = Array.from(document.querySelectorAll('input')).filter((i) => !i.disabled && !i.readOnly && isVis(i));
        const passInput = inputs.find((i) => (i.type || '').toLowerCase() === 'password');
        if (!passInput) {
          if (/正在加载|loading/i.test(bodyText) || inputs.length === 0) {
            return JSON.stringify({ state: 'loading', message: '正在加载凭证表单…' });
          }
          return JSON.stringify({ state: 'waiting', message: '未找到密码输入框' });
        }

        const textInputs = inputs.filter((i) => {
          const t = (i.type || 'text').toLowerCase();
          return i !== passInput && (t === 'text' || t === 'email' || t === 'tel' || t === 'url' || t === '');
        });
        const userInput =
          textInputs.find((i) => /账号|帳號|邮箱|信箱|用户|用戶|username|email|account|login/i.test((i.getAttribute('aria-label') || '') + ' ' + (i.placeholder || '') + ' ' + (i.name || '')))
          || textInputs[0]
          || null;

        const checkboxes = Array.from(document.querySelectorAll('input[type="checkbox"]')).filter((c) => !c.disabled && isVis(c));
        const saveCheckbox = checkboxes.find((cb) => {
          let lbl = cb.closest('label');
          if (!lbl && cb.id) { try { lbl = document.querySelector(`label[for="${CSS.escape(cb.id)}"]`); } catch (_) {} }
          const txt = ((lbl && lbl.textContent) || (cb.parentElement && cb.parentElement.textContent) || '').trim();
          return /安全凭证|安全存储|安全憑證|安全儲存|secure\s*credentials|save\s*to\s*secure/i.test(txt);
        }) || (checkboxes.length === 1 ? checkboxes[0] : null);

        const setReactValue = (input, val) => {
          try { input.focus({ preventScroll: true }); } catch (_) {}
          const prevVal = input.value;
          const proto = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
          if (proto && typeof proto.set === 'function') {
            proto.set.call(input, val);
          } else {
            input.value = val;
          }
          try {
            if (input._valueTracker && typeof input._valueTracker.setValue === 'function') {
              input._valueTracker.setValue(prevVal);
            }
          } catch (_) {}
          try {
            input.dispatchEvent(new InputEvent('input', { bubbles: true, cancelable: true, inputType: 'insertText', data: val }));
          } catch (_) {
            input.dispatchEvent(new Event('input', { bubbles: true }));
          }
          input.dispatchEvent(new Event('change', { bubbles: true }));
          try { input.blur(); } catch (_) {}
        };

        const targetUser = \#(userJson);
        const targetPass = \#(passJson);
        const wantSave = \#(saveFlag);
        const wantSubmit = \#(submitFlag);

        if (userInput && targetUser && userInput.value !== targetUser) {
          setReactValue(userInput, targetUser);
        }
        if (targetPass && passInput.value !== targetPass) {
          setReactValue(passInput, targetPass);
        }
        if (saveCheckbox && Boolean(saveCheckbox.checked) !== wantSave) {
          saveCheckbox.click();
        }

        if (!wantSubmit) {
          window.__museCredFilledOnly = true;
          return JSON.stringify({ state: 'filled_only', message: '已自动填入账号和密码，请确认后点击提交' });
        }

        const SUBMIT_RE = /^(?:保存并继续|儲存並繼續|继续但不保存|繼續但不儲存|保存凭证|儲存憑證|使用一次|save\s*and\s*continue|continue\s*without\s*saving|save\s*credentials|use\s*once)$/i;
        const buttons = Array.from(document.querySelectorAll('button, [role="button"]')).filter((b) => isVis(b));
        const submitBtn =
          buttons.find((b) => (b.getAttribute('type') || '').toLowerCase() === 'submit')
          || buttons.find((b) => SUBMIT_RE.test(((b.innerText || b.textContent || '') + '').replace(/\s+/g, ' ').trim()));

        const userReady = !userInput || !targetUser || userInput.value === targetUser;
        const passReady = Boolean(targetPass) && passInput.value === targetPass;
        if (userReady && passReady && submitBtn && !submitBtn.disabled && submitBtn.getAttribute('aria-disabled') !== 'true') {
          window.__museCredSubmitted = true;
          try {
            const r = submitBtn.getBoundingClientRect();
            const cx = Math.round(r.left + r.width / 2);
            const cy = Math.round(r.top + r.height / 2);
            const base = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0 };
            if (typeof PointerEvent === 'function') {
              submitBtn.dispatchEvent(new PointerEvent('pointerdown', { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 1 }));
            }
            submitBtn.dispatchEvent(new MouseEvent('mousedown', { ...base, buttons: 1 }));
            if (typeof PointerEvent === 'function') {
              submitBtn.dispatchEvent(new PointerEvent('pointerup', { ...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, buttons: 0 }));
            }
            submitBtn.dispatchEvent(new MouseEvent('mouseup', { ...base, buttons: 0 }));
          } catch (_) {}
          submitBtn.click();
          return JSON.stringify({ state: 'submitting', message: '已点击提交安全存储表单' });
        }

        return JSON.stringify({ state: 'filled_waiting_btn', message: '已填好账号密码，等待提交按钮激活' });
      } catch (e) {
        return JSON.stringify({ state: 'error', message: String(e && e.message || e || 'autofill_error') });
      }
    })();
    """#
  }
}
