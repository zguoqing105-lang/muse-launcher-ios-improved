import Foundation

/// Active + passive weekly-quota probing for ordinary (non-workgroup) accounts.
///
/// muse.ai has no public usage API; the settings dialog reads subscription
/// data (percentUsed / resetsAt / topupLabel / usageLabel) through a Next.js
/// server action (`fetchSubscriptionAction`). Two complementary strategies:
/// 1. Passive spy (document start): wrap fetch/XHR and scan same-origin
///    responses for subscription fields whenever the page itself loads them.
/// 2. Active probe (on demand): scan storage + DOM text, then discover the
///    server-action ID from page chunks and POST it like the settings dialog.
/// Everything is guarded; failure simply reports nothing ("not checked").
public enum QuotaProbeHelper {

    public static let messageHandlerName = "museQuota"
    public static let selectionHandlerName = "museSelection"

    /// Shared field extractor used by both scripts. Emits a normalized JSON
    /// object to the native bridge only when a plausible percent is found.
    private static let extractorJS = """
    function __museQuotaExtract(text){
      try{
        if(!text || text.length > 400000) return null;
        if(text.indexOf('percentUsed') < 0 && text.indexOf('quotaStatus') < 0) return null;
        function num(re){ var m = text.match(re); return m ? parseFloat(m[1]) : null; }
        function str(re){ var m = text.match(re); return m ? m[1] : ''; }
        var pct = num(/\\\\?"percentUsed\\\\?"\\s*:\\s*(-?\\d+(?:\\.\\d+)?)/);
        if(pct === null || pct < 0 || pct > 100) return null;
        var resets = num(/\\\\?"resetsAt\\\\?"\\s*:\\s*(\\d{10,13})/);
        var topup = num(/\\\\?"topupBalance\\\\?"\\s*:\\s*(-?\\d+(?:\\.\\d+)?)/);
        return {
          percentUsed: Math.round(pct),
          resetsAtMs: resets ? (resets < 100000000000 ? resets * 1000 : resets) : 0,
          topupBalance: topup === null ? -1 : Math.round(topup),
          quotaStatus: str(/\\\\?"quotaStatus\\\\?"\\s*:\\s*\\\\?"([^"\\\\]{0,40})/),
          tier: str(/\\\\?"tier\\\\?"\\s*:\\s*\\\\?"([^"\\\\]{0,40})/),
          usageLabel: str(/\\\\?"usageLabel\\\\?"\\s*:\\s*\\\\?"([^"\\\\]{0,80})/),
          topupLabel: str(/\\\\?"topupLabel\\\\?"\\s*:\\s*\\\\?"([^"\\\\]{0,80})/)
        };
      }catch(e){ return null; }
    }
    function __museQuotaDiag(stage, detail){
      try{
        if(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.museQuota){
          window.webkit.messageHandlers.museQuota.postMessage(JSON.stringify({diag: stage + (detail ? (':' + detail) : '')}));
        }
      }catch(e){}
    }
    function __museQuotaPost(obj){
      try{
        if(obj && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.museQuota){
          window.webkit.messageHandlers.museQuota.postMessage(JSON.stringify(obj));
        }
      }catch(e){}
    }
    """

