// WebView-injected scripts for the embedded opencode workspace.
//
// Kept apart from the widget so the screen reads as layout/auth logic; these
// strings run inside the WebView (page health bridge, IME guard, layout fix,
// language sync).
library;

/// 避免进入会话时自动弹出输入法。
///
/// 只处理「页面自动聚焦」：用户主动点过输入框后不再 blur。
/// SPA 切换会话时重置标记，再尝试收起一次。
const workspaceKeyboardBridgeScript = r'''
(function () {
  if (window.__ocKeyboardBridge) return;
  window.__ocKeyboardBridge = true;

  var userInteracted = false;
  var lastHref = location.href;

  var originalFocus = HTMLElement.prototype.focus;
  HTMLElement.prototype.focus = function () {
    if (!userInteracted && this.isContentEditable) {
      return;
    }
    return originalFocus.apply(this, arguments);
  };

  document.addEventListener('pointerdown', function (e) {
    var target = e.target;
    if (target && (target.isContentEditable || target.tagName === 'TEXTAREA' || target.tagName === 'INPUT')) {
      userInteracted = true;
    }
  }, true);

  function blurActive() {
    if (userInteracted) return;
    var el = document.activeElement;
    if (el && (el.isContentEditable || el.tagName === 'TEXTAREA' || el.tagName === 'INPUT')) {
      el.blur();
    }
  }

  function checkRoute() {
    if (location.href === lastHref) return;
    lastHref = location.href;
    userInteracted = false;
    setTimeout(blurActive, 0);
  }

  new MutationObserver(checkRoute).observe(document.body, {
    childList: true,
    subtree: true
  });
  setInterval(checkRoute, 400);
  setTimeout(blurActive, 0);
})();
''';

/// Stops the SPA from treating the Enter that commits a CJK IME
/// composition as a submit. The IME still commits; the key event is only
/// kept away from the page's handlers.
const workspaceImeGuardScript = r'''
(function () {
  if (window.__ocImeGuard) return;
  window.__ocImeGuard = true;

  var composing = false;
  var lastCompositionEnd = 0;

  window.addEventListener('compositionstart', function () {
    composing = true;
  }, true);

  window.addEventListener('compositionend', function () {
    composing = false;
    lastCompositionEnd = Date.now();
  }, true);

  window.addEventListener('keydown', function (e) {
    var isEnter = e.key === 'Enter' || e.keyCode === 13;
    if (!isEnter) return;
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    var imeEnter = composing || e.isComposing === true || e.keyCode === 229 ||
        (Date.now() - lastCompositionEnd) < 80;
    if (!imeEnter) return;
    // Keep the IME commit but hide the key from submit handlers.
    e.stopImmediatePropagation();
  }, true);
})();
''';

/// Reports two things:
/// 1. the single-use pairing error page, and
/// 2. a mid-session session expiry: a `/api/...` 401 *after* the page has
///    already seen a successful `/api` response. That distinction keeps
///    startup/pairing 401s from being mistaken for an expired login.
const workspacePageHealthScript = r'''
    (function(){
      if (window.__tdHealthInstalled) return;
      window.__tdHealthInstalled = true;

      function post(state) {
        try {
          TinyDeskPage.postMessage(JSON.stringify({state: state, href: location.href}));
        } catch (e) {}
      }

      function checkPage() {
        try {
          var path = location.pathname || '';
          if (path.indexOf('/auth/connect') === 0) {
            var text = (document.body && document.body.innerText || '')
              .replace(/\s+/g, ' ');
            if (/expired or already used/i.test(text)) post('pairerror');
            return;
          }
          var body = document.body;
          if (body && (body.innerText || '').replace(/\s+/g, '').length > 0) {
            post('ok');
          }
        } catch (e) {}
      }
      setTimeout(checkPage, 1500);
      setInterval(checkPage, 5000);

      var sawApiOk = false;
      var reportedExpired = false;
      function isApi(url) {
        return String(url || '').indexOf('/api/') !== -1;
      }
      function observe(url, status) {
        if (reportedExpired || !isApi(url)) return;
        if (status >= 200 && status < 300) {
          sawApiOk = true;
          return;
        }
        if (status === 401 && sawApiOk) {
          reportedExpired = true;
          post('unauthorized');
        }
      }

      try {
        if (window.fetch && !window.fetch.__tdWrapped) {
          var origFetch = window.fetch;
          var wrappedFetch = function(input, init) {
            var url = typeof input === 'string'
              ? input
              : (input && input.url) || '';
            return origFetch.call(this, input, init).then(function(res) {
              try { observe(url, res && res.status); } catch (e) {}
              return res;
            });
          };
          wrappedFetch.__tdWrapped = true;
          window.fetch = wrappedFetch;
        }
      } catch (e) {}

      try {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this.__tdUrl = url;
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          var xhr = this;
          if (!xhr.__tdListen) {
            xhr.__tdListen = true;
            xhr.addEventListener('loadend', function() {
              try { observe(xhr.__tdUrl, xhr.status); } catch (e) {}
            });
          }
          return origSend.apply(this, arguments);
        };
      } catch (e) {}
    })();
''';

/// Desktop windows are wide enough that the web UI's centered max-width
/// layout wastes space. Mobile keeps its own layout.
const workspaceWideLayoutScript = r'''
(function () {
  function apply() {
    if (document.getElementById('oc-wide-layout')) return;
    var style = document.createElement('style');
    style.id = 'oc-wide-layout';
    style.textContent = [
      'html, body { max-width: none !important; width: 100% !important; }',
      '#root { max-width: none !important; width: 100% !important; }',
      'main { max-width: none !important; width: 100% !important; }',
      // opencode uses a fixed 280px + 720px grid; let the content column grow.
      // Keep this scoped so session rows keep their own internal flex layout.
      '.scroll-view__viewport > .grid { max-width: none !important; width: 100% !important; margin-left: 0 !important; margin-right: 0 !important; grid-template-columns: 280px minmax(0, 1fr) !important; }',
      '.scroll-view__viewport section { max-width: none !important; width: 100% !important; }',
      '[class*="max-w-"] { max-width: none !important; }',
      '[class*="mx-auto"] { margin-left: 0 !important; margin-right: 0 !important; }'
    ].join('\n');
    document.head.appendChild(style);
  }

  apply();
  // The SPA may replace the head while routing; re-apply defensively.
  setInterval(apply, 2000);
})();
''';

/// Keeps the embedded opencode web UI in the app language. opencode
/// reads its own locale from localStorage
/// (`opencode.global.dat:language`, a `{"locale":"xx"}` JSON). Write it
/// before use and on switches; the reload inside the script happens
/// only when the stored locale differs.
String workspaceLanguageScript(String code) =>
    """
    (function(){
      var target = '$code';
      try {
        var raw = localStorage.getItem('opencode.global.dat:language');
        var current = raw ? (JSON.parse(raw).locale || null) : null;
        if (current !== target) {
          localStorage.setItem('opencode.global.dat:language', JSON.stringify({locale: target}));
          location.reload();
        }
      } catch (e) {}
    })();
""";
