export interface WebConversationItem {
  idx: number;
  title: string;
  meta: string;
  active: boolean;
}

export interface WebUiStateSnapshot {
  title: string;
  activeId?: string;
  loggedIn: boolean;
  inSettings: boolean;
  hasOverlay?: boolean;
  conversations: Array<WebConversationItem>;
}

/**
 * Runs via ArkWeb `javaScriptOnDocumentStart` BEFORE Antigravity's main.js executes:
 * 1) Disables decorative 120fps WebGL background/glow shaders so idle phone CPU
 *    drops from ~180% down to ~1% (keeps 2D canvas 100% intact for PDF/image rendering).
 * 2) Forces prefers-reduced-motion to skip decorative particles/animations.
 * 3) Initializes navigator.onLine safely before Redux initialState reads it under VPN.
 */
export const AGY_PREINIT_POWER_SAVER_JS: string = `
(function() {
  if (window.__ohosPreInitDone) return;
  window.__ohosPreInitDone = true;
  if (typeof window.__ohosNetOnline !== 'boolean') {
    window.__ohosNetOnline = true;
  }
  try {
    const origGetContext = HTMLCanvasElement.prototype.getContext;
    HTMLCanvasElement.prototype.getContext = function(type, attrs) {
      if (type === 'webgl' || type === 'webgl2' || type === 'experimental-webgl') {
        return null;
      }
      return origGetContext.call(this, type, attrs);
    };
  } catch (_e) {}
  try {
    const origMatchMedia = window.matchMedia;
    if (typeof origMatchMedia === 'function') {
      window.matchMedia = function(query) {
        if (typeof query === 'string' && query.indexOf('prefers-reduced-motion') !== -1) {
          return {
            matches: true,
            media: query,
            onchange: null,
            addListener: function() {},
            removeListener: function() {},
            addEventListener: function() {},
            removeEventListener: function() {},
            dispatchEvent: function() { return false; }
          };
        }
        return origMatchMedia.call(window, query);
      };
    }
  } catch (_e) {}
  try {
    const navProto = Object.getPrototypeOf(navigator);
    const origDesc = Object.getOwnPropertyDescriptor(navProto, 'onLine') || Object.getOwnPropertyDescriptor(navigator, 'onLine');
    Object.defineProperty(navigator, 'onLine', {
      configurable: true,
      get: function() {
        if (window.__ohosNetOnline === true) return true;
        if (window.__ohosNetOnline === false) return false;
        if (origDesc && typeof origDesc.get === 'function') {
          return !!origDesc.get.call(navigator);
        }
        return true;
      }
    });
  } catch (_e) {}
})();
`;