    /// Document-start spy: wraps fetch/XHR before page code runs and scans
    /// same-origin responses for subscription fields. Read-only; original
    /// responses are returned untouched (clone before reading).
    public static func buildEarlyQuotaSpyScript() -> String {
        """
        (function(){try{
          // Quota data only ever comes from muse.ai itself; never wrap
          // fetch/XHR on external pages opened inside an account web view.
          var host = (location.hostname || '').toLowerCase();
          if(host !== 'muse.ai' && host.slice(-8) !== '.muse.ai') return;
          if(window.__museQuotaSpyInstalled) return;
          window.__museQuotaSpyInstalled = true;
          \(extractorJS)
          if(typeof window.fetch === 'function' && !window.fetch.__museQuotaWrapped){
            var origFetch = window.fetch;
            var wrappedFetch = function(input, init){
              var p = origFetch.apply(this, arguments);
              try{
                p.then(function(resp){
                  try{
                    // Only clone small same-origin JSON/text responses.
                    // Cloning every fetch would buffer streaming chat replies
                    // and media in memory before the size check could run.
                    var ct = '';
                    var len = -1;
                    try{
                      ct = (resp.headers.get('content-type') || '').toLowerCase();
                      len = parseInt(resp.headers.get('content-length') || '-1', 10);
                    }catch(e){}
                    var sameOrigin = true;
                    try{ sameOrigin = new URL(resp.url, location.href).origin === location.origin; }catch(e){}
                    // Subscription replies are text/x-component, usually
                    // chunked with NO content-length, so requiring a declared
                    // length (previous version) filtered out every real reply.
                    // Instead: clone and stream-read with a hard 400KB cap,
                    // cancelling the clone past the cap. The original response
                    // is untouched; chat streams (event-stream) are skipped.
                    var smallText = ct.indexOf('json') >= 0 || ct.indexOf('x-component') >= 0 || ct.indexOf('text/plain') === 0;
                    if(resp && resp.ok && resp.clone && sameOrigin && smallText && (len < 0 || len <= 400000)){
                      var clone = resp.clone();
                      if(clone.body && clone.body.getReader){
                        var reader = clone.body.getReader();
                        var chunks = []; var total = 0;
                        var pump = function(){
                          reader.read().then(function(r){
                            if(r.done){
                              try{
                                var t = new TextDecoder().decode(
                                  chunks.reduce(function(a,c){ var n=new Uint8Array(a.length+c.length); n.set(a); n.set(c,a.length); return n; }, new Uint8Array(0)));
                                var o = __museQuotaExtract(t);
                                if(o) __museQuotaPost(o);
                              }catch(e){}
                              return;
                            }
                            total += r.value.length;
                            if(total > 400000){ try{ reader.cancel(); }catch(e){} return; }
                            chunks.push(r.value);
                            pump();
                          }).catch(function(){});
                        };
                        pump();
                      } else {
                        clone.text().then(function(t){
                          var o = __museQuotaExtract(t);
                          if(o) __museQuotaPost(o);
                        }).catch(function(){});
                      }
                    }
                  }catch(e){}
                }).catch(function(){});
              }catch(e){}
              return p;
            };
            wrappedFetch.__museQuotaWrapped = true;
            window.fetch = wrappedFetch;
          }
          if(window.XMLHttpRequest && !window.XMLHttpRequest.__museQuotaWrapped){
            var origOpen = window.XMLHttpRequest.prototype.open;
            var origSend = window.XMLHttpRequest.prototype.send;
            window.XMLHttpRequest.prototype.open = function(){
              this.__museQuotaUrl = arguments[1] || '';
              return origOpen.apply(this, arguments);
            };
            window.XMLHttpRequest.prototype.send = function(){
              try{
                this.addEventListener('load', function(){
                  try{
                    // Same limits as fetch: same-origin, small JSON/text only.
                    // Check headers before touching responseText.
                    var ct = '';
                    var len = -1;
                    try{
                      ct = (this.getResponseHeader('content-type') || '').toLowerCase();
                      len = parseInt(this.getResponseHeader('content-length') || '-1', 10);
                    }catch(e){}
                    var sameOrigin = true;
                    try{ sameOrigin = new URL(this.responseURL || this.__museQuotaUrl, location.href).origin === location.origin; }catch(e){}
                    var smallText = ct.indexOf('json') >= 0 || ct.indexOf('x-component') >= 0 || ct.indexOf('text/plain') === 0;
                    if(!sameOrigin || !smallText || len > 400000) return;
                    var t = this.responseText;
                    if(typeof t === 'string'){
                      var o = __museQuotaExtract(t);
                      if(o) __museQuotaPost(o);
                    }
                  }catch(e){}
                });
              }catch(e){}
              return origSend.apply(this, arguments);
            };
            window.XMLHttpRequest.__museQuotaWrapped = true;
          }
        }catch(e){}})();
        """
    }

