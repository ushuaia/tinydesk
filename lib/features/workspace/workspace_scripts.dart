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

/// Reports a mid-session login expiry: a `/api/...` 401 after the page has
/// already seen a successful `/api` response. Startup/unauthenticated 401s
/// are ignored because the Dart auth probe handles initial pairing.
const workspacePageHealthScript = r'''
    (function(){
      if (window.__tdHealthInstalled) return;
      window.__tdHealthInstalled = true;

      function post(state) {
        try {
          TinyDeskPage.postMessage(JSON.stringify({state: state, href: location.href}));
        } catch (e) {}
      }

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

/// Injected at document start on macOS so opencode 2.7's Rune canvas UI lays
/// its session timeline out across the full window width.
///
/// opencode 2.7 compiles its timeline widths into app_bg.wasm as a small
/// constant table (Focused 440, Comfortable 696, Wide 952, inner width after
/// the 24px sides). We patch the Wide entry to a value larger than any screen
/// before the wasm is compiled, and select opencode's "wide" setting. The
/// scripts below stay as the fallback when a future build changes the table
/// (opencode then keeps its normal 1000px Wide layout instead of breaking).
const workspaceWideLayoutWasmPatchScript = r'''
(function () {
  if (window.__tdWideLayoutWasmPatch) return;
  window.__tdWideLayoutWasmPatch = true;

  try {
    var settingsKey = 'opencode.global.dat:settings.v3';
    var raw = localStorage.getItem(settingsKey);
    var settings = raw ? JSON.parse(raw) : {};
    if (settings && typeof settings === 'object') {
      if (!settings.general || typeof settings.general !== 'object') {
        settings.general = {};
      }
      if (settings.general.timelineWidth !== 'wide') {
        settings.general.timelineWidth = 'wide';
        localStorage.setItem(settingsKey, JSON.stringify(settings));
      }
    }
  } catch (e) {}

  // Little-endian f32 values: 440.0, 696.0, 952.0 (Focused/Comfortable/Wide).
  var WIDE_0 = 0x43dc0000;
  var WIDE_1 = 0x442e0000;
  var WIDE_2 = 0x446e0000;
  var FULL_WIDTH = 0x47c35000; // 100000.0f

  function patchBytes(bytes) {
    if (!bytes || bytes.byteLength < 12) return false;
    if ((bytes.byteOffset % 4) === 0) {
      var words = new Uint32Array(
        bytes.buffer,
        bytes.byteOffset,
        Math.floor(bytes.byteLength / 4)
      );
      for (var i = 0; i + 2 < words.length; i++) {
        if (words[i] === WIDE_0 && words[i + 1] === WIDE_1 && words[i + 2] === WIDE_2) {
          words[i + 2] = FULL_WIDTH;
          return true;
        }
      }
    }
    // Unaligned fallback: byte scan for the same table.
    for (var j = 0; j + 12 <= bytes.byteLength; j++) {
      if (bytes[j] === 0x00 && bytes[j + 1] === 0x00 && bytes[j + 2] === 0xdc && bytes[j + 3] === 0x43 &&
          bytes[j + 4] === 0x00 && bytes[j + 5] === 0x00 && bytes[j + 6] === 0x2e && bytes[j + 7] === 0x44 &&
          bytes[j + 8] === 0x00 && bytes[j + 9] === 0x00 && bytes[j + 10] === 0x6e && bytes[j + 11] === 0x44) {
        bytes[j + 8] = 0x00;
        bytes[j + 9] = 0x50;
        bytes[j + 10] = 0xc3;
        bytes[j + 11] = 0x47;
        return true;
      }
    }
    return false;
  }

  function patchBufferSource(source) {
    if (!source) return source;
    if (typeof WebAssembly !== 'undefined' && source instanceof WebAssembly.Module) return source;
    if (typeof Response !== 'undefined' && source instanceof Response) return source;
    var bytes = null;
    if (source instanceof ArrayBuffer) {
      bytes = new Uint8Array(source);
    } else if (ArrayBuffer.isView(source)) {
      bytes = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    }
    if (!bytes) return source;
    var copy = new Uint8Array(bytes.byteLength);
    copy.set(bytes);
    return patchBytes(copy) ? copy : source;
  }

  function patchResponse(response) {
    if (!response || typeof response.arrayBuffer !== 'function' || !response.ok) {
      return response;
    }
    var url = String(response.url || '');
    if (url && url.indexOf('app_bg.wasm') === -1) return response;
    return response.arrayBuffer().then(function (buffer) {
      var bytes = new Uint8Array(buffer);
      patchBytes(bytes);
      var headers = new Headers(response.headers);
      if (bytes[0] === 0x00 && bytes[1] === 0x61 && bytes[2] === 0x73 && bytes[3] === 0x6d) {
        headers.set('Content-Type', 'application/wasm');
      }
      return new Response(bytes, {
        status: response.status,
        statusText: response.statusText,
        headers: headers
      });
    });
  }

  function patchStreamingSource(source) {
    if (source && typeof source.then === 'function') {
      return source.then(patchResponse);
    }
    return patchResponse(source);
  }

  function wrapStreaming(name) {
    var original = WebAssembly[name];
    if (typeof original !== 'function') return;
    WebAssembly[name] = function (source) {
      var args = Array.prototype.slice.call(arguments);
      args[0] = patchStreamingSource(source);
      return original.apply(this, args);
    };
  }

  function wrapBuffer(name) {
    var original = WebAssembly[name];
    if (typeof original !== 'function') return;
    WebAssembly[name] = function (source) {
      var args = Array.prototype.slice.call(arguments);
      args[0] = patchBufferSource(source);
      return original.apply(this, args);
    };
  }

  try {
    wrapStreaming('compileStreaming');
    wrapStreaming('instantiateStreaming');
    wrapBuffer('compile');
    wrapBuffer('instantiate');
  } catch (e) {}
})();
''';

/// Desktop windows are wide enough that the web UI's centered max-width
/// layout wastes space. Mobile keeps its own layout.
///
/// opencode 2.6 (DOM UI): inject CSS overriding the centered max-width grid.
/// opencode 2.7+ (Rune canvas UI): CSS cannot reach the canvas layout; use
/// opencode's own "wide" Timeline width setting (the document-start wasm
/// patch above widens that setting to the full pane).
const workspaceWideLayoutScript = r'''
(function () {
  try {
    var settingsKey = 'opencode.global.dat:settings.v3';
    var raw = localStorage.getItem(settingsKey);
    if (raw) {
      var settings = JSON.parse(raw);
      if (settings && typeof settings === 'object') {
        if (!settings.general || typeof settings.general !== 'object') {
          settings.general = {};
        }
        if (settings.general.timelineWidth !== 'wide') {
          settings.general.timelineWidth = 'wide';
          localStorage.setItem(settingsKey, JSON.stringify(settings));
          location.reload();
          return;
        }
      }
    }
  } catch (e) {}

  function apply() {
    if (document.getElementById('oc-wide-layout')) return;
    var style = document.createElement('style');
    style.id = 'oc-wide-layout';
    style.textContent = [
      'html, body { max-width: none !important; width: 100% !important; }',
      '#root { max-width: none !important; width: 100% !important; }',
      'main { max-width: none !important; width: 100% !important; }',
      // opencode 2.6 uses a fixed 280px + 720px grid; let the content column grow.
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

/// Version-tolerant opencode authentication probe.
///
/// Legacy opencode (2.6) authenticates page requests with a session cookie;
/// newer versions (2.7+) keep a bearer token in localStorage/sessionStorage
/// and use it as an `Authorization: Basic opencode:<token>` header. The probe
/// first tries the cookie, then tries token-like values found in page storage
/// (without depending on exact storage key names), and reports the result via
/// the [TinyDeskPage] channel.
String opencodeAuthProbeScript(int id) => r'''
(function () {
  var probeId = __ID__;
  function post(ok, token) {
    try {
      TinyDeskPage.postMessage(JSON.stringify({
        state: 'authprobe',
        id: probeId,
        ok: !!ok,
        token: typeof token === 'string' && token ? token : null
      }));
    } catch (e) {
      try {
        TinyDeskPage.postMessage(JSON.stringify({
          state: 'authprobe', id: probeId, ok: false
        }));
      } catch (e2) {}
    }
  }
  function stop(body) {
    try { if (body && body.cancel) body.cancel(); } catch (e) {}
  }
  async function checkAuth(headers) {
    try {
      var res = await fetch('/api/session?limit=1', {
        method: 'GET',
        credentials: 'same-origin',
        cache: 'no-store',
        headers: headers || {}
      });
      var ok = !!(res && res.ok);
      if (res) stop(res.body);
      return ok;
    } catch (e) {
      return false;
    }
  }
  function collectTokens() {
    var strict = [];
    var looseList = [];
    function add(list, token) {
      if (typeof token !== 'string') return;
      var value = token.trim();
      if (value.length < 8 || value.length > 512) return;
      if (list.indexOf(value) === -1) list.push(value);
    }
    function walk(value, depth, loose) {
      if (depth > 5 || value == null) return;
      if (typeof value === 'string') {
        var trimmed = value.trim();
        if (!trimmed) return;
        if (/^\d+\.[A-Za-z0-9_-]{8,}$/.test(trimmed)) {
          add(strict, trimmed);
          return;
        }
        if (trimmed.charAt(0) === '{' || trimmed.charAt(0) === '[') {
          try {
            walk(JSON.parse(trimmed), depth + 1, loose);
            return;
          } catch (e) {}
        }
        if (loose && /^[A-Za-z0-9._~+\/=-]+$/.test(trimmed)) {
          add(looseList, trimmed);
        }
        return;
      }
      if (typeof value === 'object') {
        for (var key in value) {
          if (Object.prototype.hasOwnProperty.call(value, key)) {
            walk(value[key], depth + 1, loose);
          }
        }
      }
    }
    function priority(key) {
      var lower = String(key || '').toLowerCase();
      if (lower.indexOf('opencode-rune.signin') !== -1) return 0;
      if (lower.indexOf('session-token') !== -1) return 1;
      if (lower.indexOf('rune') !== -1) return 2;
      return 3;
    }
    function scanStorage(store) {
      try {
        var entries = [];
        for (var i = 0; i < store.length; i++) {
          var key = store.key(i);
          entries.push({key: key, value: store.getItem(key)});
        }
        entries.sort(function (a, b) {
          return priority(a.key) - priority(b.key);
        });
        for (var j = 0; j < entries.length; j++) {
          var entry = entries[j];
          if (entry.value == null) continue;
          var lower = String(entry.key || '').toLowerCase();
          var loose = lower.indexOf('rune') !== -1 ||
              lower.indexOf('signin') !== -1 ||
              lower.indexOf('token') !== -1;
          walk(entry.value, 0, loose);
        }
      } catch (e) {}
    }
    try { scanStorage(window.localStorage); } catch (e) {}
    try { scanStorage(window.sessionStorage); } catch (e) {}
    var result = strict.slice();
    for (var k = 0; k < looseList.length; k++) {
      if (result.indexOf(looseList[k]) === -1) result.push(looseList[k]);
    }
    return result;
  }
  async function run() {
    if (await checkAuth(null)) { post(true, null); return; }
    var tokens = collectTokens();
    var seen = {};
    var tried = 0;
    for (var i = 0; i < tokens.length && tried < 12; i++) {
      var token = tokens[i];
      if (seen[token]) continue;
      seen[token] = true;
      tried++;
      var headers = { Authorization: 'Basic ' + btoa('opencode:' + token) };
      if (await checkAuth(headers)) { post(true, token); return; }
    }
    post(false, null);
  }
  async function run() {
    if (await checkAuth(null)) { post(true, null); return; }
    var tokens = collectTokens();
    var seen = {};
    var tried = 0;
    for (var i = 0; i < tokens.length && tried < 8; i++) {
      var token = tokens[i];
      if (seen[token]) continue;
      seen[token] = true;
      tried++;
      var headers = { Authorization: 'Basic ' + btoa('opencode:' + token) };
      if (await checkAuth(headers)) { post(true, token); return; }
    }
    post(false, null);
  }
  run().catch(function () { post(false, null); });
})();
'''.replaceAll('__ID__', '$id');