export const AGY_TAKEOVER_BOOTSTRAP_JS: string = `
(function() {
  if (window.__ohosAgyInitialized && window.__ohosAgy && window.__ohosAgy.applyLayout) {
    window.__ohosAgy.applyLayout(true);
    return;
  }
  window.__ohosAgyTakeover = true;
  window.__ohosAgyFontScale = 100;
  window.__ohosPageActive = true;
  if (typeof window.__ohosAgyDark !== 'boolean') {
    window.__ohosAgyDark = true;
  }
  if (typeof window.__ohosNetOnline !== 'boolean') {
    window.__ohosNetOnline = true;
  }
  window.__ohosLastUserTapMs = 0;
  window.__ohosLastButtonTapMs = 0;

  const STYLE_ID = 'ohos-agy-hds-takeover-css';

  // ---- 1. Network online state sync (reflects live HarmonyOS NetConnection state) ----
  try {
    const navProto = Object.getPrototypeOf(navigator);
    const origDesc = Object.getOwnPropertyDescriptor(navProto, 'onLine') || Object.getOwnPropertyDescriptor(navigator, 'onLine');
    Object.defineProperty(navigator, 'onLine', {
      configurable: true,
      get: function() {
        if (window.__ohosNetOnline === true) return true;
        if (window.__ohosNetOnline === false) return false;
        if (origDesc && typeof origDesc.get === 'function') {
          return !!origDesc.get.call(navigator);
        }
        return true;
      }
    });
  } catch (_e) {}

  // ---- 2. Smart editable-input keyboard guard (blocks auto-focus & empty-area taps, allows modals & continuous typing) ----
  const EDITABLE_SELECTOR = 'input, textarea, select, [contenteditable=""], [contenteditable="true"], [contenteditable="plaintext-only"], [role="textbox"]';

  function isEditableEl(el) {
    if (!el || el.nodeType !== 1) return false;
    const tag = el.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return true;
    if (el.isContentEditable) return true;
    const ce = el.getAttribute && el.getAttribute('contenteditable');
    if (ce === '' || ce === 'true' || ce === 'plaintext-only') return true;
    return el.getAttribute && el.getAttribute('role') === 'textbox';
  }

  function isInsideEditableTarget(node) {
    if (!node) return false;
    const el = node.nodeType === 1 ? node : node.parentElement;
    if (!el) return false;
    if (isEditableEl(el)) return true;
    if (typeof el.closest === 'function' && el.closest(EDITABLE_SELECTOR)) return true;
    if (typeof el.closest === 'function' && el.closest('button, [role="button"], a')) return false;
    let cur = el;
    for (let d = 0; d < 4 && cur && cur !== document.body && cur.id !== 'root'; d++) {
      if (typeof cur.querySelector === 'function' && cur.querySelector(EDITABLE_SELECTOR)) {
        const r = cur.getBoundingClientRect();
        if (r.height > 0 && r.height <= 240) {
          return true;
        }
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function notifyNativeEditableTap(allowed) {
    try {
      if (window.__ohosAgyBridge && typeof window.__ohosAgyBridge.setEditableTap === 'function') {
        window.__ohosAgyBridge.setEditableTap(!!allowed);
      }
    } catch (_e) {}
  }

  function isFocusAllowed(el) {
    const now = Date.now();
    // 1. Direct tap inside editable input within 3s, or already actively editing this element
    if ((now - (window.__ohosLastUserTapMs || 0)) <= 3000) return true;
    if (document.activeElement && isEditableEl(document.activeElement) && document.activeElement === el) return true;
    // 2. User tapped a button (e.g. Search / Edit / Rename / Add MCP) that opened a dialog/modal input within 700ms
    if ((now - (window.__ohosLastButtonTapMs || 0)) <= 700) {
      if (el && typeof el.closest === 'function' &&
          (el.closest('[role="dialog"]') || el.closest('[data-radix-portal]') ||
           el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
        return true;
      }
    }
    return false;
  }

  const onPointerInteraction = function(e) {
    const target = e.target;
    if (isInsideEditableTarget(target)) {
      window.__ohosLastUserTapMs = Date.now();
      notifyNativeEditableTap(true);
    } else if (target && target.nodeType === 1 && typeof target.closest === 'function' &&
               target.closest('button, [role="button"]')) {
      window.__ohosLastButtonTapMs = Date.now();
      window.__ohosLastUserTapMs = 0;
      notifyNativeEditableTap(false);
    } else {
      window.__ohosLastUserTapMs = 0;
      window.__ohosLastButtonTapMs = 0;
      notifyNativeEditableTap(false);
    }
  };
  window.addEventListener('touchstart', onPointerInteraction, { capture: true, passive: true });
  window.addEventListener('pointerdown', onPointerInteraction, { capture: true, passive: true });
  window.addEventListener('mousedown', onPointerInteraction, { capture: true, passive: true });

  const onActiveTyping = function() {
    if (isInsideEditableTarget(document.activeElement)) {
      window.__ohosLastUserTapMs = Date.now();
      notifyNativeEditableTap(true);
    }
  };
  window.addEventListener('keydown', onActiveTyping, { capture: true, passive: true });
  window.addEventListener('beforeinput', onActiveTyping, { capture: true, passive: true });
  window.addEventListener('input', onActiveTyping, { capture: true, passive: true });
  window.addEventListener('compositionstart', onActiveTyping, { capture: true, passive: true });
  window.addEventListener('compositionupdate', onActiveTyping, { capture: true, passive: true });

  if (!HTMLElement.prototype.__ohosFocusPatched) {
    const origFocus = HTMLElement.prototype.focus;
    HTMLElement.prototype.focus = function(options) {
      if (isEditableEl(this) && !isFocusAllowed(this)) {
        return;
      }
      if (isEditableEl(this) && isFocusAllowed(this)) {
        window.__ohosLastUserTapMs = Date.now();
        notifyNativeEditableTap(true);
      }
      return origFocus.call(this, options);
    };
    HTMLElement.prototype.__ohosFocusPatched = true;
  }

  document.addEventListener('focusin', function(e) {
    const t = e.target;
    if (isEditableEl(t)) {
      if (isFocusAllowed(t)) {
        window.__ohosLastUserTapMs = Date.now();
        notifyNativeEditableTap(true);
      } else {
        notifyNativeEditableTap(false);
        try { t.blur(); } catch (_e) {}
      }
    }
  }, true);

  // ---- 3. Seamless Light / Dark HarmonyOS Palette + Full-Bleed Chat Layout ----
  function buildThemeCssVars(isDark) {
    if (isDark) {
      return \`
        color-scheme: dark !important;
        --background: #0B0C0E !important;
        --body-background: #0B0C0E !important;
        --content: #0B0C0E !important;
        --shell: #0B0C0E !important;
        --sidebar: #121418 !important;
        --sidebar-secondary: #171A21 !important;
        --sidebar-muted: #1D212B !important;
        --card: #171A21 !important;
        --glass: #171A21 !important;
        --secondary: #1D212B !important;
        --muted: #15181F !important;
        --foreground: #F2F4F8 !important;
        --secondary-foreground: #C8CED9 !important;
        --muted-foreground: #9AA0AC !important;
        --placeholder: #6E7685 !important;
        --primary: #4C8DF6 !important;
        --primary-foreground: #FFFFFF !important;
        --link: #6EA8FE !important;
        --code-foreground: #A8C7FA !important;
        --border: rgba(255, 255, 255, 0.11) !important;
        --card-border: rgba(255, 255, 255, 0.09) !important;
        --glass-border: rgba(255, 255, 255, 0.09) !important;
        --onyx-frame: #15181F !important;
        --onyx-well: #121418 !important;
        --onyx-raised: #171A21 !important;
        --onyx-selected: rgba(76, 141, 246, 0.18) !important;
        --onyx-key: #1D212B !important;
        --home-glow: transparent !important;
      \`;
    }
    return \`
      color-scheme: light !important;
      --background: #F5F7FA !important;
      --body-background: #F5F7FA !important;
      --content: #F5F7FA !important;
      --shell: #F5F7FA !important;
      --sidebar: #FFFFFF !important;
      --sidebar-secondary: #F0F3F8 !important;
      --sidebar-muted: #E8ECF2 !important;
      --card: #FFFFFF !important;
      --glass: #FFFFFF !important;
      --secondary: #EEF1F6 !important;
      --muted: #E9EDF3 !important;
      --foreground: #182431 !important;
      --secondary-foreground: #3B4754 !important;
      --muted-foreground: #667382 !important;
      --placeholder: #8D98A6 !important;
      --primary: #0A59F7 !important;
      --primary-foreground: #FFFFFF !important;
      --link: #0A59F7 !important;
      --code-foreground: #1E3A5F !important;
      --border: rgba(24, 36, 49, 0.10) !important;
      --card-border: rgba(24, 36, 49, 0.08) !important;
      --glass-border: rgba(24, 36, 49, 0.08) !important;
      --onyx-frame: #E9EDF3 !important;
      --onyx-well: #EEF1F6 !important;
      --onyx-raised: #FFFFFF !important;
      --onyx-selected: rgba(10, 89, 247, 0.12) !important;
      --onyx-key: #FFFFFF !important;
      --home-glow: transparent !important;
    \`;
  }

  function applyThemeClasses() {
    const isDark = !!window.__ohosAgyDark;
    const html = document.documentElement;
    if (html) {
      const targetScheme = isDark ? 'dark' : 'light';
      if (html.style.colorScheme !== targetScheme) html.style.colorScheme = targetScheme;
      if (html.classList.contains('dark') !== isDark) html.classList.toggle('dark', isDark);
      if (html.classList.contains('light') !== !isDark) html.classList.toggle('light', !isDark);
      if (html.getAttribute('data-theme') !== targetScheme) html.setAttribute('data-theme', targetScheme);
    }
    const body = document.body;
    if (body) {
      if (body.classList.contains('dark') !== isDark) body.classList.toggle('dark', isDark);
      if (body.classList.contains('dark-theme') !== isDark) body.classList.toggle('dark-theme', isDark);
      if (body.classList.contains('theme-dark') !== isDark) body.classList.toggle('theme-dark', isDark);
      if (body.classList.contains('theme-light') !== !isDark) body.classList.toggle('theme-light', !isDark);
    }
  }

  let lastStyleText = '';
  function ensureStyle() {
    const host = document.head || document.documentElement;
    if (!host) return;
    let el = document.getElementById(STYLE_ID);
    if (!el) {
      el = document.createElement('style');
      el.id = STYLE_ID;
      host.appendChild(el);
      lastStyleText = '';
    }
    const scale = window.__ohosAgyFontScale || 100;
    const isDark = !!window.__ohosAgyDark;
    const pageBg = isDark ? '#0B0C0E' : '#F5F7FA';
    const textFg = isDark ? '#F2F4F8' : '#182431';
    const themeVars = buildThemeCssVars(isDark);

    let cssText = '';
    if (!window.__ohosAgyTakeover) {
      cssText = \`
        :root, html, body { \${themeVars} }
        html, body { background: \${pageBg} !important; color: \${textFg} !important; font-size: \${scale}%; }
      \`;
    } else {
      cssText = \`
      :root, html, body {
        \${themeVars}
      }
      html, body, #root {
        background: \${pageBg} !important;
        color: \${textFg} !important;
        overflow-x: hidden !important;
        max-width: 100vw !important;
        font-size: \${scale}% !important;
        margin: 0 !important;
        padding: 0 !important;
      }
      .ohos-hide-topbar,
      [data-testid="mobile-title-bar"],
      [data-main-content-header],
      [data-titlebar-row],
      [data-testid="pane-title-bar"] {
        position: fixed !important;
        top: -9999px !important;
        left: -9999px !important;
        height: 0 !important;
        min-height: 0 !important;
        max-height: 0 !important;
        overflow: hidden !important;
        opacity: 0 !important;
        pointer-events: none !important;
      }
      .ohos-hide-sidebar {
        position: fixed !important;
        top: 0 !important;
        left: -9999px !important;
        width: 280px !important;
        min-width: 280px !important;
        max-width: 280px !important;
        height: 100vh !important;
        visibility: hidden !important;
        pointer-events: none !important;
      }
      body.ohos-silent-sidebar [role="dialog"],
      body.ohos-silent-sidebar [data-radix-portal],
      body.ohos-silent-sidebar [data-testid="conversation-list-sidebar"] {
        opacity: 0 !important;
        transition: none !important;
        animation: none !important;
      }
      .ohos-main-chat-pane,
      .ohos-fullbleed-frame,
      [data-main-content-body] {
        width: 100vw !important;
        max-width: 100vw !important;
        min-width: 0 !important;
        flex: 1 1 100% !important;
        margin: 0 !important;
        padding: 0 !important;
        border: none !important;
        border-radius: 0 !important;
        box-shadow: none !important;
        background: \${pageBg} !important;
      }
      [data-side-panel-focus-scope="true"] {
        width: 100vw !important;
        max-width: 100vw !important;
        left: 0 !important;
        right: 0 !important;
        border-radius: 0 !important;
        border: none !important;
      }
      [data-testid="onboarding-brand-glow"],
      [data-testid="voice-speaking-glow"],
      canvas.pointer-events-none {
        display: none !important;
      }
      pre, code {
        max-width: 100% !important;
      }
      h1, h2 {
        word-break: break-word !important;
      }
    \`;
    }
    if (cssText !== lastStyleText) {
      lastStyleText = cssText;
      el.textContent = cssText;
    }
    applyThemeClasses();
  }

  // O(1) login screen check — NEVER calls document.body.innerText!
  function isOnLoginScreen() {
    if (document.querySelector('[data-testid="conversation-list-sidebar"]') ||
        document.querySelector('[data-testid="sidebar-toggle"]') ||
        document.querySelector('[data-main-content-body]')) {
      return false;
    }
    const btns = document.querySelectorAll('button, a');
    for (let i = 0; i < btns.length && i < 12; i++) {
      const t = btns[i].textContent || '';
      if (t.includes('Continue with Google') || t.includes('Sign in')) {
        return true;
      }
    }
    return false;
  }

  function findSidebarWrapper() {
    const sb = document.querySelector('[data-testid="conversation-list-sidebar"]');
    if (!sb) return null;
    if (sb.closest('[role="dialog"]')) return null;
    // Fast path if already tagged
    const tagged = sb.closest('.ohos-hide-sidebar');
    if (tagged) return tagged;
    let node = sb;
    for (let depth = 0; depth < 8 && node && node.parentElement; depth++) {
      const parent = node.parentElement;
      if (parent === document.body || parent.id === 'root') break;
      const pStyle = window.getComputedStyle(parent);
      const isRow = pStyle.display.includes('flex') && pStyle.flexDirection.startsWith('row');
      if (isRow && parent.children.length >= 2) {
        const rect = node.getBoundingClientRect();
        if (rect.width < window.innerWidth * 0.7 || node.classList.contains('ohos-hide-sidebar')) {
          return node;
        }
      }
      node = parent;
    }
    return sb.parentElement;
  }

  function findTopHeaderBar() {
    const mtb = document.querySelector('[data-testid="mobile-title-bar"]') ||
      document.querySelector('[data-main-content-header]') ||
      document.querySelector('[data-titlebar-row]');
    if (mtb) return mtb;
    const existing = document.querySelector('.ohos-hide-topbar');
    if (existing) return existing;
    const seed = document.querySelector('[aria-label="Open Search"]') ||
      document.querySelector('[data-testid="sidebar-toggle"]');
    if (!seed) return null;
    let bar = seed;
    for (let depth = 0; depth < 10 && bar.parentElement; depth++) {
      const p = bar.parentElement;
      if (p === document.body || p.id === 'root') break;
      const r = p.getBoundingClientRect();
      if (r.height > 0 && r.height <= 64 && r.top >= -4 && r.top < 64) {
        bar = p;
      } else {
        break;
      }
    }
    return bar;
  }

  function clearTakeoverClasses() {
    document.querySelectorAll('.ohos-hide-sidebar').forEach(e => e.classList.remove('ohos-hide-sidebar'));
    document.querySelectorAll('.ohos-hide-topbar').forEach(e => e.classList.remove('ohos-hide-topbar'));
    document.querySelectorAll('.ohos-main-chat-pane').forEach(e => e.classList.remove('ohos-main-chat-pane'));
    document.querySelectorAll('.ohos-fullbleed-frame').forEach(e => e.classList.remove('ohos-fullbleed-frame'));
  }

  function stripAutoFocus() {
    const els = document.querySelectorAll('[autofocus]');
    for (let i = 0; i < els.length; i++) {
      els[i].removeAttribute('autofocus');
    }
  }

  function expandChatFrameFullBleed() {
    const bodyPane = document.querySelector('[data-main-content-body]');
    if (!bodyPane) return;
    if (bodyPane.dataset.ohosFullbleedApplied === '1') return;
    let cur = bodyPane.parentElement;
    for (let d = 0; d < 4 && cur && cur !== document.body && cur.id !== 'root'; d++) {
      if (!cur.classList.contains('ohos-fullbleed-frame')) {
        const st = window.getComputedStyle(cur);
        if (parseFloat(st.borderRadius) > 0 || parseFloat(st.paddingLeft) > 0 || parseFloat(st.marginLeft) > 0 || st.borderWidth !== '0px') {
          cur.classList.add('ohos-fullbleed-frame');
        }
      }
      cur = cur.parentElement;
    }
    const firstChild = bodyPane.firstElementChild;
    if (firstChild && firstChild.tagName === 'DIV' && !firstChild.classList.contains('ohos-fullbleed-frame')) {
      const r = firstChild.getBoundingClientRect();
      if (r.width > window.innerWidth * 0.7 && r.height > window.innerHeight * 0.5) {
        firstChild.classList.add('ohos-fullbleed-frame');
      }
    }
    bodyPane.dataset.ohosFullbleedApplied = '1';
  }

  function applyLayout(force) {
    if (!window.__ohosPageActive && !force) return;
    ensureStyle();
    stripAutoFocus();
    if (!window.__ohosAgyTakeover) {
      clearTakeoverClasses();
      return;
    }
    if (isOnLoginScreen()) {
      clearTakeoverClasses();
      return;
    }

    const sbWrap = findSidebarWrapper();
    if (sbWrap && !sbWrap.classList.contains('ohos-hide-sidebar')) {
      sbWrap.classList.add('ohos-hide-sidebar');
      const parent = sbWrap.parentElement;
      if (parent) {
        for (let i = 0; i < parent.children.length; i++) {
          const sib = parent.children[i];
          if (sib === sbWrap) continue;
          const r = sib.getBoundingClientRect();
          if (r.width > 0 && r.width <= 12) {
            sib.classList.add('ohos-hide-sidebar');
          } else {
            sib.classList.add('ohos-main-chat-pane');
          }
        }
      }
    }

    const topBar = findTopHeaderBar();
    if (topBar && !topBar.classList.contains('ohos-hide-topbar')) {
      topBar.classList.add('ohos-hide-topbar');
    }

    const sbToggle = document.querySelector('[data-testid="sidebar-toggle"]');
    if (sbToggle && !sbToggle.closest('.ohos-hide-topbar')) {
      let row = sbToggle;
      for (let d = 0; d < 5 && row.parentElement; d++) {
        const p = row.parentElement;
        if (p === document.body || p.id === 'root') break;
        const r = p.getBoundingClientRect();
        if (r.height > 0 && r.height <= 56 && r.top >= -4 && r.top < 64) {
          row = p;
        } else {
          break;
        }
      }
      row.classList.add('ohos-hide-topbar');
    }

    expandChatFrameFullBleed();
  }

  // ---- 4. Lightweight state sync (no expensive DOM scraping during streaming) ----
  let lastPushJson = '';
  function syncToNative(forcePush) {
    if (!window.__ohosPageActive && !forcePush) return;
    try {
      let activeTitle = 'Antigravity';
      const titleBar = document.querySelector('[data-testid="pane-title-bar"] h1, [data-testid="pane-title-bar"] [title], [data-testid="mobile-title-bar"] span');
      if (titleBar) {
        const t = (titleBar.textContent || '').trim();
        if (t && t.length > 0 && t.length <= 48 && t !== 'Antigravity CLI') {
          activeTitle = t;
        }
      }
      const loggedIn = !!document.querySelector('[data-testid="conversation-list-sidebar"]') ||
        !!document.querySelector('[data-testid="sidebar-toggle"]') ||
        !!document.querySelector('[data-main-content-body]');
      const inSettings = !!document.querySelector('[data-testid="settings-sidebar"]');
      const hasDialog = !!document.querySelector('[role="dialog"], [data-radix-popper-content-wrapper]') &&
        !(document.body && document.body.classList.contains('ohos-silent-sidebar'));
      const auxEl = document.querySelector('[data-side-panel-focus-scope="true"]');
      const hasAux = !!auxEl && auxEl.getBoundingClientRect().width > 10;
      const pathname = window.location.pathname || '';
      const activeId = pathname.startsWith('/c/')
        ? decodeURIComponent(pathname.slice(3).split('/')[0] || '')
        : '';
      const payload = JSON.stringify({
        title: inSettings ? '设置' : activeTitle,
        activeId: activeId,
        loggedIn: loggedIn,
        inSettings: inSettings,
        hasOverlay: inSettings || hasDialog || hasAux,
        conversations: []
      });
      if (forcePush || payload !== lastPushJson) {
        lastPushJson = payload;
        if (window.__ohosAgyBridge && typeof window.__ohosAgyBridge.onStateUpdate === 'function') {
          window.__ohosAgyBridge.onStateUpdate(payload);
        }
      }
    } catch (_e) {}
  }

  let silentBusy = false;
  function withSilentSidebar(callback) {
    const existing = document.querySelector('[data-testid="conversation-list-sidebar"]');
    if (existing) {
      callback(existing, false);
      return true;
    }
    if (silentBusy) return false;
    const toggleBtn = document.querySelector('[data-testid="sidebar-toggle"]');
    if (!toggleBtn) return false;
    silentBusy = true;
    document.body && document.body.classList.add('ohos-silent-sidebar');
    try { toggleBtn.click(); } catch (_e) {}
    setTimeout(() => {
      let didClose = false;
      try {
        const sb = document.querySelector('[data-testid="conversation-list-sidebar"]');
        if (sb) {
          didClose = !!callback(sb, true);
        }
      } catch (_e) {}
      if (!didClose) {
        try {
          const btn2 = document.querySelector('[data-testid="sidebar-toggle"]');
          if (btn2 && document.querySelector('[data-testid="conversation-list-sidebar"]')) {
            btn2.click();
          } else {
            window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
          }
        } catch (_e) {}
      }
      setTimeout(() => {
        document.body && document.body.classList.remove('ohos-silent-sidebar');
        silentBusy = false;
      }, 120);
    }, 240);
    return true;
  }

  function clickFirst(selectors) {
    for (let i = 0; i < selectors.length; i++) {
      const el = document.querySelector(selectors[i]);
      if (el) {
        el.click();
        return true;
      }
    }
    return false;
  }

  let layoutTimer = null;
  let periodicTimer = null;
  let observersAttached = false;

  function scheduleUpdate() {
    if (!window.__ohosPageActive) return;
    if (layoutTimer !== null) return;
    layoutTimer = setTimeout(() => {
      layoutTimer = null;
      applyLayout(false);
      syncToNative(false);
    }, 800);
  }

  const bodyClassObs = new MutationObserver(() => {
    if (window.__ohosPageActive) applyThemeClasses();
  });
  const domObs = new MutationObserver(scheduleUpdate);

  function attachObservers() {
    if (observersAttached || !document.body) return;
    observersAttached = true;
    bodyClassObs.observe(document.body, { attributes: true, attributeFilter: ['class'] });
    domObs.observe(document.body, { childList: true, subtree: true });
    if (periodicTimer === null) {
      periodicTimer = setInterval(() => {
        if (!window.__ohosPageActive) return;
        syncToNative(false);
      }, 12000);
    }
  }

  function detachObservers() {
    if (layoutTimer !== null) {
      clearTimeout(layoutTimer);
      layoutTimer = null;
    }
    if (periodicTimer !== null) {
      clearInterval(periodicTimer);
      periodicTimer = null;
    }
    if (observersAttached) {
      bodyClassObs.disconnect();
      domObs.disconnect();
      observersAttached = false;
    }
  }

  window.__ohosAgy = {
    applyLayout,
    syncToNative,
    setActive: function(active) {
      window.__ohosPageActive = !!active;
      if (window.__ohosPageActive) {
        attachObservers();
        applyLayout(true);
        syncToNative(false);
      } else {
        detachObservers();
      }
    },
    setTheme: function(isDark) {
      window.__ohosAgyDark = !!isDark;
      ensureStyle();
    },
    setNetworkOnline: function(online) {
      const prev = window.__ohosNetOnline;
      window.__ohosNetOnline = !!online;
      if (online && prev !== true) {
        try { window.dispatchEvent(new Event('online')); } catch (_e) {}
      } else if (!online && prev !== false) {
        try { window.dispatchEvent(new Event('offline')); } catch (_e) {}
      }
    },
    blurActive: function() {
      window.__ohosLastUserTapMs = 0;
      window.__ohosLastButtonTapMs = 0;
      notifyNativeEditableTap(false);
      try {
        if (document.activeElement && typeof document.activeElement.blur === 'function') {
          document.activeElement.blur();
        }
      } catch (_e) {}
    },
    setTakeoverMode: function(enabled) {
      window.__ohosAgyTakeover = !!enabled;
      const bodyPane = document.querySelector('[data-main-content-body]');
      if (bodyPane) delete bodyPane.dataset.ohosFullbleedApplied;
      applyLayout(true);
    },
    setFontScale: function(pct) {
      window.__ohosAgyFontScale = pct || 100;
      ensureStyle();
    },
    handleBackPress: function() {
      // 1. Dismiss any open modal dialog / popover
      const dialog = document.querySelector('[role="dialog"], [data-radix-popper-content-wrapper]');
      if (dialog && !document.body.classList.contains('ohos-silent-sidebar')) {
        const closeBtn = dialog.querySelector('button[aria-label*="Close"], button[aria-label*="关闭"], [data-testid*="close"]');
        if (closeBtn) {
          closeBtn.click();
        } else {
          window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
          document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
        }
        return true;
      }
      // 2. Collapse open Aux Side Panel
      const auxPanel = document.querySelector('[data-side-panel-focus-scope="true"]');
      if (auxPanel) {
        const rect = auxPanel.getBoundingClientRect();
        if (rect.width > 10 && rect.height > 10) {
          return window.__ohosAgy.toggleRightPanel();
        }
      }
      // 3. Exit Antigravity in-web Settings page
      if (document.querySelector('[data-testid="settings-sidebar"]')) {
        window.history.back();
        setTimeout(() => syncToNative(true), 250);
        return true;
      }
      return false;
    },
    openConversationById: function(cascadeId) {
      if (!cascadeId) return false;
      const themeParam = window.__ohosAgyDark ? 'dark' : 'light';
      const targetUrl = '/c/' + encodeURIComponent(cascadeId) + '?defaultThemeMode=system&hostTheme=' + themeParam;
      const nextIdx = ((window.history.state && window.history.state.__TSR_index) || 0) + 1;
      const nextKey = Math.random().toString(36).slice(2, 10);
      const state = { __TSR_index: nextIdx, key: nextKey, __TSR_key: nextKey };
      try {
        window.history.pushState(state, '', targetUrl);
        window.dispatchEvent(new PopStateEvent('popstate', { state: state }));
        setTimeout(() => {
          const stillOnHome = !!document.querySelector('[data-testid="welcome-screen"]');
          if (stillOnHome && window.location.pathname.startsWith('/c/')) {
            window.location.assign(targetUrl);
          } else {
            syncToNative(true);
          }
        }, 450);
        return true;
      } catch (_e) {
        window.location.assign(targetUrl);
        return true;
      }
    },
    newChat: function() {
      const themeParam = window.__ohosAgyDark ? 'dark' : 'light';
      const targetUrl = '/?defaultThemeMode=system&hostTheme=' + themeParam;
      const nextIdx = ((window.history.state && window.history.state.__TSR_index) || 0) + 1;
      const nextKey = Math.random().toString(36).slice(2, 10);
      const state = { __TSR_index: nextIdx, key: nextKey, __TSR_key: nextKey };
      try {
        window.history.pushState(state, '', targetUrl);
        window.dispatchEvent(new PopStateEvent('popstate', { state: state }));
      } catch (_e) {
        window.location.assign(targetUrl);
      }
      setTimeout(() => syncToNative(true), 300);
      return true;
    },
    openSearch: function() {
      window.__ohosLastButtonTapMs = Date.now();
      const ok = clickFirst([
        '[data-testid="mobile-search-conversations"]',
        '[aria-label="Open Search"]',
        '[aria-label="Search"]'
      ]);
      if (!ok) {
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'k', ctrlKey: true, bubbles: true }));
      }
      return true;
    },
    openSettings: function() {
      const ok = clickFirst([
        '[data-testid="mobile-open-settings"]',
        '[data-testid="settings-button"]',
        '[data-testid="rc-open-settings"]'
      ]);
      if (!ok) {
        withSilentSidebar(() => {
          const btn = document.querySelector('[data-testid="settings-button"]');
          if (btn) { btn.click(); return true; }
          return false;
        });
      }
      setTimeout(() => syncToNative(true), 350);
      return true;
    },
    toggleRightPanel: function() {
      if (clickFirst([
        '[data-testid="mobile-toggle-aux-sidebar"]',
        '[data-testid="toggle-aux-sidebar"]'
      ])) {
        return true;
      }
      const btns = document.querySelectorAll('button');
      for (let i = 0; i < btns.length; i++) {
        const b = btns[i];
        const tid = b.getAttribute('data-testid') || '';
        if (tid === 'sidebar-toggle') continue;
        const txt = (b.textContent || '') + ' ' + (b.getAttribute('aria-label') || '');
        if (txt.includes('dock_to_left') || txt.includes('dock_to_bottom') ||
            /aux|side panel|panel|面板|侧边栏|产物/i.test(txt)) {
          b.click();
          return true;
        }
      }
      return false;
    }
  };

  window.addEventListener('popstate', () => {
    setTimeout(() => {
      applyLayout(false);
      syncToNative(true);
    }, 200);
  });

  const startObserver = () => {
    applyLayout(true);
    syncToNative(false);
    attachObservers();
  };

  window.__ohosAgyInitialized = true;
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', startObserver);
  } else {
    startObserver();
  }
})();
`;