    /// On-demand active probe. Tries, in order: storage scan, then Next.js
    /// server-action discovery + POST (settings-dialog style). Whole-page
    /// DOM text is deliberately not scanned: chat content mentioning a
    /// percentage would be mistaken for weekly quota.
    /// Posts at most one result; silence means "not checked".
    public static func buildActiveProbeScript() -> String {
        """
        (function(){try{
          var host = (location.hostname || '').toLowerCase();
          if(host !== 'muse.ai' && host.slice(-8) !== '.muse.ai') return;
          \(extractorJS)
          __museQuotaDiag('probe-start', location.pathname);
          // 1) Storage scan (some builds cache subscription state locally).
          try{
            var stores = [window.localStorage, window.sessionStorage];
            for(var s = 0; s < stores.length; s++){
              var st = stores[s]; if(!st) continue;
              for(var i = 0; i < Math.min(st.length, 200); i++){
                var k = st.key(i);
                if(k === '__museQuotaActionId') continue;
                var o = __museQuotaExtract(st.getItem(k) || '');
                if(o){ __museQuotaDiag('storage-hit'); __museQuotaPost(o); return; }
              }
            }
          }catch(e){}
          // 2) Server action. Verified protocol (public captures): POST /
          // with Next-Action header and body [{"includeAgreement":false}];
          // body [] is rejected. Reply is text/x-component containing
          // percentUsed/resetsAt. The action ID lives in the lazily loaded
          // Settings chunk, NOT in the initial page scripts, so discovery
          // must follow chunk references level by level.
          function postAction(id){
            var bodies = ['[{"includeAgreement":false}]', '[]'];
            function attempt(n){
              return fetch('/', {
                method: 'POST',
                credentials: 'include',
                headers: {
                  'Next-Action': id,
                  'Content-Type': 'text/plain;charset=UTF-8',
                  'Accept': 'text/x-component'
                },
                body: bodies[n]
              }).then(function(r){
                return r.text().then(function(t){ return {status: r.status, text: t || ''}; });
              }).then(function(res){
                var o = __museQuotaExtract(res.text);
                __museQuotaDiag('post', res.status + (o ? '-ok' : '-noquota'));
                if(o){
                  try{ window.__museQuotaActionId = id; localStorage.setItem('__museQuotaActionId', id); }catch(e){}
                  __museQuotaPost(o);
                  return true;
                }
                if(n + 1 < bodies.length && res.status >= 400 && res.status < 500) return attempt(n + 1);
                return false;
              }).catch(function(e){ __museQuotaDiag('post-error', String(e).slice(0, 60)); return false; });
            }
            return attempt(0);
          }
          function findActionId(t){
            // Precise: createServerReference("<hex>", ..., "fetchSubscriptionAction")
            var m = t.match(/createServerReference\\(\\s*"([a-f0-9]{40,})"[\\s\\S]{0,200}?"fetchSubscriptionAction"/);
            if(m) return m[1];
            // Loose fallback: hex id near the exact export name, excluding Plans.
            var pos = 0;
            while(true){
              pos = t.indexOf('fetchSubscriptionAction', pos);
              if(pos < 0) return '';
              var around = t.substring(Math.max(0, pos - 500), pos + 60);
              var ids = around.match(/[a-f0-9]{40,}/g);
              if(ids && ids.length) return ids[ids.length - 1];
              pos += 10;
            }
          }
          function chunkUrlsIn(t, base){
            var out = [];
            var re = /_next\\/static\\/[A-Za-z0-9_\\/.%-]+\\.js/g;
            var m;
            while((m = re.exec(t)) !== null && out.length < 64){
              out.push(location.origin + '/' + m[0]);
            }
            // Loader rows list bare chunk paths like static/chunks/xxx.js
            var re2 = /static\\/chunks\\/[A-Za-z0-9_\\/.%-]+\\.js/g;
            while((m = re2.exec(t)) !== null && out.length < 64){
              out.push(location.origin + '/_next/' + m[0]);
            }
            return out;
          }
          var seen = {};
          var fetched = 0;
          function discover(levelUrls, level){
            var urls = [];
            for(var i = 0; i < levelUrls.length; i++){
              var u = levelUrls[i];
              if(u && !seen[u] && fetched + urls.length < 96){ seen[u] = true; urls.push(u); }
            }
            if(!urls.length){ __museQuotaDiag('discover-exhausted', 'level' + level); return; }
            var idx = 0;
            var nextLevel = [];
            function nextBatch(){
              if(idx >= urls.length){
                __museQuotaDiag('discover-level-done', level + '/' + fetched);
                if(level < 3 && nextLevel.length) discover(nextLevel, level + 1);
                else __museQuotaDiag('discover-failed');
                return;
              }
              var batch = urls.slice(idx, idx + 8);
              idx += 8;
              fetched += batch.length;
              Promise.all(batch.map(function(u){
                return fetch(u, {credentials: 'omit'})
                  .then(function(r){ return r.ok ? r.text() : ''; })
                  .catch(function(){ return ''; });
              })).then(function(texts){
                for(var k = 0; k < texts.length; k++){
                  var t = texts[k] || '';
                  if(!t) continue;
                  if(t.indexOf('fetchSubscriptionAction') >= 0){
                    var id = findActionId(t);
                    if(id){
                      __museQuotaDiag('discover-found', 'level' + level);
                      postAction(id).then(function(ok){ if(!ok) nextBatch(); });
                      return;
                    }
                  }
                  // Prioritize chunks that reference Settings (lazy loader),
                  // then any other referenced chunks.
                  var refs = chunkUrlsIn(t);
                  if(t.indexOf('Settings') >= 0){
                    nextLevel = refs.concat(nextLevel);
                  } else {
                    nextLevel = nextLevel.concat(refs);
                  }
                }
                nextBatch();
              }).catch(function(){ nextBatch(); });
            }
            nextBatch();
          }
          function startDiscovery(){
            var urls = [];
            try{
              var scripts = document.querySelectorAll('script[src]');
              for(var i = 0; i < scripts.length; i++){
                var src = scripts[i].src || '';
                if(src.indexOf('_next/static') >= 0) urls.push(src);
              }
              var links = document.querySelectorAll('link[href]');
              for(var j = 0; j < links.length; j++){
                var href = links[j].href || '';
                if(href.indexOf('_next/static') >= 0 && href.indexOf('.js') >= 0) urls.push(href);
              }
            }catch(e){}
            __museQuotaDiag('discover-start', String(urls.length));
            discover(urls.slice(0, 64), 0);
          }
          var cachedId = '';
          try{ cachedId = window.__museQuotaActionId || localStorage.getItem('__museQuotaActionId') || ''; }catch(e){}
          if(cachedId){
            postAction(cachedId).then(function(ok){
              if(!ok){
                try{ localStorage.removeItem('__museQuotaActionId'); }catch(e){}
                startDiscovery();
              }
            });
          } else {
            startDiscovery();
          }
        }catch(e){ try{ __museQuotaDiag('probe-error', String(e).slice(0, 60)); }catch(_){} }})();
        """
    }

    /// Selection bridge: reports selected text to native so a copy button can
    /// be shown even when the page suppresses the system edit menu.
    /// Also neutralizes page `contextmenu` preventDefault handlers registered
    /// after this script by dropping contextmenu listeners entirely.
    public static func buildSelectionBridgeScript() -> String {
        """
        (function(){try{
          if(window.__museSelectionBridgeInstalled) return;
          window.__museSelectionBridgeInstalled = true;
          // Pages that preventDefault() contextmenu kill the iOS edit menu.
          // Drop contextmenu listener registration (document-start, before page code).
          try{
            var origAdd = EventTarget.prototype.addEventListener;
            EventTarget.prototype.addEventListener = function(type){
              if(type === 'contextmenu') return;
              return origAdd.apply(this, arguments);
            };
          }catch(e){}
          var lastSent = '';
          var timer = null;
          document.addEventListener('selectionchange', function(){
            try{
              if(timer) clearTimeout(timer);
              timer = setTimeout(function(){
                try{
                  var sel = window.getSelection ? window.getSelection() : null;
                  var text = sel ? String(sel.toString() || '') : '';
                  if(text === lastSent) return;
                  lastSent = text;
                  if(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.museSelection){
                    // Send the selection verbatim, untruncated.
                    window.webkit.messageHandlers.museSelection.postMessage(
                      JSON.stringify({text: text}));
                  }
                }catch(e){}
              }, 180);
            }catch(e){}
          }, true);
        }catch(e){}})();
        """
    }
}
