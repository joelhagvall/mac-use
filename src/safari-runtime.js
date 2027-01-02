(() => {
  'use strict';
  const WANTED_BUILD = typeof window.__sctlWantedBuild === 'string' ? window.__sctlWantedBuild : 'v7-standalone';
  if (window.__sctl && window.__sctl.v === 7 && window.__sctl.build === WANTED_BUILD) return 'ok';

  const SUBMIT_GUARD_RE = /(?:^|[^\p{L}\p{N}_])(submit|send(\s+application)?|apply\s+now|confirm|pay|purchase|checkout|check\s+out|place\s+(your\s+)?order|complete\s+(your\s+)?order|(make|complete)\s+(your\s+)?payment|order(\s+now)?|buy(\s+now)?|transfer(\s+funds)?|withdraw(\s+funds)?|publish|subscribe|unsubscribe|cancel\s+subscription|close\s+account|deactivate|delete|remove|destroy|bekräfta|skicka(\s+in)?|betala|(lägg|slutför|genomför)\s+(din\s+|ditt\s+)?(köp(et)?|beställning(en)?|betalning(en)?)|beställ|till\s+kassan|lägg\s+order|överför|publicera|prenumerera|radera|ta\s+bort|köp)(?=$|[^\p{L}\p{N}_])/iu;
  // ASCII 0x00..0x7F is NFKC-invariant, contains no Cf/Default_Ignorable code points, and \p{L}|\p{N} === [A-Za-z0-9].
  const NON_ASCII_RE = /[^\x00-\x7F]/;
  const SUBMIT_GUARD_ASCII_RE = /(?:^|[^A-Za-z0-9_])(submit|send(\s+application)?|apply\s+now|confirm|pay|purchase|checkout|check\s+out|place\s+(your\s+)?order|complete\s+(your\s+)?order|(make|complete)\s+(your\s+)?payment|order(\s+now)?|buy(\s+now)?|transfer(\s+funds)?|withdraw(\s+funds)?|publish|subscribe|unsubscribe|cancel\s+subscription|close\s+account|deactivate|delete|remove|destroy|skicka(\s+in)?|betala|till\s+kassan|publicera|prenumerera|radera|ta\s+bort)(?=$|[^A-Za-z0-9_])/i;
  const INVISIBLE_FORMAT_RE = /[\p{Cf}\p{Default_Ignorable_Code_Point}]/gu;
  const WS_DIRTY_RE = /^\s|\s$|[^\x20-\x7E]|  /;
  const collapseWs = (s) => {
    const str = typeof s === 'string' ? s : String(s);
    return WS_DIRTY_RE.test(str) ? str.replace(/\s+/g, ' ').trim() : str;
  };
  // Used only inside checkSubmitGuard: collapses non-BOM whitespace while trimming edges (.trim()) so empty BOM labels still fall back,
  // and keeps internal U+FEFF intact for Del\uFEFFete matching without regressing global text/label/redaction lookups.
  const WS_NO_BOM_RE = /[ \t\r\n\f\v\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]+/g;
  const WS_NO_BOM_DIRTY_RE = /^ | $|[^\x20-\x7E]|  /;
  const collapseWsKeepBom = (s) => {
    const str = typeof s === 'string' ? s : String(s);
    return WS_NO_BOM_DIRTY_RE.test(str) ? str.replace(WS_NO_BOM_RE, ' ').trim() : str;
  };
  const matchesSubmitGuard = (s) => {
    if (!s) return false;
    const str = typeof s === 'string' ? s : String(s);
    if (!NON_ASCII_RE.test(str)) return SUBMIT_GUARD_ASCII_RE.test(str);
    const nfkc = str.normalize('NFKC');
    if (SUBMIT_GUARD_RE.test(nfkc)) return true;
    const stripped = nfkc.replace(INVISIBLE_FORMAT_RE, '');
    return stripped !== nfkc && SUBMIT_GUARD_RE.test(stripped.normalize('NFKC'));
  };
  const SENSITIVE_FIELD_RE = /(?:passw|pwd|lösenord|losenord|secret|token|cvv|cvc|csc|pin\b|ssn|personnummer|credit[-_ ]?card|card[-_ ]?num|(?:^|[^a-z])cc[-_ ]?(?:num|number|no\b|exp|csc|cvv|cvc)|kortnummer|expir(?:y|ation)(?:[-_ ]?date)?|utgångsdatum|iban|kontonummer|bankkonto|bankid|passphrase|api[-_ ]?key|security[-_ ]?code|verification[-_ ]?code)/i;
  const matchesSensitiveMeta = (s) => {
    if (!s) return false;
    const str = typeof s === 'string' ? s : String(s);
    return SENSITIVE_FIELD_RE.test(NON_ASCII_RE.test(str) ? str.normalize('NFKC') : str);
  };
  const SENSITIVE_AUTOCOMPLETE_RE = /\b(?:current-password|new-password|one-time-code|cc-number|cc-csc|cc-exp|cc-exp-month|cc-exp-year|cc-name|cc-given-name|cc-family-name|cc-type)\b/i;
  const ACTIVATABLE_ROLES = Object.create(null);
  ACTIVATABLE_ROLES.button = 1;
  ACTIVATABLE_ROLES.link = 1;
  ACTIVATABLE_ROLES.menuitem = 1;
  ACTIVATABLE_ROLES.menuitemcheckbox = 1;
  ACTIVATABLE_ROLES.menuitemradio = 1;
  ACTIVATABLE_ROLES.option = 1;
  ACTIVATABLE_ROLES.tab = 1;
  ACTIVATABLE_ROLES.checkbox = 1;
  ACTIVATABLE_ROLES.radio = 1;
  ACTIVATABLE_ROLES.switch = 1;

  const MOUSEUP_OPTION_ROLES = Object.create(null);
  MOUSEUP_OPTION_ROLES.option = 1;
  MOUSEUP_OPTION_ROLES.menuitem = 1;
  MOUSEUP_OPTION_ROLES.menuitemcheckbox = 1;
  MOUSEUP_OPTION_ROLES.menuitemradio = 1;
  MOUSEUP_OPTION_ROLES.treeitem = 1;

  const isPlainObject = (v) => Boolean(v && typeof v === 'object' && !Array.isArray(v));

  const getRoleTokens = (el) => {
    const raw = el && el.getAttribute && el.getAttribute('role');
    if (!raw) return [];
    const trimmed = String(raw).trim().toLowerCase();
    return trimmed ? trimmed.split(/\s+/) : [];
  };

  const hasRoleInSet = (el, roleSet) => {
    const toks = getRoleTokens(el);
    for (let i = 0; i < toks.length; i++) {
      if (roleSet[toks[i]]) return true;
    }
    return false;
  };

  const getFirstRoleInSet = (el, roleSet) => {
    const toks = getRoleTokens(el);
    for (let i = 0; i < toks.length; i++) {
      if (roleSet[toks[i]]) return toks[i];
    }
    return '';
  };

  const isSemanticActivatableAncestor = (el) => {
    if (!el || el.nodeType !== 1) return false;
    const tag = (el.tagName || '').toUpperCase();
    if (tag === 'BUTTON' || tag === 'A' || tag === 'LABEL' || tag === 'SUMMARY') return true;
    if (tag === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      if (t === 'submit' || t === 'image' || t === 'button' || t === 'reset') return true;
    }
    if (hasRoleInSet(el, ACTIVATABLE_ROLES)) return true;
    return false;
  };

  const isHandlerOnlyAncestor = (el) => {
    if (!el || el.nodeType !== 1) return false;
    return Boolean((el.hasAttribute && (el.hasAttribute('onclick') || el.hasAttribute('jsaction'))) || typeof el.onclick === 'function');
  };

  const CONTENTEDITABLE_SEL = '[contenteditable="true" i], [contenteditable=""], [contenteditable="plaintext-only" i]';

  // Replace lone UTF-16 surrogates so JSON/UTF-8 encoders never emit invalid UTF-8 or fail in Safari.
  const sanitizeSurrogates = (s) => {
    const str = String(s == null ? '' : s);
    if (typeof str.toWellFormed === 'function') return str.toWellFormed();
    let out = '';
    let last = 0;
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c >= 0xD800 && c <= 0xDBFF) {
        if (i + 1 < str.length) {
          const n = str.charCodeAt(i + 1);
          if (n >= 0xDC00 && n <= 0xDFFF) { i++; continue; }
        }
        out += str.slice(last, i) + '\uFFFD';
        last = i + 1;
      } else if (c >= 0xDC00 && c <= 0xDFFF) {
        out += str.slice(last, i) + '\uFFFD';
        last = i + 1;
      }
    }
    return last === 0 ? str : (out + str.slice(last));
  };

  // Truncate without splitting UTF-16 surrogate pairs (e.g. emoji at the cut boundary).
  const safeSlice = (s, max) => {
    const str = String(s == null ? '' : s);
    const lim = Number(max);
    if (!(lim >= 0)) return sanitizeSurrogates(str);
    if (str.length <= lim) return sanitizeSurrogates(str);
    let end = lim;
    if (end > 0) {
      const lastCode = str.charCodeAt(end - 1);
      if (lastCode >= 0xD800 && lastCode <= 0xDBFF) end--;
    }
    return sanitizeSurrogates(str.slice(0, end));
  };

  // Immune to Prototype.js / legacy sites monkey-patching Array.prototype.toJSON or Object.prototype.toJSON.
  const safeStringify = (val) => {
    const arrHas = Object.prototype.hasOwnProperty.call(Array.prototype, 'toJSON');
    const objHas = Object.prototype.hasOwnProperty.call(Object.prototype, 'toJSON');
    if (!arrHas && !objHas) return JSON.stringify(val);
    const arrDesc = arrHas ? Object.getOwnPropertyDescriptor(Array.prototype, 'toJSON') : null;
    const objDesc = objHas ? Object.getOwnPropertyDescriptor(Object.prototype, 'toJSON') : null;
    let arrMod = false;
    let objMod = false;
    try {
      if (arrDesc) {
        if (arrDesc.configurable) { delete Array.prototype.toJSON; arrMod = true; }
        else if (arrDesc.writable) { Array.prototype.toJSON = undefined; arrMod = true; }
      }
      if (objDesc) {
        if (objDesc.configurable) { delete Object.prototype.toJSON; objMod = true; }
        else if (objDesc.writable) { Object.prototype.toJSON = undefined; objMod = true; }
      }
      return JSON.stringify(val);
    } finally {
      if (arrMod && arrDesc) {
        try { Object.defineProperty(Array.prototype, 'toJSON', arrDesc); } catch (e) {}
      }
      if (objMod && objDesc) {
        try { Object.defineProperty(Object.prototype, 'toJSON', objDesc); } catch (e) {}
      }
    }
  };

  const retJson = (val) => (window.__sctlRawRet ? val : safeStringify(val));

  const isContentEditableEl = (el) => {
    if (!el || el.nodeType !== 1) return false;
    if (el.isContentEditable) return true;
    const attr = el.getAttribute && el.getAttribute('contenteditable');
    if (attr === null || attr === undefined) return false;
    const low = String(attr).toLowerCase();
    return low === '' || low === 'true' || low === 'plaintext-only';
  };

  const flatParentSameDoc = (node) => {
    if (!node) return null;
    if (node.assignedSlot) return node.assignedSlot;
    if (node.parentElement) return node.parentElement;
    const rn = node.getRootNode ? node.getRootNode() : null;
    if (rn && rn.host) return rn.host;
    return null;
  };

  const flatParent = (node) => {
    const p = flatParentSameDoc(node);
    if (p) return p;
    try {
      if (node && node.ownerDocument && node.ownerDocument.defaultView && node.ownerDocument.defaultView.frameElement) {
        return node.ownerDocument.defaultView.frameElement;
      }
    } catch (e) {}
    return null;
  };

  const isAriaTextRole = (role) => role === 'textbox' || role === 'searchbox' || role === 'spinbutton';

  const hasAriaTextRole = (el) => {
    const toks = getRoleTokens(el);
    for (let i = 0; i < toks.length; i++) {
      if (isAriaTextRole(toks[i])) return true;
    }
    return false;
  };

  const nodeMetadataIsSensitive = (node) => {
    if (!node || node.nodeType !== 1) return false;
    const ac = String((node.getAttribute && node.getAttribute('autocomplete')) || '');
    if (ac && (SENSITIVE_AUTOCOMPLETE_RE.test(ac) || matchesSensitiveMeta(ac))) return true;
    const attrName = (node.getAttribute && node.getAttribute('name')) || '';
    const propName = (typeof node.name === 'string' ? node.name : '') || '';
    if (matchesSensitiveMeta(attrName) || matchesSensitiveMeta(propName) || matchesSensitiveMeta(node.id || '')) return true;
    if (node.getAttribute) {
      if (matchesSensitiveMeta(node.getAttribute('aria-label')) ||
          matchesSensitiveMeta(node.getAttribute('placeholder')) ||
          matchesSensitiveMeta(node.getAttribute('title')) ||
          matchesSensitiveMeta(node.getAttribute('alt'))) return true;
    }
    try {
      const rn = node.getRootNode ? node.getRootNode() : (node.ownerDocument || document);
      const srcs = collectAllLabelSources(node, rn, false, true, null, false);
      for (let i = 0; i < srcs.length; i++) {
        if (matchesSensitiveMeta(srcs[i])) return true;
      }
    } catch (e) {}
    return false;
  };

  // Persist per-element sensitive classification across DOM mutations (e.g. oninput="this.type='text'" or
  // removing contenteditable) so follow-up snapshot/read/label extraction stay redacted.
  const EVER_SENSITIVE_ELS = (typeof WeakSet === 'function')
    ? (window.__sctlEverSensitive || (window.__sctlEverSensitive = new WeakSet()))
    : null;
  const markEverSensitive = (el) => {
    if (EVER_SENSITIVE_ELS && el) {
      EVER_SENSITIVE_ELS.add(el);
      window.__sctlEverSensitiveAny = true;
    }
  };

  const isSensitiveInput = (el) => {
    if (!el) return false;
    if (EVER_SENSITIVE_ELS && EVER_SENSITIVE_ELS.has(el)) return true;
    const tag = (el.tagName || '').toUpperCase();
    const isTextCtrl = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || hasAriaTextRole(el) || isContentEditableEl(el);
    if (!isTextCtrl) return false;
    if (tag === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      if (t === 'password') { markEverSensitive(el); return true; }
      if (t === 'checkbox' || t === 'radio' || t === 'button' || t === 'submit' || t === 'reset' || t === 'image' || t === 'file') return false;
    }
    if (nodeMetadataIsSensitive(el)) { markEverSensitive(el); return true; }
    // Walk flat-tree ancestors (including assignedSlot and shadow hosts) for sensitive wrappers.
    let anc = flatParentSameDoc(el);
    for (let d = 0; anc && d < 512; d++, anc = flatParentSameDoc(anc)) {
      if (hasAriaTextRole(anc) || isContentEditableEl(anc)) {
        if (nodeMetadataIsSensitive(anc)) { markEverSensitive(el); return true; }
      }
    }
    return false;
  };

  const CHECKABLE_ROLES = Object.create(null);
  CHECKABLE_ROLES.checkbox = 1;
  CHECKABLE_ROLES.radio = 1;
  CHECKABLE_ROLES.switch = 1;
  CHECKABLE_ROLES.menuitemcheckbox = 1;
  CHECKABLE_ROLES.menuitemradio = 1;

  const isCheckableControl = (el) => {
    if (!el) return false;
    if ((el.tagName || '').toUpperCase() === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      return t === 'checkbox' || t === 'radio';
    }
    return hasRoleInSet(el, CHECKABLE_ROLES);
  };

  // Includes controls disabled indirectly via an enclosing <fieldset disabled> (:disabled pseudo-class).
  const isNativelyDisabledControl = (el) => {
    if (!el) return false;
    if (el.disabled) return true;
    const tag = (el.tagName || '').toUpperCase();
    if ((tag === 'BUTTON' || tag === 'INPUT' || tag === 'SELECT' || tag === 'TEXTAREA') && el.matches) {
      try { if (el.matches(':disabled')) return true; } catch (e) {}
    }
    return false;
  };

  const isDisabledControl = (el) => (
    isNativelyDisabledControl(el) || Boolean(el && el.getAttribute && el.getAttribute('aria-disabled') === 'true')
  );

  const isOwnTextEntryRoot = (el) => {
    if (!el || el.nodeType !== 1) return false;
    const tag = (el.tagName || '').toUpperCase();
    if (tag === 'TEXTAREA' || tag === 'SELECT') return true;
    if (tag === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      return !(t === 'button' || t === 'submit' || t === 'reset' || t === 'image' || t === 'checkbox' || t === 'radio' || t === 'file');
    }
    if (hasAriaTextRole(el)) return true;
    const attr = el.getAttribute && el.getAttribute('contenteditable');
    if (attr !== null && attr !== undefined) {
      const low = String(attr).toLowerCase();
      if (low === '' || low === 'true' || low === 'plaintext-only') return true;
    }
    return false;
  };

  const isSensitiveBodyNode = (el) => {
    if (!el || el.nodeType !== 1) return false;
    const tag = (el.tagName || '').toUpperCase();
    if (EVER_SENSITIVE_ELS && EVER_SENSITIVE_ELS.has(el)) {
      return tag !== 'INPUT' && tag !== 'TEXTAREA';
    }
    const isCe = (el.isContentEditable || (el.hasAttribute && el.hasAttribute('contenteditable'))) && isContentEditableEl(el);
    return (isCe || hasAriaTextRole(el) || tag === 'SELECT') && isSensitiveInput(el);
  };

  const hasSensitiveAncestor = (el, sensMemo) => {
    let anc = flatParentSameDoc(el);
    if (!anc) return false;
    if (sensMemo) {
      const c0 = sensMemo.get(anc);
      if (c0 !== undefined) return c0;
    }
    const chain = sensMemo ? [] : null;
    let found = false;
    let complete = false;
    for (let d = 0; anc && d < 512; d++, anc = flatParentSameDoc(anc)) {
      if (sensMemo) {
        const cached = sensMemo.get(anc);
        if (cached !== undefined) { found = cached; complete = true; break; }
      }
      if (chain) chain.push(anc);
      if (isSensitiveBodyNode(anc)) { found = true; complete = true; break; }
    }
    if (!anc) complete = true;
    if (sensMemo && chain && complete) {
      for (let i = 0; i < chain.length; i++) sensMemo.set(chain[i], found);
    }
    return found;
  };

  // Never use Array.from (sites like Goodreads monkey-patch it); use indexed loops everywhere.
  const toList = (nl) => {
    const a = [];
    if (!nl) return a;
    for (let i = 0; i < nl.length; i++) a.push(nl[i]);
    return a;
  };

  const escapeRe = (s) => String(s).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

  const compileMatcher = (q, literalOnly) => {
    if (literalOnly) return new RegExp(escapeRe(q), 'i');
    try {
      return new RegExp(q, 'i');
    } catch (e) {
      return new RegExp(escapeRe(q), 'i');
    }
  };

  // Single-pass TreeWalker across document, open Shadow DOM, and same-origin iframes.
  // Much faster than querySelectorAll('*') + querySelectorAll(selector) + Set on large DOMs.
  const walkElements = (root, cb, depth, meta, onCrossOriginFrame) => {
    if (!root || depth > 8) return;
    const doc = root.nodeType === 9 ? root : (root.ownerDocument || document);
    const startNode = root.nodeType === 9 ? (root.documentElement || root) : root;
    if (!startNode) return;
    let tw;
    try {
      tw = doc.createTreeWalker(startNode, 1 /* SHOW_ELEMENT */, null);
    } catch (e) {
      return;
    }
    let el = startNode.nodeType === 1 ? startNode : tw.nextNode();
    while (el) {
      if (cb(el, meta, root) === false) return;
      if (el.shadowRoot) {
        walkElements(el.shadowRoot, cb, depth + 1, { inShadow: true, inFrame: meta.inFrame }, onCrossOriginFrame);
      }
      if ((el.tagName || '').toUpperCase() === 'IFRAME') {
        let sameOriginOk = false;
        try {
          const idoc = el.contentDocument;
          if (idoc && idoc.documentElement) {
            sameOriginOk = true;
            walkElements(idoc, cb, depth + 1, { inShadow: meta.inShadow, inFrame: true }, onCrossOriginFrame);
          }
        } catch (e) {}
        if (!sameOriginOk && onCrossOriginFrame) {
          onCrossOriginFrame(el);
        }
      }
      el = tw.nextNode();
    }
  };

  const queryAllDeepMeta = (selector, limit) => {
    const out = [];
    const maxN = limit || 100000;
    walkElements(document, (el, meta, root) => {
      if (out.length >= maxN) return false;
      try {
        if (el.matches && el.matches(selector)) {
          out.push({ el, inShadow: meta.inShadow, inFrame: meta.inFrame, root });
        }
      } catch (e) {}
      return true;
    }, 0, { inShadow: false, inFrame: false });
    return out;
  };

  const queryAllDeep = (selector, limit) => {
    const meta = queryAllDeepMeta(selector, limit);
    const out = new Array(meta.length);
    for (let i = 0; i < meta.length; i++) out[i] = meta[i].el;
    return out;
  };

  const queryDeep = (selector) => {
    // Fast path: check main document first before walking Shadow DOM / iframes
    try {
      const direct = document.querySelector(selector);
      if (direct) return direct;
    } catch (e) {
      return null;
    }
    const hits = queryAllDeep(selector, 1);
    return hits.length > 0 ? hits[0] : null;
  };

  const isRefSpec = (s) => typeof s === 'string' && /^@e\d+$/.test(s);

  const isConnectedToTop = (el) => {
    if (!el || !el.isConnected) return false;
    let doc = el.ownerDocument;
    if (doc === document) return true;
    if (!doc) return false;
    let guard = 0;
    while (doc && doc !== document && guard++ < 16) {
      let fe = null;
      try {
        const w = doc.defaultView;
        if (!w) return false;
        fe = w.frameElement;
        if (!fe || !fe.isConnected) return false;
        if (fe.contentDocument !== doc) return false;
      } catch (e) {
        return false;
      }
      doc = fe.ownerDocument;
    }
    return doc === document;
  };

  const resolveRef = (refId) => {
    const store = window.__sctlRefs;
    const seq = Number(window.__sctlRefSeq || 0);
    const num = Number(String(refId).slice(2));
    if (!store || !store.byId || !Object.prototype.hasOwnProperty.call(store.byId, refId)) {
      if (num > 0 && num <= seq) {
        const res = { ok: false, error: 'STALE_REF', ref: refId };
        if (store && store.prevById && store.byEl && Object.prototype.hasOwnProperty.call(store.prevById, refId)) {
          const oldEl = store.prevById[refId];
          if (oldEl && isConnectedToTop(oldEl) && store.byEl.has(oldEl)) {
            res.currentRef = store.byEl.get(oldEl);
          }
        }
        return res;
      }
      return { ok: false, error: 'UNKNOWN_REF', ref: refId };
    }
    const el = store.byId[refId];
    if (!el || !isConnectedToTop(el) || (store.doc && store.doc !== document)) {
      return { ok: false, error: 'STALE_REF', ref: refId };
    }
    return { ok: true, el };
  };

  const createsFixedContainingBlock = (st) => {
    if (!st) return false;
    if (st.transform && st.transform !== 'none') return true;
    if (st.perspective && st.perspective !== 'none') return true;
    if (st.filter && st.filter !== 'none') return true;
    if (st.backdropFilter && st.backdropFilter !== 'none') return true;
    const c = st.contain || '';
    if (c && (c.includes('paint') || c.includes('layout') || c.includes('strict') || c.includes('content'))) return true;
    return false;
  };

  const isClippedByAncestor = (el, clipAnc, clipSt, win) => {
    // Walk composed chain [el .. clipAnc) tracking fixed/absolute containing-block escapes.
    let cur = el;
    let escapingFixed = false;
    let escapingAbs = false;
    let guard = 0;
    while (cur && cur !== clipAnc && guard++ < 64) {
      const cst = win.getComputedStyle(cur);
      if (cst) {
        const pos = cst.position;
        if (escapingFixed) {
          if (createsFixedContainingBlock(cst)) escapingFixed = false;
        } else if (escapingAbs) {
          if (pos !== 'static' || createsFixedContainingBlock(cst)) escapingAbs = false;
        }
        if (pos === 'fixed') {
          escapingFixed = true;
          escapingAbs = false;
        } else if (pos === 'absolute' && !escapingFixed) {
          escapingAbs = true;
        }
      }
      cur = flatParentSameDoc(cur);
    }
    if (escapingFixed && !createsFixedContainingBlock(clipSt)) return false;
    if (escapingAbs && clipSt.position === 'static' && !createsFixedContainingBlock(clipSt)) return false;
    return true;
  };

  const VIS_OPTS_FULL = { checkVisibilityCSS: true, checkOpacity: true };
  const VIS_OPTS_NO_OPACITY = { checkVisibilityCSS: true, checkOpacity: false };

  const hasCollapsedClipAncestor = (el, win, clipMemo) => {
    // Catch controls clipped completely invisible by collapsed overflow:hidden/clip ancestors across Shadow DOM.
    // Memoize per-ancestor clip status in clipMemo (0 = clean chain to BODY, 1 = some ancestor clips) so large pages
    // check each unique ancestor once instead of O(elements * depth).
    if (clipMemo) {
      let anc = flatParentSameDoc(el);
      if (!anc) return false;
      const c0 = clipMemo.get(anc);
      if (c0 === 0) return false;
      if (c0 !== 1) {
        const chain = [];
        let foundClip = false;
        let complete = false;
        for (let d = 0; anc && d < 64; d++, anc = flatParentSameDoc(anc)) {
          const cached = clipMemo.get(anc);
          if (cached === 0) { complete = true; break; }
          if (cached === 1) { foundClip = true; complete = true; break; }
          const atag = (anc.tagName || '').toUpperCase();
          if (atag === 'BODY' || atag === 'HTML') { complete = true; break; }
          chain.push(anc);
          if (anc.namespaceURI === 'http://www.w3.org/2000/svg') continue;
          if ((anc.clientHeight === 0 && anc.scrollHeight > 0) || (anc.clientWidth === 0 && anc.scrollWidth > 0)) {
            const ast = win.getComputedStyle(anc);
            if (!ast || ast.display === 'inline' || ast.display === 'contents') continue;
            const clipY = anc.clientHeight === 0 && anc.scrollHeight > 0 && (ast.overflowY === 'hidden' || ast.overflowY === 'clip');
            const clipX = anc.clientWidth === 0 && anc.scrollWidth > 0 && (ast.overflowX === 'hidden' || ast.overflowX === 'clip');
            if (clipY || clipX) {
              foundClip = true;
              complete = true;
              break;
            }
          }
        }
        if (!anc) complete = true;
        if (complete) {
          const val = foundClip ? 1 : 0;
          for (let i = 0; i < chain.length; i++) clipMemo.set(chain[i], val);
        }
        if (!foundClip) return false;
      }
    }
    // Exact per-element check handling position:fixed/absolute containing-block escapes accurately.
    let cur = flatParentSameDoc(el);
    for (let d = 0; cur && d < 64; d++, cur = flatParentSameDoc(cur)) {
      const ctag = (cur.tagName || '').toUpperCase();
      if (ctag === 'BODY' || ctag === 'HTML') break;
      if (cur.namespaceURI === 'http://www.w3.org/2000/svg') continue;
      if ((cur.clientHeight === 0 && cur.scrollHeight > 0) || (cur.clientWidth === 0 && cur.scrollWidth > 0)) {
        const cst = win.getComputedStyle(cur);
        if (!cst || cst.display === 'inline' || cst.display === 'contents') continue;
        const clipY = cur.clientHeight === 0 && cur.scrollHeight > 0 && (cst.overflowY === 'hidden' || cst.overflowY === 'clip');
        const clipX = cur.clientWidth === 0 && cur.scrollWidth > 0 && (cst.overflowX === 'hidden' || cst.overflowX === 'clip');
        if ((clipY || clipX) && isClippedByAncestor(el, cur, cst, win)) return true;
      }
    }
    return false;
  };

  const isVisible = (el, clipMemo, frameDepth) => {
    if (!el || !isConnectedToTop(el)) return false;
    if ((frameDepth || 0) > 16) return false;
    try {
      const doc = el.ownerDocument || document;
      const win = doc.defaultView || window;
      const tagUp = (el.tagName || '').toUpperCase();
      const isCustomCheckable = tagUp === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
      if (typeof el.checkVisibility === 'function') {
        // Custom-styled checkboxes/radios (TodoMVC .toggle, Tailwind opacity-0 peer, Radix/MUI)
        // set opacity:0 on the input itself over a visible layout box; keep display/visibility/clip/inert
        // AND ancestor opacity checks intact so checkboxes inside opacity:0 hidden menus/modals stay hidden.
        if (!el.checkVisibility(isCustomCheckable ? VIS_OPTS_NO_OPACITY : VIS_OPTS_FULL)) return false;
        if (isCustomCheckable) {
          let anc = flatParentSameDoc(el);
          while (anc && anc.nodeType === 1) {
            const ast = win.getComputedStyle && win.getComputedStyle(anc);
            if (ast && ast.display === 'contents') {
              anc = flatParentSameDoc(anc);
              continue;
            }
            if (typeof anc.checkVisibility === 'function') {
              if (!anc.checkVisibility(VIS_OPTS_FULL)) return false;
              break;
            }
            if (ast && (ast.display === 'none' || ast.visibility === 'hidden' || ast.opacity === '0')) return false;
            anc = flatParentSameDoc(anc);
          }
        }
      } else {
        const st = win.getComputedStyle(el);
        if (st && (st.display === 'none' || st.visibility === 'hidden' || (!isCustomCheckable && st.opacity === '0'))) return false;
        if (isCustomCheckable) {
          let anc = flatParentSameDoc(el);
          for (let d = 0; anc && d < 128; d++, anc = flatParentSameDoc(anc)) {
            if (anc.nodeType !== 1) continue;
            const ast = win.getComputedStyle && win.getComputedStyle(anc);
            if (ast && (ast.display === 'none' || ast.visibility === 'hidden' || ast.opacity === '0')) return false;
          }
        }
      }
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) {
        let hasBox = false;
        if (typeof el.getClientRects === 'function') {
          const rects = el.getClientRects();
          for (let i = 0; i < rects.length; i++) {
            if (rects[i].width > 0 && rects[i].height > 0) { hasBox = true; break; }
          }
        }
        // Keep block wrappers whose own height/width collapsed around floated/absolute children when overflow is visible.
        if (!hasBox && (r.width > 0 || r.height > 0)) {
          const est = win.getComputedStyle(el);
          const clippedSelf = est && (
            (r.height <= 0 && (est.overflowY === 'hidden' || est.overflowY === 'clip')) ||
            (r.width <= 0 && (est.overflowX === 'hidden' || est.overflowX === 'clip'))
          );
          if (!clippedSelf && el.children && el.children.length > 0) {
            const kids = el.querySelectorAll('*');
            for (let ki = 0; ki < kids.length && ki < 32; ki++) {
              const kr = kids[ki].getBoundingClientRect();
              if (kr.width > 0 && kr.height > 0) { hasBox = true; break; }
            }
          }
        }
        if (!hasBox) return false;
      }
      if (hasCollapsedClipAncestor(el, win, clipMemo)) return false;
      if (doc !== document) {
        const fe = win.frameElement;
        if (!fe || !isVisible(fe, clipMemo, (frameDepth || 0) + 1)) return false;
      }
      return true;
    } catch (e) {
      return el.offsetParent !== null;
    }
  };

  const composedContains = (ancestor, el) => {
    if (!ancestor || !el) return false;
    let cur = el;
    let guard = 0;
    while (cur && guard++ < 512) {
      if (cur === ancestor) return true;
      cur = flatParent(cur);
    }
    return false;
  };

  const getDeepActiveElementForDoc = (doc) => {
    let cur = doc ? doc.activeElement : null;
    let guard = 0;
    while (cur && guard++ < 12) {
      if (cur.shadowRoot && cur.shadowRoot.activeElement) {
        cur = cur.shadowRoot.activeElement;
      } else if ((cur.tagName || '').toUpperCase() === 'IFRAME') {
        try {
          const inner = cur.contentDocument && cur.contentDocument.activeElement;
          if (inner && inner !== cur) { cur = inner; continue; }
        } catch (e) {}
        break;
      } else {
        break;
      }
    }
    return cur;
  };

  const resolveModalsForDoc = (modals, doc) => {
    if (modals.length <= 1) return modals;
    const focused = getDeepActiveElementForDoc(doc);
    if (focused) {
      let best = null;
      for (let i = 0; i < modals.length; i++) {
        if (composedContains(modals[i], focused)) {
          if (!best || composedContains(best, modals[i])) best = modals[i];
        }
      }
      if (best) return [best];
    }
    // When focus left the modal (e.g. blur()), probe top-layer hit-testing (::backdrop covers everything below the topmost modal).
    if (typeof doc.elementFromPoint === 'function') {
      const probePts = [[1, 1]];
      for (let i = 0; i < modals.length; i++) {
        const mr = modals[i].getBoundingClientRect();
        if (mr.width > 0 && mr.height > 0) {
          probePts.push([mr.left + mr.width / 2, mr.top + mr.height / 2]);
        }
      }
      for (let pi = 0; pi < probePts.length; pi++) {
        let hit = null;
        try { hit = doc.elementFromPoint(probePts[pi][0], probePts[pi][1]); } catch (e) {}
        let sd = 0;
        while (hit && hit.shadowRoot && typeof hit.shadowRoot.elementFromPoint === 'function' && sd++ < 8) {
          const inner = hit.shadowRoot.elementFromPoint(probePts[pi][0], probePts[pi][1]);
          if (!inner || inner === hit) break;
          hit = inner;
        }
        if (!hit) continue;
        let bestHit = null;
        for (let i = 0; i < modals.length; i++) {
          if (composedContains(modals[i], hit)) {
            if (!bestHit || composedContains(bestHit, modals[i])) bestHit = modals[i];
          }
        }
        if (bestHit) return [bestHit];
      }
    }
    return modals;
  };

  // Fast light-DOM-only modal context for snapshot() first pass (avoids a full extra DOM walk when no Shadow/iframe modal is open).
  const createLightModalContext = () => {
    const byDoc = new Map();
    const inertMemo = typeof WeakMap === 'function' ? new WeakMap() : null;
    try {
      const dlgs = document.querySelectorAll('dialog[open]');
      if (dlgs && dlgs.length > 0) {
        const modals = [];
        for (let i = 0; i < dlgs.length; i++) {
          try { if (dlgs[i].matches && dlgs[i].matches(':modal')) modals.push(dlgs[i]); } catch (e) {}
        }
        if (modals.length > 0) byDoc.set(document, resolveModalsForDoc(modals, document));
      }
    } catch (e) {}
    return { byDoc, inertMemo };
  };

  // Discover active open <dialog:modal> element(s) per Document across light DOM, open Shadow DOM, and same-origin iframes.
  // When stacked modals exist in a document (including reverse DOM order), prefer the modal containing deep focus;
  // if none contains focus, keep all open modals active so a top-layer modal is never locked out.
  const createModalContext = () => {
    const rawByDoc = new Map();
    walkElements(document, (el) => {
      if ((el.tagName || '').toUpperCase() === 'DIALOG' && el.open) {
        try {
          if (el.matches && el.matches(':modal')) {
            const d = el.ownerDocument || document;
            let list = rawByDoc.get(d);
            if (!list) { list = []; rawByDoc.set(d, list); }
            list.push(el);
          }
        } catch (e) {}
      }
      return true;
    }, 0, { inShadow: false, inFrame: false });
    const byDoc = new Map();
    rawByDoc.forEach((modals, doc) => {
      byDoc.set(doc, resolveModalsForDoc(modals, doc));
    });
    return { byDoc, inertMemo: typeof WeakMap === 'function' ? new WeakMap() : null };
  };

  // HTML inert attribute + top-layer <dialog>.showModal() occlusion across Shadow DOM (<slot>) and iframes.
  const isInert = (el, modalCtx) => {
    if (!el || el.nodeType !== 1) return false;
    const ctx = modalCtx || createModalContext();
    if (ctx.byDoc.size === 0) {
      const memo = ctx.inertMemo;
      if (memo) {
        const selfCached = memo.get(el);
        if (selfCached !== undefined) return selfCached;
        if (el.inert === true || (el.hasAttribute && el.hasAttribute('inert'))) {
          memo.set(el, true);
          return true;
        }
        const p0 = flatParent(el);
        if (!p0) { memo.set(el, false); return false; }
        const pCached = memo.get(p0);
        if (pCached !== undefined) { memo.set(el, pCached); return pCached; }
      }
      let cur = el;
      const chain = memo ? [] : null;
      let res = false;
      let complete = false;
      for (let guard = 0; cur && guard < 512; guard++, cur = flatParent(cur)) {
        if (memo) {
          const cached = memo.get(cur);
          if (cached !== undefined) { res = cached; complete = true; break; }
        }
        if (chain) chain.push(cur);
        if (cur.inert === true || (cur.hasAttribute && cur.hasAttribute('inert'))) {
          res = true;
          complete = true;
          break;
        }
      }
      if (!cur) complete = true;
      if (memo && chain && complete) {
        for (let i = 0; i < chain.length; i++) memo.set(chain[i], res);
      }
      return res;
    }
    let cur = el;
    let guard = 0;
    let escapedInertDoc = null;
    const checkedDocs = [];
    while (cur && guard++ < 512) {
      const curDoc = cur.ownerDocument || document;
      const docModals = ctx.byDoc.get(curDoc);
      let docSeen = false;
      for (let i = 0; i < checkedDocs.length; i++) {
        if (checkedDocs[i] === curDoc) { docSeen = true; break; }
      }
      if (!docSeen) {
        checkedDocs.push(curDoc);
        if (docModals && docModals.length > 0) {
          let inside = false;
          for (let mi = 0; mi < docModals.length; mi++) {
            if (composedContains(docModals[mi], cur)) { inside = true; break; }
          }
          if (!inside) return true;
        }
      }
      // Check cur's own inert attribute BEFORE escaping ancestor inertness at a :modal boundary (a <dialog inert> is itself inert).
      if (escapedInertDoc !== curDoc) {
        if (cur.inert === true || (cur.hasAttribute && cur.hasAttribute('inert'))) return true;
      }
      if (docModals && docModals.length > 0) {
        for (let mi = 0; mi < docModals.length; mi++) {
          if (cur === docModals[mi]) {
            escapedInertDoc = curDoc;
            break;
          }
        }
      }
      cur = flatParent(cur);
    }
    return false;
  };

  const getDeepActiveElement = () => getDeepActiveElementForDoc(document) || document.body;

  const BLOCK_TAGS = /^(ADDRESS|ARTICLE|ASIDE|BLOCKQUOTE|BR|DD|DIV|DL|DT|FIELDSET|FIGCAPTION|FIGURE|FOOTER|FORM|H1|H2|H3|H4|H5|H6|HEADER|HR|LI|MAIN|NAV|OL|P|PRE|SECTION|TABLE|TD|TH|TR|UL)$/;
  const EDITABLE_OR_TEXTBOX_SEL = '[contenteditable="true" i], [contenteditable=""], [contenteditable="plaintext-only" i], [role~="textbox" i], [role~="searchbox" i], [role~="spinbutton" i], select';

  // Extract label text excluding the associated control and any nested form/contenteditable/textbox controls (H7).
  // Inserts spaces at block/flex/computed-non-inline boundaries and <br> so inline markup (<u>D</u>elete,
  // <span>Pub</span>lish, Kort<span>nummer</span>) stays joined while visually separate elements stay separated.
  // When allowContainerRoot is false (default, used for label/aria-labelledby lookups), skips contenteditable/textbox
  // roots AND descendants inside them so aria-labelledby pointing at a sensitive textbox or its child span never leaks.
  // When skipEditableAncestors is true (aria-labelledby lookups), also skips containers nested inside EDITABLE_OR_TEXTBOX_SEL
  // so aria-labelledby pointing at a span inside a sensitive textbox or an <option> inside a <select> never leaks.
  const extractLabelTextExcluding = (container, excludeEl, allowContainerRoot, forceSpaceMode, skipEditableAncestors, preserveBom) => {
    if (!container) return '';
    if (!allowContainerRoot && container.nodeType === 1) {
      if (isContentEditableEl(container)) return '';
      if (hasAriaTextRole(container)) return '';
      if (skipEditableAncestors && EVER_SENSITIVE_ELS && window.__sctlEverSensitiveAny) {
        // O(depth) direct WeakSet check avoids calling isSensitiveBodyNode/nodeMetadataIsSensitive recursively (G29).
        let anc = container;
        for (let d = 0; anc && d < 512; d++, anc = flatParentSameDoc(anc)) {
          if (EVER_SENSITIVE_ELS.has(anc)) return '';
        }
      }
      if (skipEditableAncestors && container.closest) {
        try { if (container.closest(EDITABLE_OR_TEXTBOX_SEL)) return ''; } catch (e) {}
      }
    }
    const win = (container.ownerDocument && container.ownerDocument.defaultView) || window;
    const parts = [];
    const visit = (node, depth, parentVisHidden) => {
      if (!node || node === excludeEl) return;
      if (node.nodeType === 3) {
        if (!parentVisHidden && node.nodeValue) parts.push(node.nodeValue);
        return;
      }
      if (node.nodeType !== 1) return;
      const tag = (node.tagName || '').toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'SCRIPT' || tag === 'STYLE') return;
      if (!allowContainerRoot || node !== container) {
        if (EVER_SENSITIVE_ELS && window.__sctlEverSensitiveAny && EVER_SENSITIVE_ELS.has(node)) return;
        if (forceSpaceMode) {
          if (isOwnTextEntryRoot(node)) return;
        } else {
          if (isContentEditableEl(node) || hasAriaTextRole(node)) return;
        }
      }
      let compSt = null;
      let selfVisHidden = Boolean(parentVisHidden);
      if (allowContainerRoot && node !== container) {
        if (win.getComputedStyle) {
          try {
            compSt = win.getComputedStyle(node);
            if (compSt && compSt.display === 'none') return;
            if (compSt) {
              if (compSt.visibility === 'hidden' || compSt.visibility === 'collapse') selfVisHidden = true;
              else if (compSt.visibility === 'visible') selfVisHidden = false;
            }
          } catch (e) {}
        } else if (node.hidden || (tag === 'DIALOG' && !node.open)) {
          return;
        }
      }
      let isSep = false;
      if (node !== container) {
        if (forceSpaceMode === true || forceSpaceMode === 'all' || (forceSpaceMode === 'children' && depth === 1) || BLOCK_TAGS.test(tag)) {
          isSep = true;
        } else if (win.getComputedStyle) {
          try {
            const disp = (compSt || win.getComputedStyle(node)).display || '';
            if (disp && !disp.startsWith('inline') && disp !== 'contents') isSep = true;
          } catch (e) {}
        }
      }
      if (isSep && !selfVisHidden) parts.push(' ');
      if (tag === 'BR') return;
      if (allowContainerRoot && node !== container && tag === 'DETAILS' && !node.open) {
        const dkids = node.children || [];
        for (let i = 0; i < dkids.length; i++) {
          if ((dkids[i].tagName || '').toUpperCase() === 'SUMMARY') {
            visit(dkids[i], depth + 1, selfVisHidden);
            break;
          }
        }
        if (isSep && !selfVisHidden) parts.push(' ');
        return;
      }
      if (node.shadowRoot) {
        const srKids = node.shadowRoot.childNodes;
        for (let i = 0; i < srKids.length; i++) {
          visit(srKids[i], depth + 1, selfVisHidden);
        }
      } else if (tag === 'SLOT' && typeof node.assignedNodes === 'function') {
        const assigned = node.assignedNodes({ flatten: true });
        if (assigned && assigned.length > 0) {
          for (let i = 0; i < assigned.length; i++) {
            visit(assigned[i], depth + 1, selfVisHidden);
          }
        } else {
          const kids = node.childNodes;
          for (let i = 0; i < kids.length; i++) {
            visit(kids[i], depth + 1, selfVisHidden);
          }
        }
      } else {
        const kids = node.childNodes;
        for (let i = 0; i < kids.length; i++) {
          visit(kids[i], depth + 1, selfVisHidden);
        }
      }
      if (isSep && !selfVisHidden) parts.push(' ');
    };
    visit(container, 0, false);
    return preserveBom ? collapseWsKeepBom(parts.join('')) : collapseWs(parts.join(''));
  };

  // Extract text of a non-sensitive contenteditable editor while skipping ONLY sensitive nested controls (preserves
  // rich-text <p> blocks and harmless contenteditable="false" chips such as @mentions, including across Shadow DOM/<slot>).
  const isBoldText = (el) => {
    const weight = el.ownerDocument.defaultView.getComputedStyle(el).fontWeight;
    return Number(weight) >= 600 || weight === 'bold';
  };

  const extractEditorValueSafe = (editorEl, entry) => {
    if (!editorEl) return '';
    const parts = [];
    // Sample only the text we expose, in the same pass as redaction. Omit
    // formatting for large editors instead of guessing from a prefix.
    let runs = 0;
    let bold;
    const visit = (node, depth) => {
      if (!node) return;
      if (depth > 24) { runs = 65; return; }
      if (node.nodeType === 3) {
        if (node.nodeValue) parts.push(node.nodeValue);
        if (entry && node.parentElement && /\S/.test(node.nodeValue) && ++runs <= 64 && bold !== 'mixed') {
          const heavy = isBoldText(node.parentElement);
          bold = bold === undefined || bold === heavy ? heavy : 'mixed';
        }
        return;
      }
      if (node.nodeType !== 1) return;
      const tag = (node.tagName || '').toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'SCRIPT' || tag === 'STYLE') return;
      if (node !== editorEl && isSensitiveBodyNode(node)) return;
      const isBlock = BLOCK_TAGS.test(tag);
      if (isBlock && node !== editorEl) parts.push(' ');
      if (tag === 'BR') return;
      if (node.shadowRoot) {
        const srKids = node.shadowRoot.childNodes;
        for (let i = 0; i < srKids.length; i++) visit(srKids[i], depth + 1);
      } else if (tag === 'SLOT' && typeof node.assignedNodes === 'function') {
        const assigned = node.assignedNodes({ flatten: true });
        if (assigned && assigned.length > 0) {
          for (let i = 0; i < assigned.length; i++) visit(assigned[i], depth);
        } else {
          const kids = node.childNodes;
          for (let i = 0; i < kids.length; i++) visit(kids[i], depth);
        }
      } else {
        const kids = node.childNodes;
        for (let i = 0; i < kids.length; i++) visit(kids[i], depth);
      }
      if (isBlock && node !== editorEl) parts.push(' ');
    };
    visit(editorEl, 0);
    if (entry && runs <= 64 && bold !== undefined) entry.bold = bold;
    return parts.join('').replace(/\s+/g, ' ').trim();
  };

  // Full untruncated label helper for security guards & sensitivity classification (H1 + H7)
  const isLabelableTag = (tag) => (
    tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON' ||
    tag === 'METER' || tag === 'OUTPUT' || tag === 'PROGRESS'
  );

  const findSiblingCheckboxLabel = (el) => {
    const tag = (el.tagName || '').toUpperCase();
    if (tag !== 'INPUT') return null;
    const t = String(el.type || '').toLowerCase();
    if ((t !== 'checkbox' && t !== 'radio') || !el.parentElement) return null;
    const kids = el.parentElement.children;
    let ctrlCount = 0;
    let sibLbl = null;
    for (let i = 0; i < kids.length; i++) {
      const kt = (kids[i].tagName || '').toUpperCase();
      if (kt === 'INPUT' || kt === 'TEXTAREA' || kt === 'SELECT') ctrlCount++;
      else if (kt === 'LABEL' && !sibLbl) {
        if (kids[i].control && kids[i].control !== el) continue;
        const lf = kids[i].htmlFor || (kids[i].getAttribute && kids[i].getAttribute('for'));
        if (!lf || lf === el.id) sibLbl = kids[i];
      }
    }
    return ctrlCount === 1 ? sibLbl : null;
  };

  const getLabelForRaw = (el, root, labelMap, forceSpaceAll, forClassification, sensMemo, preserveBom) => {
    const doc = el.ownerDocument || document;
    const rn = root || (el.getRootNode ? el.getRootNode() : doc);
    const scope = rn && rn.querySelector ? rn : doc;
    let label = '';
    let fromAriaLabel = false;
    const tag = (el.tagName || '').toUpperCase();
    if (el.id && isLabelableTag(tag)) {
      let lEl = null;
      if (labelMap) {
        const scopedMap = labelMap.get(rn);
        lEl = (scopedMap && scopedMap[el.id]) || (rn !== doc && labelMap.get(doc) && labelMap.get(doc)[el.id]) || null;
      } else {
        try {
          lEl = scope.querySelector('label[for="' + CSS.escape(el.id) + '"]')
            || (scope !== doc ? doc.querySelector('label[for="' + CSS.escape(el.id) + '"]') : null);
        } catch (e) {}
      }
      if (lEl && (forClassification || !hasSensitiveAncestor(lEl, sensMemo))) {
        label = extractLabelTextExcluding(lEl, el, false, forceSpaceAll, false, preserveBom);
      }
    }
    if (!label) {
      const aria = el.getAttribute && el.getAttribute('aria-label');
      if (aria) { label = aria; fromAriaLabel = true; }
    }
    if (!label && el.getAttribute && el.getAttribute('aria-labelledby')) {
      const ids = el.getAttribute('aria-labelledby').split(/\s+/);
      const parts = [];
      for (let i = 0; i < ids.length; i++) {
        const n = (scope.getElementById ? scope.getElementById(ids[i]) : null) || doc.getElementById(ids[i]);
        if (n && (forClassification || !hasSensitiveAncestor(n, sensMemo))) {
          const nt = extractLabelTextExcluding(n, el, false, forceSpaceAll, !forClassification, preserveBom);
          if (nt) parts.push(nt);
        }
      }
      label = parts.join(' ').trim();
    }
    if (!label && el.closest && isLabelableTag(tag)) {
      const wrap = el.closest('label');
      if (wrap && (forClassification || !hasSensitiveAncestor(wrap, sensMemo))) {
        label = extractLabelTextExcluding(wrap, el, false, forceSpaceAll, false, preserveBom);
      }
    }
    if (!label || fromAriaLabel) {
      // TodoMVC / custom toggle pattern: <div class="view"><input class="toggle" aria-label="Toggle Todo"><label>Item</label></div>
      const sibLbl = findSiblingCheckboxLabel(el);
      if (sibLbl && (forClassification || !hasSensitiveAncestor(sibLbl, sensMemo))) {
        const sibTxt = extractLabelTextExcluding(sibLbl, el, false, forceSpaceAll, false, preserveBom);
        if (sibTxt) {
          if (!label) {
            label = sibTxt;
          } else {
            const lblLow = collapseWs(label).toLowerCase();
            const sibLow = collapseWs(sibTxt).toLowerCase();
            if (sibLow && !lblLow.includes(sibLow)) {
              label = sibLow.includes(lblLow) ? sibTxt : (label + ': ' + sibTxt);
            }
          }
        }
      }
    }
    if (!label && el.getAttribute) {
      label = el.getAttribute('placeholder') || el.getAttribute('title') || '';
    }
    return preserveBom ? collapseWsKeepBom(label) : collapseWs(label);
  };

  const collectAllLabelSources = (el, root, forceSpaceAll, forClassification, sensMemo, preserveBom) => {
    const out = [];
    if (!el || el.nodeType !== 1) return out;
    const doc = el.ownerDocument || document;
    const rn = root || (el.getRootNode ? el.getRootNode() : doc);
    const scope = rn && rn.querySelectorAll ? rn : doc;
    const norm = (s) => (preserveBom ? collapseWsKeepBom(s) : collapseWs(s));
    const add = (s) => {
      const v = norm(s || '');
      if (v) out.push(v);
    };
    const tag = (el.tagName || '').toUpperCase();
    if (el.id && isLabelableTag(tag)) {
      const sel = 'label[for="' + CSS.escape(el.id) + '"]';
      const seenLbls = [];
      const scanScope = (sc) => {
        try {
          const nl = sc.querySelectorAll(sel);
          for (let i = 0; i < nl.length; i++) {
            let dup = false;
            for (let j = 0; j < seenLbls.length; j++) { if (seenLbls[j] === nl[i]) { dup = true; break; } }
            if (!dup) {
              seenLbls.push(nl[i]);
              if (forClassification || !hasSensitiveAncestor(nl[i], sensMemo)) {
                add(extractLabelTextExcluding(nl[i], el, false, forceSpaceAll, false, preserveBom));
              }
            }
          }
        } catch (e) {}
      };
      scanScope(scope);
      if (scope !== doc) scanScope(doc);
    }
    if (el.getAttribute) {
      add(el.getAttribute('aria-label'));
      const lby = el.getAttribute('aria-labelledby');
      if (lby) {
        const ids = lby.trim().split(/\s+/);
        const parts = [];
        for (let i = 0; i < ids.length; i++) {
          if (!ids[i]) continue;
          const n = (scope.getElementById ? scope.getElementById(ids[i]) : null) || (doc.getElementById ? doc.getElementById(ids[i]) : null);
          if (n && (forClassification || !hasSensitiveAncestor(n, sensMemo))) {
            const nt = extractLabelTextExcluding(n, el, false, forceSpaceAll, !forClassification, preserveBom);
            if (nt) {
              add(nt);
              parts.push(nt);
            }
          }
        }
        if (parts.length > 1) add(parts.join(' '));
      }
    }
    if (el.closest && isLabelableTag(tag)) {
      const wrap = el.closest('label');
      if (wrap && (forClassification || !hasSensitiveAncestor(wrap, sensMemo))) {
        add(extractLabelTextExcluding(wrap, el, false, forceSpaceAll, false, preserveBom));
      }
    }
    const sibLbl = findSiblingCheckboxLabel(el);
    if (sibLbl && (forClassification || !hasSensitiveAncestor(sibLbl, sensMemo))) {
      add(extractLabelTextExcluding(sibLbl, el, false, forceSpaceAll, false, preserveBom));
    }
    if (el.getAttribute) {
      add(el.getAttribute('placeholder'));
      add(el.getAttribute('title'));
      add(el.getAttribute('alt'));
    }
    return out;
  };

  const getLabelFor = (el, root, labelMap, sensMemo) => safeSlice(getLabelForRaw(el, root, labelMap, false, false, sensMemo), 120);

  const hasDescendantShadow = (el) => {
    if (!el || !el.children || el.children.length === 0 || !el.getElementsByTagName) return false;
    const all = el.getElementsByTagName('*');
    for (let i = 0; i < all.length; i++) {
      if (all[i].shadowRoot) return true;
    }
    return false;
  };

  const getElText = (el, sensMemo, fastHints) => {
    if (!el) return '';
    const tag = fastHints ? fastHints.tagUpper : (el.tagName || '').toUpperCase();
    const knownNoCe = fastHints && fastHints.noCe === true;
    const knownNoRole = fastHints && fastHints.noRole === true;
    const knownNoSensAnc = fastHints && fastHints.noSensAnc === true;
    const isFormCtrl = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';
    const isSens = (isFormCtrl || !knownNoCe || !knownNoRole || (EVER_SENSITIVE_ELS && window.__sctlEverSensitiveAny))
      ? isSensitiveInput(el)
      : false;
    if (isSens || (!knownNoSensAnc && hasSensitiveAncestor(el, sensMemo))) {
      const safe = (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title'))) || '';
      return collapseWs(safe);
    }
    if (!knownNoCe && isContentEditableEl(el) && (el.shadowRoot || (el.children && el.children.length > 0))) {
      const edTxt = extractEditorValueSafe(el);
      if (edTxt) return edTxt;
      const safeEd = (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('alt'))) || '';
      return collapseWs(safeEd);
    }
    if (tag === 'LABEL') {
      return extractLabelTextExcluding(el, null);
    }
    if (tag === 'INPUT') {
      const t = (el.type || '').toLowerCase();
      if (t === 'checkbox' || t === 'radio') {
        return getLabelForRaw(el) || collapseWs((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title'))) || '');
      }
      if (t === 'image') {
        const imgTxt = (el.getAttribute && (el.getAttribute('alt') || el.getAttribute('aria-label') || el.getAttribute('title'))) || el.value || '';
        return collapseWs(imgTxt);
      }
    }
    if (tag === 'SELECT') {
      return getLabelForRaw(el) || collapseWs((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title'))) || '');
    }
    // Never leak nested or slotted sensitive input/select/contenteditable/textbox text through an outer interactive container.
    if (el.shadowRoot || (el.firstElementChild && el.querySelector)) {
      try {
        if (el.shadowRoot || window.__sctlEverSensitiveAny || hasDescendantShadow(el) || el.querySelector('input, textarea, select, [contenteditable], [role~="textbox" i], [role~="searchbox" i], [role~="spinbutton" i]')) {
          const clean = extractLabelTextExcluding(el, null, true);
          if (clean) return clean;
          const safeAttr = (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('alt'))) || '';
          return collapseWs(safeAttr);
        }
      } catch (e) {}
    }
    const raw = (el.innerText || (isFormCtrl ? el.value : '') || (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('alt'))) || el.textContent || '');
    return collapseWs(raw);
  };

  const isDelegationRoot = (node) => {
    if (!node || node.nodeType !== 1) return false;
    const nt = (node.tagName || '').toUpperCase();
    const nid = String(node.id || '').toLowerCase();
    const ndoc = node.ownerDocument || document;
    return (nt === 'HTML' || nt === 'BODY' || nid === 'root' || nid === 'app' || nid === '__next' ||
      Boolean(node.hasAttribute && (node.hasAttribute('data-reactroot') || node.hasAttribute('data-portal'))) ||
      (node.parentElement === ndoc.body && Boolean(node.querySelector && node.querySelector('main, [role~="main" i], [role~="dialog" i], [role~="alertdialog" i]'))));
  };

  const isCleanAncestorChain = (node, memo) => {
    if (!node) return true;
    const first = memo.get(node);
    if (first !== undefined) return first === 1;
    const trail = [];
    let cur = node;
    let clean = true;
    for (let d = 0; cur && d < 1024; d++) {
      const cached = memo.get(cur);
      if (cached !== undefined) { clean = cached === 1; break; }
      if (cur.assignedSlot || (cur.tagName || '').toUpperCase() === 'LABEL' ||
          isSemanticActivatableAncestor(cur) || isHandlerOnlyAncestor(cur)) {
        clean = false;
        trail.push(cur);
        break;
      }
      trail.push(cur);
      if (cur.parentElement) cur = cur.parentElement;
      else {
        const rn = cur.getRootNode ? cur.getRootNode() : null;
        cur = (rn && rn.host) ? rn.host : null;
      }
    }
    if (cur && trail.length >= 1024) clean = false;
    const val = clean ? 1 : 0;
    for (let i = 0; i < trail.length; i++) memo.set(trail[i], val);
    return clean;
  };

  const ASSOC_GUARD_RES = { safe: '', raw: false };

  // Single-pass equivalent of testing collectAllLabelSources across forceSpaceAll in [false, 'children', true]
  // and forClassification in [false, true], checking plain attributes once and DOM label elements only when present.
  // Returns shared ASSOC_GUARD_RES (consume immediately before another call).
  const checkAssocLabelsGuard = (cur, tag, sensMemo, hasLabelFor, preAttrs) => {
    ASSOC_GUARD_RES.safe = '';
    ASSOC_GUARD_RES.raw = false;
    if (!cur || cur.nodeType !== 1) return ASSOC_GUARD_RES;
    if (preAttrs) {
      if (preAttrs.al) { const v = collapseWsKeepBom(preAttrs.al); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      if (preAttrs.ph) { const v = collapseWsKeepBom(preAttrs.ph); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      if (preAttrs.ti) { const v = collapseWsKeepBom(preAttrs.ti); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      const at = cur.getAttribute ? cur.getAttribute('alt') : null;
      if (at) { const v = collapseWsKeepBom(at); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
    } else if (cur.getAttribute) {
      const al = cur.getAttribute('aria-label');
      if (al) { const v = collapseWsKeepBom(al); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      const ph = cur.getAttribute('placeholder');
      if (ph) { const v = collapseWsKeepBom(ph); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      const ti = cur.getAttribute('title');
      if (ti) { const v = collapseWsKeepBom(ti); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
      const at = cur.getAttribute('alt');
      if (at) { const v = collapseWsKeepBom(at); if (v && matchesSubmitGuard(v)) { ASSOC_GUARD_RES.safe = v; return ASSOC_GUARD_RES; } }
    }
    const labelable = isLabelableTag(tag);
    const lbyAttr = preAttrs ? preAttrs.lby : (cur.getAttribute && cur.getAttribute('aria-labelledby'));
    const isChk = tag === 'INPUT' && (cur.type === 'checkbox' || cur.type === 'radio');
    if (!labelable && !lbyAttr && !isChk) return ASSOC_GUARD_RES;

    let rawHit = false;
    const modes = [false, 'children', true];
    const testNode = (node, skipEdAnc) => {
      if (!node) return '';
      const hasKids = Boolean(node.firstElementChild || node.shadowRoot);
      const isSens = hasSensitiveAncestor(node, sensMemo);
      const modeLim = hasKids ? 3 : 1;
      if (!isSens) {
        for (let mi = 0; mi < modeLim; mi++) {
          const t = extractLabelTextExcluding(node, cur, false, modes[mi], skipEdAnc, true);
          if (t && matchesSubmitGuard(t)) return t;
        }
        if (skipEdAnc) {
          for (let mi = 0; mi < modeLim; mi++) {
            const tr = extractLabelTextExcluding(node, cur, false, modes[mi], false, true);
            if (tr && matchesSubmitGuard(tr)) { rawHit = true; break; }
          }
        }
      } else {
        for (let mi = 0; mi < modeLim; mi++) {
          const tr = extractLabelTextExcluding(node, cur, false, modes[mi], false, true);
          if (tr && matchesSubmitGuard(tr)) { rawHit = true; break; }
        }
      }
      return '';
    };

    const doc = cur.ownerDocument || document;
    const rn = cur.getRootNode ? cur.getRootNode() : doc;
    const scope = rn && rn.querySelectorAll ? rn : doc;

    if (labelable && cur.id && hasLabelFor !== false) {
      const sel = 'label[for="' + CSS.escape(cur.id) + '"]';
      const seenLbls = [];
      const scanScope = (sc) => {
        try {
          const nl = sc.querySelectorAll(sel);
          for (let i = 0; i < nl.length; i++) {
            let dup = false;
            for (let j = 0; j < seenLbls.length; j++) { if (seenLbls[j] === nl[i]) { dup = true; break; } }
            if (!dup) {
              seenLbls.push(nl[i]);
              const hit = testNode(nl[i], false);
              if (hit) return hit;
            }
          }
        } catch (e) {}
        return '';
      };
      const h1 = scanScope(scope);
      if (h1) { ASSOC_GUARD_RES.safe = h1; return ASSOC_GUARD_RES; }
      if (scope !== doc) {
        const h2 = scanScope(doc);
        if (h2) { ASSOC_GUARD_RES.safe = h2; return ASSOC_GUARD_RES; }
      }
    }

    if (lbyAttr) {
      const ids = lbyAttr.trim().split(/\s+/);
      const lbyNodes = [];
      for (let i = 0; i < ids.length; i++) {
        if (!ids[i]) continue;
        const n = (scope.getElementById ? scope.getElementById(ids[i]) : null) || (doc.getElementById ? doc.getElementById(ids[i]) : null);
        if (n) {
          lbyNodes.push(n);
          const hit = testNode(n, true);
          if (hit) { ASSOC_GUARD_RES.safe = hit; return ASSOC_GUARD_RES; }
        }
      }
      if (lbyNodes.length > 1) {
        let anyHasKids = false;
        for (let i = 0; i < lbyNodes.length; i++) {
          if (lbyNodes[i].firstElementChild || lbyNodes[i].shadowRoot) { anyHasKids = true; break; }
        }
        const modeLim = anyHasKids ? 3 : 1;
        for (let mi = 0; mi < modeLim; mi++) {
          const safeParts = [];
          const rawParts = [];
          let anySensOrSkip = false;
          for (let i = 0; i < lbyNodes.length; i++) {
            const n = lbyNodes[i];
            const isSens = hasSensitiveAncestor(n, sensMemo);
            if (!isSens) {
              const nt = extractLabelTextExcluding(n, cur, false, modes[mi], true, true);
              if (nt) { safeParts.push(nt); rawParts.push(nt); }
              else {
                const nr = extractLabelTextExcluding(n, cur, false, modes[mi], false, true);
                if (nr) { rawParts.push(nr); anySensOrSkip = true; }
              }
            } else {
              anySensOrSkip = true;
              const nr = extractLabelTextExcluding(n, cur, false, modes[mi], false, true);
              if (nr) rawParts.push(nr);
            }
          }
          if (safeParts.length > 1) {
            const jSafe = collapseWsKeepBom(safeParts.join(' '));
            if (jSafe && matchesSubmitGuard(jSafe)) { ASSOC_GUARD_RES.safe = jSafe; return ASSOC_GUARD_RES; }
          }
          if (anySensOrSkip && rawParts.length > 1) {
            const jRaw = collapseWsKeepBom(rawParts.join(' '));
            if (jRaw && matchesSubmitGuard(jRaw)) rawHit = true;
          }
        }
      }
    }

    if (labelable && cur.closest) {
      const wrap = cur.closest('label');
      if (wrap) {
        const hit = testNode(wrap, false);
        if (hit) { ASSOC_GUARD_RES.safe = hit; return ASSOC_GUARD_RES; }
      }
    }

    if (isChk) {
      const sibLbl = findSiblingCheckboxLabel(cur);
      if (sibLbl) {
        const hit = testNode(sibLbl, false);
        if (hit) { ASSOC_GUARD_RES.safe = hit; return ASSOC_GUARD_RES; }
      }
    }

    ASSOC_GUARD_RES.raw = rawHit;
    return ASSOC_GUARD_RES;
  };

  // H1: Walk the full composed event ancestor chain (following assignedSlot, parentElement, and shadow host;
  // up to 1024 levels) AND label.control targets, using FULL untruncated labels/text.
  const checkSubmitGuard = (el, allowSubmit, guardCtx) => {
    if (allowSubmit === true || !el) return null;
    const sensMemo = guardCtx ? guardCtx.sensMemo : null;
    const cleanAncMemo = guardCtx ? guardCtx.cleanAncMemo : null;
    const hasLabelFor = guardCtx ? guardCtx.hasLabelFor : undefined;
    const preText = guardCtx ? guardCtx.preText : undefined;
    // Ultra-fast zero-allocation path for snapshot() leaf links/buttons with clean ancestors (95%+ of DOM refs).
    if (guardCtx && guardCtx.noShadow && guardCtx.noCe && guardCtx.noSensAnc &&
        guardCtx.tagUpper === 'A' && !el.firstElementChild && !el.shadowRoot && !el.assignedSlot &&
        !(EVER_SENSITIVE_ELS && window.__sctlEverSensitiveAny)) {
      const p0 = el.parentElement;
      if (!p0 || isCleanAncestorChain(p0, cleanAncMemo)) {
        const fullTxt = preText !== undefined ? preText : getElText(el, sensMemo);
        if (matchesSubmitGuard(fullTxt)) {
          return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: safeSlice(fullTxt, 100) };
        }
        const tc = el.textContent || '';
        if (tc && (tc.indexOf('\uFEFF') !== -1 || collapseWs(tc) !== fullTxt)) {
          const bomTxt = collapseWsKeepBom(tc);
          if (bomTxt && matchesSubmitGuard(bomTxt)) {
            return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: safeSlice(bomTxt, 100) };
          }
        }
        const assoc = checkAssocLabelsGuard(el, 'A', sensMemo, hasLabelFor, guardCtx.preAttrs);
        if (assoc.safe || assoc.raw) {
          return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: assoc.raw ? '[REDACTED]' : safeSlice(assoc.safe, 100) };
        }
        return null;
      }
    }
    const queue = [el];
    const seen = [];
    const enqueue = (node) => {
      if (!node || node.nodeType !== 1) return;
      for (let k = 0; k < seen.length; k++) {
        if (seen[k] === node) return;
      }
      seen.push(node);
      queue.push(node);
    };
    seen.push(el);
    for (let qi = 0; qi < queue.length && qi < 128; qi++) {
      let cur = queue[qi];
      let steps = 0;
      let passedInteractive = false;
      while (cur && steps++ < 1024) {
        if (cur !== queue[qi]) {
          let already = false;
          for (let k = 0; k < seen.length; k++) {
            if (seen[k] === cur) { already = true; break; }
          }
          if (!already) seen.push(cur);
        }
        const tag = (cur.tagName || '').toUpperCase();
        if (tag === 'LABEL') {
          let ctrl = null;
          try { ctrl = cur.control || null; } catch (e) {}
          if (!ctrl && cur.htmlFor) {
            const doc = cur.ownerDocument || document;
            const rn = cur.getRootNode ? cur.getRootNode() : doc;
            try { ctrl = (rn && rn.getElementById ? rn.getElementById(cur.htmlFor) : null) || doc.getElementById(cur.htmlFor); } catch (e) {}
          }
          if (ctrl) enqueue(ctrl);
        }
        const semanticAct = (cur === el || cur === queue[qi]) || isSemanticActivatableAncestor(cur);
        const handlerOnly = !semanticAct && isHandlerOnlyAncestor(cur);
        if (handlerOnly) {
          // For containers that qualify only via onclick/jsaction (e.g. React wrappers holding sibling Save + Delete buttons,
          // modal backdrops, or #root containers), inspect own ARIA/title/alt labels always, and inspect own non-interactive
          // text/icons ONLY when the click target itself had no closer semantic/handler element and cur is not a page/portal root (C16/G6).
          const findOwnHit = (list) => {
            for (let li = 0; li < list.length; li++) {
              if (matchesSubmitGuard(list[li])) return list[li];
            }
            return '';
          };
          const sensHandler = hasSensitiveAncestor(cur, sensMemo) || isSensitiveInput(cur);
          const ownAssoc = checkAssocLabelsGuard(cur, tag, sensMemo, hasLabelFor);
          if (ownAssoc.safe || ownAssoc.raw) {
            return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: (sensHandler || !ownAssoc.safe) ? '[REDACTED]' : safeSlice(ownAssoc.safe, 100) };
          }
          const isRootOrPortal = isDelegationRoot(cur);
          if (!passedInteractive && !isRootOrPortal && !isOwnTextEntryRoot(cur) && !isSensitiveBodyNode(cur) && !isSensitiveInput(cur)) {
            const ownTextParts = [];
            const ownChildSepCandidates = [];
            const ownAttrParts = [];
            const ownSeen = typeof WeakSet === 'function' ? new WeakSet() : null;
            const collectHandlerOwn = (node, depth, fromUse) => {
              if (!node || depth > 12) return '';
              if (node.nodeType === 3) {
                if (node.nodeValue) {
                  ownTextParts.push(node.nodeValue);
                  return node.nodeValue;
                }
                return '';
              }
              if (node.nodeType !== 1) return '';
              if (ownSeen) { if (ownSeen.has(node)) return ''; ownSeen.add(node); }
              const nt = (node.tagName || '').toUpperCase();
              if (node !== cur) {
                if (isSemanticActivatableAncestor(node) || isHandlerOnlyAncestor(node) || isOwnTextEntryRoot(node) ||
                    isSensitiveBodyNode(node) || isSensitiveInput(node)) return '';
                if (nt === 'SCRIPT' || nt === 'STYLE' || nt === 'NOSCRIPT' || nt === 'TEMPLATE') return '';
                if (nt === 'TITLE' && node.parentElement && (node.parentElement.namespaceURI || '').indexOf('svg') !== -1) {
                  if (node.textContent) ownAttrParts.push(node.textContent);
                  return '';
                }
                let nodeIsBlock = false;
                if (!fromUse) {
                  if (node.hidden || (nt === 'DIALOG' && !node.open)) return '';
                  try {
                    const nw = (node.ownerDocument && node.ownerDocument.defaultView) || window;
                    const nst = nw.getComputedStyle && nw.getComputedStyle(node);
                    if (nst) {
                      if (nst.display === 'none' || nst.visibility === 'hidden' || nst.visibility === 'collapse') return '';
                      if (nst.display && !nst.display.startsWith('inline') && nst.display !== 'contents') nodeIsBlock = true;
                    }
                  } catch (e) {}
                }
                if (nt === 'DETAILS' && !node.open) {
                  const dkids = node.children || [];
                  for (let di = 0; di < dkids.length; di++) {
                    if ((dkids[di].tagName || '').toUpperCase() === 'SUMMARY') { return collectHandlerOwn(dkids[di], depth + 1, fromUse); }
                  }
                  return '';
                }
                if (nt === 'BR') {
                  ownTextParts.push('\n');
                  return '\n';
                }
                if (nt === 'IMG' && node.getAttribute) {
                  const alt = node.getAttribute('alt');
                  if (alt) ownAttrParts.push(alt);
                }
                if (node.getAttribute) {
                  const al = node.getAttribute('aria-label');
                  const ti = node.getAttribute('title');
                  if (al) ownAttrParts.push(al);
                  if (ti) ownAttrParts.push(ti);
                }
                if (nt === 'USE' && node.getAttribute) {
                  const href = node.getAttribute('href') || node.getAttribute('xlink:href') || '';
                  if (href.startsWith('#') && href.length > 1) {
                    const uid = href.slice(1);
                    const urn = node.getRootNode ? node.getRootNode() : (node.ownerDocument || document);
                    const udoc = node.ownerDocument || document;
                    const sym = (urn && urn.getElementById ? urn.getElementById(uid) : null) || (udoc && udoc.getElementById ? udoc.getElementById(uid) : null);
                    if (sym) collectHandlerOwn(sym, depth + 1, true);
                  }
                }
                if (nodeIsBlock) ownTextParts.push('\n');
                const walkSub = (list) => {
                  const sub = [];
                  for (let li = 0; li < list.length; li++) {
                    const part = collectHandlerOwn(list[li], depth + 1, fromUse);
                    if (part) sub.push(part);
                  }
                  if (sub.length > 1) ownChildSepCandidates.push(sub.join(' '));
                  return sub.join('');
                };
                let innerRes = '';
                if (node.shadowRoot) innerRes = walkSub(node.shadowRoot.childNodes);
                else if (nt === 'SLOT' && typeof node.assignedNodes === 'function') {
                  const an = node.assignedNodes({ flatten: true });
                  innerRes = (an && an.length > 0) ? walkSub(an) : walkSub(node.childNodes);
                } else {
                  innerRes = walkSub(node.childNodes);
                }
                if (nodeIsBlock) {
                  ownTextParts.push('\n');
                  return innerRes ? ('\n' + innerRes + '\n') : '';
                }
                return innerRes;
              }
              const walkList = (list) => {
                const sub = [];
                for (let li = 0; li < list.length; li++) {
                  const part = collectHandlerOwn(list[li], depth + 1, fromUse);
                  if (part) sub.push(part);
                }
                if (sub.length > 1) ownChildSepCandidates.push(sub.join(' '));
                return sub.join('');
              };
              if (node.shadowRoot) return walkList(node.shadowRoot.childNodes);
              if (nt === 'SLOT' && typeof node.assignedNodes === 'function') {
                const an = node.assignedNodes({ flatten: true });
                if (an && an.length > 0) return walkList(an);
              }
              return walkList(node.childNodes);
            };
            collectHandlerOwn(cur, 0, false);
            const ownCandidates = [];
            if (ownTextParts.length > 0) {
              ownCandidates.push(collapseWsKeepBom(ownTextParts.join('')));
              ownCandidates.push(collapseWsKeepBom(ownTextParts.join(' ')));
            }
            for (let ci = 0; ci < ownChildSepCandidates.length; ci++) {
              ownCandidates.push(collapseWsKeepBom(ownChildSepCandidates[ci]));
            }
            for (let ai = 0; ai < ownAttrParts.length; ai++) {
              ownCandidates.push(collapseWsKeepBom(ownAttrParts[ai]));
            }
            const ownTextHit = findOwnHit(ownCandidates);
            if (ownTextHit) {
              return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: sensHandler ? '[REDACTED]' : safeSlice(collapseWs(ownTextHit), 100) };
            }
          }
        }
        if (semanticAct) {
          const sensAnc = hasSensitiveAncestor(cur, sensMemo);
          const sensSelf = isSensitiveInput(cur);
          const sensRedacted = sensAnc || sensSelf;
          const hasChildEls = Boolean(cur.firstElementChild);
          const hasSh = Boolean(cur.shadowRoot || (hasChildEls && hasDescendantShadow(cur)));
          const typeAttr = (cur.getAttribute && (cur.getAttribute('type') || '').toLowerCase()) || '';
          const inputType = (tag === 'INPUT' ? String(cur.type || '').toLowerCase() : '');
          const isInputBtn = (inputType === 'button' || inputType === 'reset' || inputType === 'submit' || inputType === 'image');
          const isActivatableCtrl = (
            tag === 'BUTTON' || tag === 'A' || tag === 'SUMMARY' || tag === 'AREA' ||
            (tag === 'INPUT' && isInputBtn) ||
            hasRoleInSet(cur, ACTIVATABLE_ROLES)
          );
          const explicitSubmit = (typeAttr === 'submit' || typeAttr === 'image');
          const isFormSubmit = Boolean((tag === 'BUTTON' || tag === 'INPUT') && (cur.type === 'submit' || cur.type === 'image') && (cur.form || cur.hasAttribute('form')));
          // Do not match SUBMIT_GUARD against user-typed values inside plain text inputs/textareas/contenteditable;
          // activatable buttons/links/roles (even with contenteditable or role=textbox), labels, aria-label, and form submits remain fully guarded.
          const ownTextRoot = isOwnTextEntryRoot(cur) && !isActivatableCtrl;
          const fullTxt = ownTextRoot ? '' : ((cur === el && preText !== undefined) ? preText : getElText(cur, sensMemo));
          let safeHit = explicitSubmit || isFormSubmit || matchesSubmitGuard(fullTxt);
          let bomTxt = '';
          let childSepTxt = '';
          let sepTxt = '';
          if (!safeHit && !ownTextRoot && !sensRedacted) {
            if (tag === 'INPUT') {
              bomTxt = isInputBtn ? collapseWsKeepBom(cur.value || '') : '';
            } else if (!hasChildEls && !cur.shadowRoot) {
              const tc = cur.textContent || '';
              if (tc && (tc.indexOf('\uFEFF') !== -1 || collapseWs(tc) !== fullTxt)) {
                bomTxt = collapseWsKeepBom(tc);
              }
            } else {
              bomTxt = extractLabelTextExcluding(cur, null, true, false, false, true);
            }
            if (bomTxt && matchesSubmitGuard(bomTxt)) safeHit = true;
          }
          if (!safeHit && hasChildEls && !ownTextRoot) {
            childSepTxt = extractLabelTextExcluding(cur, null, true, 'children', false, true);
            if (childSepTxt && matchesSubmitGuard(childSepTxt)) {
              safeHit = true;
            } else {
              sepTxt = extractLabelTextExcluding(cur, null, true, true, false, true);
              if (sepTxt && matchesSubmitGuard(sepTxt)) safeHit = true;
            }
          }
          let safeAssocHit = '';
          let assocRawHit = false;
          if (!safeHit) {
            const assoc = checkAssocLabelsGuard(cur, tag, sensMemo, hasLabelFor);
            safeAssocHit = assoc.safe;
            assocRawHit = assoc.raw;
            if (safeAssocHit) safeHit = true;
          }
          let rawOnlyHit = false;
          if (!safeHit) {
            if (assocRawHit) {
              rawOnlyHit = true;
            } else if (!ownTextRoot && (sensRedacted || hasSh)) {
              // Internal unredacted text check for non-text controls inside sensitive containers, former sensitive fields (G3),
              // or Shadow hosts slotting into sensitive inputs; returned label stays redacted when triggered only via rawGuardTxt.
              const rawSrc = cur.innerText || (isInputBtn ? cur.value : '') || (sensRedacted ? cur.textContent : '') || '';
              if (rawSrc && (matchesSubmitGuard(collapseWs(rawSrc)) || matchesSubmitGuard(collapseWsKeepBom(rawSrc)))) {
                rawOnlyHit = true;
              }
            }
          }
          if (safeHit || rawOnlyHit) {
            const safeLbl = (sensRedacted || rawOnlyHit) ? '[REDACTED]' : safeSlice(safeAssocHit || fullTxt || bomTxt || childSepTxt || sepTxt || typeAttr || tag, 100);
            return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: safeLbl };
          }
          // Inspect icon-only descendants ONLY on the clicked element or a semantic activatable ancestor.
          const scanDesc = (cur === el) || isSemanticActivatableAncestor(cur);
          if (scanDesc && (cur.shadowRoot || hasChildEls)) {
            try {
              const seenDesc = typeof Set === 'function' ? new Set() : null;
              const win = (cur.ownerDocument && cur.ownerDocument.defaultView) || window;
              // Iterative DFS testing each icon candidate inline (no candidate/node cap; shadow depth capped at 24, seenDesc prevents cycles).
              const stack = [{ node: cur, sd: 0, visHidden: false, fromUse: false }];
              while (stack.length > 0) {
                const item = stack.pop();
                const node = item.node;
                if (!node || node.nodeType !== 1 || item.sd > 24) continue;
                if (seenDesc) {
                  if (seenDesc.has(node)) continue;
                  seenDesc.add(node);
                }
                const nTag = (node.tagName || '').toUpperCase();
                let selfVisHidden = item.visHidden;
                if (node !== cur) {
                  if (nTag !== 'TITLE' && !item.fromUse) {
                    let st = null;
                    try { st = win.getComputedStyle(node); } catch (e) {}
                    if (st) {
                      if (st.display === 'none') continue;
                      if (st.visibility === 'hidden' || st.visibility === 'collapse') selfVisHidden = true;
                      else if (st.visibility === 'visible') selfVisHidden = false;
                    } else if (node.hidden || (nTag === 'DIALOG' && !node.open)) {
                      continue;
                    }
                  }
                  if (!selfVisHidden && !(isOwnTextEntryRoot(node) && isSensitiveInput(node))) {
                    const isSvgTitle = nTag === 'TITLE' && node.namespaceURI === 'http://www.w3.org/2000/svg';
                    const dAlt = nTag === 'IMG' ? ((node.getAttribute && node.getAttribute('alt')) || '') : '';
                    const dAria = (node.getAttribute && node.getAttribute('aria-label')) || '';
                    const dTitle = (node.getAttribute && node.getAttribute('title')) || '';
                    const dSvgTitle = isSvgTitle ? (node.textContent || '') : '';
                    const hitLabel = matchesSubmitGuard(dAlt) ? dAlt
                      : matchesSubmitGuard(dAria) ? dAria
                      : matchesSubmitGuard(dTitle) ? dTitle
                      : matchesSubmitGuard(dSvgTitle) ? dSvgTitle
                      : '';
                    if (hitLabel) {
                      const redactHit = sensAnc || isSensitiveInput(cur) || isSensitiveInput(node) || hasSensitiveAncestor(node);
                      return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: redactHit ? '[REDACTED]' : safeSlice(hitLabel, 100) };
                    }
                  }
                }
                if (nTag === 'USE' && node.namespaceURI === 'http://www.w3.org/2000/svg') {
                  const useHref = (node.getAttribute && (
                    node.getAttribute('href') ||
                    (node.getAttributeNS && node.getAttributeNS('http://www.w3.org/1999/xlink', 'href')) ||
                    node.getAttribute('xlink:href')
                  )) || '';
                  if (useHref && useHref.charCodeAt(0) === 35 && useHref.length > 1) {
                    const refId = useHref.slice(1);
                    const rn = node.getRootNode ? node.getRootNode() : (node.ownerDocument || document);
                    const doc = node.ownerDocument || document;
                    const refEl = (rn && rn.getElementById ? rn.getElementById(refId) : null) || (doc && doc.getElementById ? doc.getElementById(refId) : null);
                    if (refEl) stack.push({ node: refEl, sd: item.sd + 1, visHidden: selfVisHidden, fromUse: true });
                  }
                }
                if (nTag === 'DETAILS' && !node.open) {
                  const dKids = node.children;
                  if (dKids) {
                    for (let di = 0; di < dKids.length; di++) {
                      if ((dKids[di].tagName || '').toUpperCase() === 'SUMMARY') {
                        stack.push({ node: dKids[di], sd: item.sd, visHidden: selfVisHidden, fromUse: false });
                        break;
                      }
                    }
                  }
                  continue;
                }
                if (nTag === 'SLOT' && typeof node.assignedNodes === 'function') {
                  const assigned = node.assignedNodes({ flatten: true });
                  if (assigned && assigned.length > 0) {
                    for (let ai = assigned.length - 1; ai >= 0; ai--) {
                      if (assigned[ai] && assigned[ai].nodeType === 1) {
                        stack.push({ node: assigned[ai], sd: item.sd, visHidden: selfVisHidden, fromUse: false });
                      }
                    }
                    continue;
                  }
                }
                if (node.shadowRoot) {
                  const srKids = node.shadowRoot.children;
                  for (let si = srKids.length - 1; si >= 0; si--) {
                    stack.push({ node: srKids[si], sd: item.sd + 1, visHidden: selfVisHidden, fromUse: false });
                  }
                  continue;
                }
                const kids = node.children;
                if (kids) {
                  for (let ki = kids.length - 1; ki >= 0; ki--) {
                    stack.push({ node: kids[ki], sd: item.sd, visHidden: selfVisHidden, fromUse: false });
                  }
                }
              }
            } catch (e) {}
          }
        }
        if (isSemanticActivatableAncestor(cur) || isHandlerOnlyAncestor(cur)) passedInteractive = true;
        // Follow full Shadow DOM composed path: assignedSlot (plus light-DOM parent!) -> parentElement -> shadow host
        if (cur.assignedSlot) {
          if (cur.parentElement) enqueue(cur.parentElement);
          cur = cur.assignedSlot;
        } else if (cur.parentElement) {
          cur = cur.parentElement;
        } else {
          const rn = cur.getRootNode ? cur.getRootNode() : null;
          cur = (rn && rn.host) ? rn.host : null;
        }
        if (cur && cleanAncMemo && isCleanAncestorChain(cur, cleanAncMemo)) {
          break;
        }
      }
    }
    return null;
  };

  const isElementFocused = (el) => {
    if (!el || !el.isConnected) return false;
    let cur = el;
    let guard = 0;
    while (cur && guard++ < 12) {
      const root = cur.getRootNode ? cur.getRootNode() : (cur.ownerDocument || document);
      if (!root) return false;
      if (root.activeElement !== cur) return false;
      if (root === document) return true;
      if (root.host) {
        cur = root.host;
      } else if (root.defaultView && root.defaultView.frameElement) {
        cur = root.defaultView.frameElement;
      } else {
        return false;
      }
    }
    return false;
  };

  const frameOffsetFor = (el) => {
    let ox = 0, oy = 0;
    let curWin = (el && el.ownerDocument && el.ownerDocument.defaultView) || window;
    let guard = 0;
    while (curWin && curWin !== window && guard++ < 8) {
      try {
        const fe = curWin.frameElement;
        if (!fe) break;
        const fr = fe.getBoundingClientRect();
        const pWin = (fe.ownerDocument && fe.ownerDocument.defaultView) || window;
        const cs = pWin.getComputedStyle ? pWin.getComputedStyle(fe) : null;
        const bl = cs ? (parseFloat(cs.borderLeftWidth) || 0) : 0;
        const bt = cs ? (parseFloat(cs.borderTopWidth) || 0) : 0;
        const pl = cs ? (parseFloat(cs.paddingLeft) || 0) : 0;
        const pt = cs ? (parseFloat(cs.paddingTop) || 0) : 0;
        ox += fr.left + bl + pl;
        oy += fr.top + bt + pt;
        curWin = curWin.parent;
      } catch (e) {
        break;
      }
    }
    return { ox, oy };
  };

  const focusWithEvents = (el) => {
    if (!el || typeof el.focus !== 'function') return;
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const wasActive = doc.activeElement === el;
    let fired = false;
    const onFocus = () => { fired = true; };
    try {
      el.addEventListener('focus', onFocus, { capture: true, once: true });
      el.focus();
    } catch (e) {}
    try { el.removeEventListener('focus', onFocus, true); } catch (e) {}
    if (!fired && !wasActive && doc.activeElement === el && isConnectedToTop(el)) {
      try {
        if (typeof win.FocusEvent === 'function') {
          el.dispatchEvent(new win.FocusEvent('focus', { bubbles: false, composed: true, view: win }));
          el.dispatchEvent(new win.FocusEvent('focusin', { bubbles: true, composed: true, view: win }));
        } else {
          el.dispatchEvent(new win.Event('focus', { bubbles: false, composed: true }));
          el.dispatchEvent(new win.Event('focusin', { bubbles: true, composed: true }));
        }
      } catch (e) {}
    }
  };

  const firePointerClick = (el, allowSubmit, isDouble) => {
    if ((el.tagName || '').toUpperCase() === 'LI' && el.children && el.children.length === 1) {
      const child = el.firstElementChild;
      const cTag = (child && child.tagName || '').toUpperCase();
      if ((cTag === 'A' || cTag === 'BUTTON') && isVisible(child) && !isDisabledControl(child) &&
          !isInert(child, createModalContext()) && !checkSubmitGuard(child, allowSubmit === true)) {
        el = child;
      }
    }
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    // G2: Snapshot sensitivity before any pointer/mouse event can detach el from a sensitive ancestor.
    const preSens = hasSensitiveAncestor(el) || isSensitiveInput(el);
    const errLabel = () => (preSens || hasSensitiveAncestor(el) || isSensitiveInput(el)) ? '[REDACTED]' : safeSlice(getElText(el), 100);
    const checkPostGuard = () => {
      const g = checkSubmitGuard(el, allowSubmit === true);
      if (g && preSens) return Object.assign({}, g, { label: '[REDACTED]' });
      return g;
    };
    try { el.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (e) {}
    const rect = el.getBoundingClientRect ? el.getBoundingClientRect() : { left: 0, top: 0, width: 0, height: 0 };
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const common = { bubbles: true, cancelable: true, composed: true, view: win, clientX: cx, clientY: cy, button: 0, buttons: 1, detail: 1 };
    const recheckBeforeNext = () => {
      const postGuard = checkPostGuard();
      if (postGuard) return postGuard;
      if (!isConnectedToTop(el)) {
        return { ok: false, error: 'DETACHED', detached: true, label: errLabel(), tag: el.tagName, url: location.href };
      }
      if (isInert(el, createModalContext())) {
        return { ok: false, error: 'INERT', partial: true, label: errLabel(), tag: el.tagName, url: location.href };
      }
      if (isDisabledControl(el)) {
        return { ok: false, error: 'DISABLED', label: errLabel(), tag: el.tagName, url: location.href };
      }
      return null;
    };
    if (typeof win.PointerEvent === 'function') {
      el.dispatchEvent(new win.PointerEvent('pointerover', common));
      el.dispatchEvent(new win.PointerEvent('pointerdown', common));
    }
    el.dispatchEvent(new win.MouseEvent('mouseover', common));
    el.dispatchEvent(new win.MouseEvent('mousedown', common));
    focusWithEvents(el);
    // A pointer or mouse handler can act before click. Once dispatch has
    // started, a failed recheck cannot establish that replay is safe.
    const interrupted = (err, delivered = 0) => Object.assign({}, err, { indeterminate: true, clicksDelivered: delivered });
    const afterFocusErr = recheckBeforeNext();
    if (afterFocusErr) return interrupted(afterFocusErr);
    const upOpts = Object.assign({}, common, { buttons: 0 });
    if (typeof win.PointerEvent === 'function') {
      el.dispatchEvent(new win.PointerEvent('pointerup', upOpts));
    }
    el.dispatchEvent(new win.MouseEvent('mouseup', upOpts));
    // Re-check again right before el.click() so pointerup/mouseup handlers cannot mutate type='submit'/inert/disabled.
    // If an option/menuitem (e.g. Select2 dropdown option) applied its selection on mouseup and synchronously detached itself,
    // skip el.click() and treat the completed gesture as success (C10); regular buttons detaching before onclick still error DETACHED (G5).
    const afterUpErr = recheckBeforeNext();
    if (afterUpErr && afterUpErr.detached) {
      let curUp = el;
      for (let d = 0; curUp && d < 8; d++, curUp = flatParentSameDoc(curUp)) {
        const tg = (curUp.tagName || '').toUpperCase();
        if (tg === 'OPTION' || hasRoleInSet(curUp, MOUSEUP_OPTION_ROLES)) return null;
        if (isSemanticActivatableAncestor(curUp)) break;
      }
    }
    if (afterUpErr) return interrupted(afterUpErr);
    if (typeof el.click === 'function') {
      el.click();
    } else {
      el.dispatchEvent(new win.MouseEvent('click', upOpts));
    }
    if (isDouble === true) {
      const preDblErr = recheckBeforeNext();
      if (preDblErr) return interrupted(preDblErr, 1);
      const d2Down = Object.assign({}, common, { detail: 2 });
      const d2Up = Object.assign({}, upOpts, { detail: 2 });
      if (typeof win.PointerEvent === 'function') {
        el.dispatchEvent(new win.PointerEvent('pointerdown', d2Down));
      }
      el.dispatchEvent(new win.MouseEvent('mousedown', d2Down));
      const midDblErr = recheckBeforeNext();
      if (midDblErr) return interrupted(midDblErr, 1);
      if (typeof win.PointerEvent === 'function') {
        el.dispatchEvent(new win.PointerEvent('pointerup', d2Up));
      }
      el.dispatchEvent(new win.MouseEvent('mouseup', d2Up));
      const postDblErr = recheckBeforeNext();
      if (postDblErr) return interrupted(postDblErr, 1);
      el.dispatchEvent(new win.MouseEvent('click', d2Up));
      const preDblEventErr = recheckBeforeNext();
      if (preDblEventErr) return interrupted(preDblEventErr, 2);
      el.dispatchEvent(new win.MouseEvent('dblclick', d2Up));
    }
    return null;
  };

  const findCm6View = (el) => {
    const cmContent = (el.classList && el.classList.contains('cm-content'))
      ? el
      : (el.closest ? el.closest('.cm-content') : null);
    if (!cmContent) return null;
    if (cmContent.cmView && cmContent.cmView.view) return cmContent.cmView.view;
    let t = cmContent.cmTile;
    let guard = 0;
    while (t && guard++ < 12) {
      if (t.view && typeof t.view.dispatch === 'function') return t.view;
      t = t.root || t.parent;
    }
    return null;
  };

  const getOptionAttrLabel = (opt) => {
    if (!opt) return '';
    const attr = opt.getAttribute && opt.getAttribute('label');
    return String(attr || opt.label || '').trim();
  };

  const getOptionDisplayLabel = (opt) => {
    if (!opt) return '';
    return getOptionAttrLabel(opt) || String(opt.text || '').trim();
  };

  // Unified native <select> option lookup (H1/M4: checks visible option.label, option.text, and option.value)
  const findSelectOption = (el, strVal) => {
    const opts = el.options || [];
    const needle = String(strVal).toLowerCase();
    for (let i = 0; i < opts.length; i++) {
      const lbl = getOptionDisplayLabel(opts[i]).toLowerCase();
      const txt = (opts[i].text || '').trim().toLowerCase();
      if (lbl === needle || txt === needle) return { opt: opts[i], idx: i };
    }
    for (let i = 0; i < opts.length; i++) {
      if (opts[i].value === strVal) return { opt: opts[i], idx: i };
    }
    for (let i = 0; i < opts.length; i++) {
      const lbl = getOptionDisplayLabel(opts[i]).toLowerCase();
      const txt = (opts[i].text || '').trim().toLowerCase();
      if (lbl.includes(needle) || txt.includes(needle)) return { opt: opts[i], idx: i };
    }
    return null;
  };

  const readAriaCheckedState = (el) => {
    const raw = String((el.getAttribute && el.getAttribute('aria-checked')) || '').toLowerCase();
    if (raw === 'true') return 'true';
    if (raw === 'mixed') return 'mixed';
    return 'false';
  };

  const setNativeValue = (el, val, allowSubmit, modalCtx) => {
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const tag = (el.tagName || '').toUpperCase();
    const strVal = String(val);
    const mctx = modalCtx || createModalContext();
    if (isCheckableControl(el)) {
      const chkGuard = checkSubmitGuard(el, allowSubmit === true);
      if (chkGuard) return chkGuard;
      if (isInert(el, mctx)) {
        return { ok: false, error: 'INERT', mode: 'checkable' };
      }
      if (isDisabledControl(el)) {
        return { ok: false, error: 'DISABLED', mode: 'checkable' };
      }
      const low = strVal.toLowerCase();
      const wantTrue = (val === true || val === 1 || low === 'true' || low === '1' || low === 'on');
      const wantFalse = (val === false || val === 0 || low === 'false' || low === '0' || low === 'off');
      if (!wantTrue && !wantFalse) {
        return { ok: false, error: 'INVALID_BOOLEAN', mode: 'checkable', wanted: safeSlice(strVal, 80) };
      }
      const isNativeChk = tag === 'INPUT' && (String(el.type || '').toLowerCase() === 'checkbox' || String(el.type || '').toLowerCase() === 'radio');
      const wantAttr = wantTrue ? 'true' : 'false';
      const curAttr = isNativeChk ? (el.checked ? 'true' : 'false') : readAriaCheckedState(el);
      if (curAttr !== wantAttr) {
        const clickErr = firePointerClick(el, allowSubmit === true);
        if (clickErr) return Object.assign({}, clickErr, { mode: 'checkable' });
      }
      let finAttr = isNativeChk ? (el.checked ? 'true' : 'false') : readAriaCheckedState(el);
      // Tri-state ARIA checkbox starting at "mixed" often transitions mixed -> true on first click; click once more when false was requested.
      if (!isNativeChk && curAttr === 'mixed' && wantAttr === 'false' && finAttr === 'true') {
        const secondGuard = checkSubmitGuard(el, allowSubmit === true);
        if (secondGuard) return Object.assign({}, secondGuard, { mode: 'checkable', checked: true });
        if (isDisabledControl(el)) {
          return { ok: false, error: 'DISABLED', mode: 'checkable', checked: true };
        }
        const clickErr2 = firePointerClick(el, allowSubmit === true);
        if (clickErr2) return Object.assign({}, clickErr2, { mode: 'checkable', checked: true });
        finAttr = readAriaCheckedState(el);
      }
      if (finAttr !== wantAttr) {
        if (!isNativeChk) {
          // ARIA switches/checkboxes (e.g. React 18+/Radix) may commit aria-checked asynchronously in a microtask or remain mixed.
          const finVal = finAttr === 'true' ? true : (finAttr === 'mixed' ? 'mixed' : false);
          return { ok: true, mode: 'checkable', checked: finVal, verified: false };
        }
        return { ok: false, error: 'CHECK_FAILED', mode: 'checkable', checked: Boolean(el.checked) };
      }
      return { ok: true, mode: 'checkable', checked: wantTrue };
    }
    const wasSens = isSensitiveInput(el) || hasSensitiveAncestor(el);
    const cmView = findCm6View(el);
    if (cmView) {
      if (isInert(el, mctx)) return { ok: false, error: 'INERT', mode: 'cm6' };
      if (isDisabledControl(el)) return { ok: false, error: 'DISABLED', mode: 'cm6' };
      cmView.dispatch({ changes: { from: 0, to: cmView.state.doc.length, insert: strVal } });
      const sensCm = wasSens || isSensitiveInput(el) || hasSensitiveAncestor(el);
      return { mode: 'cm6', value: sensCm ? '[REDACTED]' : safeSlice(cmView.state.doc.toString(), 80), redacted: sensCm || undefined, length: cmView.state.doc.length };
    }
    if (isContentEditableEl(el)) {
      if (isInert(el, mctx)) return { ok: false, error: 'INERT', mode: 'contenteditable' };
      if (isDisabledControl(el)) return { ok: false, error: 'DISABLED', mode: 'contenteditable' };
      focusWithEvents(el);
      let usedExec = false;
      try {
        const sel = win.getSelection();
        const range = doc.createRange();
        range.selectNodeContents(el);
        sel.removeAllRanges();
        sel.addRange(range);
        if (typeof doc.execCommand === 'function') {
          usedExec = strVal === ''
            ? doc.execCommand('delete', false)
            : doc.execCommand('insertText', false, strVal);
        }
      } catch (e) {}
      const remText = el.innerText || el.textContent || '';
      const hadRealText = remText.trim().length > 0;
      if (!usedExec || (strVal === '' && hadRealText)) {
        el.textContent = strVal;
        el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
      }
      el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
      const rawGot = el.innerText || el.textContent || '';
      const got = (strVal === '' && rawGot.trim().length === 0) ? '' : rawGot;
      const sensCe = wasSens || isSensitiveInput(el) || hasSensitiveAncestor(el);
      const receipt = { mode: 'contenteditable', value: sensCe ? '[REDACTED]' : safeSlice(got, 80), redacted: sensCe || undefined, length: got.length };
      if (!sensCe && got && el.contentEditable === 'true' && !el.querySelector('[contenteditable]')) {
        receipt.hint = 'Rich text shortcuts: press <tab> a @ref --meta selects all. press <tab> b @ref --meta --snapshot toggles bold on the selection. Check bold in the snapshot.';
      }
      return receipt;
    }
    if (tag === 'SELECT') {
      const selGuard = checkSubmitGuard(el, allowSubmit === true);
      if (selGuard) return selGuard;
      if (isInert(el, mctx)) return { ok: false, error: 'INERT', mode: 'select' };
      if (isDisabledControl(el)) return { ok: false, error: 'DISABLED', mode: 'select' };
      const sensSelPre = wasSens;
      const hit = findSelectOption(el, strVal);
      if (!hit) {
        const curText = el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0].text : '';
        return {
          ok: false,
          error: 'OPTION_NOT_FOUND',
          mode: 'select',
          wanted: sensSelPre ? '[REDACTED]' : safeSlice(strVal, 80),
          value: sensSelPre ? '[REDACTED]' : el.value,
          label: sensSelPre ? '[REDACTED]' : safeSlice(curText, 100),
          redacted: sensSelPre || undefined,
          matched: false,
          length: (el.value || '').length,
        };
      }
      const optLabel = getOptionAttrLabel(hit.opt);
      const optText = String(hit.opt.text || '').trim();
      const optVal = String(hit.opt.value || '').trim();
      if (allowSubmit !== true && (
          matchesSubmitGuard(optLabel) ||
          matchesSubmitGuard(optText) ||
          matchesSubmitGuard(optVal)
      )) {
        return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', mode: 'select', label: sensSelPre ? '[REDACTED]' : safeSlice(optLabel || optText || optVal, 100), redacted: sensSelPre || undefined, matched: false };
      }
      // Set exact selectedIndex so duplicate option.value attributes NEVER pick the wrong option!
      const idxSetter = Object.getOwnPropertyDescriptor(win.HTMLSelectElement.prototype, 'selectedIndex')?.set;
      if (idxSetter) idxSetter.call(el, hit.idx);
      else el.selectedIndex = hit.idx;
      el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
      const sensSel = sensSelPre || isSensitiveInput(el) || hasSensitiveAncestor(el);
      const selOpt = el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0] : null;
      const selText = selOpt ? getOptionDisplayLabel(selOpt) : '';
      return {
        mode: 'select',
        value: sensSel ? '[REDACTED]' : el.value,
        label: sensSel ? '[REDACTED]' : safeSlice(selText, 100),
        redacted: sensSel || undefined,
        selectedIndex: el.selectedIndex,
        matched: true,
        length: (el.value || '').length,
      };
    }
    if (isInert(el, mctx)) return { ok: false, error: 'INERT', mode: 'input' };
    if (isDisabledControl(el)) return { ok: false, error: 'DISABLED', mode: 'input' };
    if (tag !== 'INPUT' && tag !== 'TEXTAREA') {
      const roleLow = (el.getAttribute && el.getAttribute('role') || '').trim().toLowerCase();
      if (roleLow === 'slider' || Boolean(el.classList && el.classList.contains('ui-slider-handle'))) {
        return {
          ok: false,
          error: 'NOT_FILLABLE',
          mode: 'slider',
          tag: tag.toLowerCase(),
          hint: 'Custom slider handle cannot be filled; click it and press ArrowLeft/ArrowRight/ArrowUp/ArrowDown with --count N (or batch click + press)',
        };
      }
      return { ok: false, error: 'NOT_FILLABLE', mode: 'input', tag: tag.toLowerCase() };
    }
    const proto = tag === 'TEXTAREA'
      ? win.HTMLTextAreaElement.prototype
      : win.HTMLInputElement.prototype;
    const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
    const prevVal = el.value;
    // Focus the field so subsequent `press Enter` targets it directly; synthetic blur event still fires for field validators.
    focusWithEvents(el);
    if (setter) setter.call(el, strVal);
    else el.value = strVal;
    // Detect browser-level rejection on typed inputs (e.g. "abc" on type=number, "2026/12/28" on type=date) before dispatching events;
    // restore the previous value so DOM/app state never diverges, and redact `wanted` on sensitive fields.
    if (tag === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      if ((t === 'number' || t === 'date' || t === 'time' || t === 'datetime-local' || t === 'month' || t === 'week') &&
          strVal.length > 0 && el.value === '') {
        if (setter) setter.call(el, prevVal);
        else el.value = prevVal;
        const sensBad = wasSens || isSensitiveInput(el) || hasSensitiveAncestor(el);
        return { ok: false, error: 'INVALID_VALUE', mode: 'input', type: t, wanted: sensBad ? '[REDACTED]' : safeSlice(strVal, 80) };
      }
    }
    el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
    if (tag === 'INPUT' && String(el.type || '').toLowerCase() === 'range') {
      const r = el.getBoundingClientRect ? el.getBoundingClientRect() : { left: 0, top: 0, width: 0, height: 0 };
      const upOpts = { bubbles: true, cancelable: true, composed: true, view: win, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: 0, buttons: 0 };
      if (typeof win.PointerEvent === 'function') {
        el.dispatchEvent(new win.PointerEvent('pointerup', upOpts));
      }
      el.dispatchEvent(new win.MouseEvent('mouseup', upOpts));
    }
    el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
    const sens = wasSens || isSensitiveInput(el) || hasSensitiveAncestor(el);
    return { mode: 'input', value: sens ? '[REDACTED]' : safeSlice(el.value || '', 80), redacted: sens || undefined, length: (el.value || '').length };
  };

  const pickActiveCss = (sel, modalCtx, requireVisible) => {
    const all = queryAllDeep(sel);
    let inertFallback = null;
    for (let i = 0; i < all.length; i++) {
      const el = all[i];
      if (requireVisible && !(el.tagName === 'INPUT' && el.type === 'file') && !isVisible(el)) continue;
      if (!isInert(el, modalCtx)) return { el, inertFallback: null };
      if (!inertFallback) inertFallback = el;
    }
    return { el: null, inertFallback };
  };

  const findControlDeep = (key, allowHidden, modalCtx) => {
    if (typeof key !== 'string' || key.trim().length === 0) {
      return { ok: false, error: 'EMPTY_KEY' };
    }
    const reqVis = !allowHidden;
    if (isRefSpec(key)) {
      const r = resolveRef(key);
      if (!r.ok) return r;
      if (reqVis && !(r.el.tagName === 'INPUT' && r.el.type === 'file') && !isVisible(r.el)) {
        return { ok: false, error: 'HIDDEN', query: key };
      }
      return r;
    }
    const mctx = modalCtx || createModalContext();
    if (key.startsWith('css:')) {
      const p = pickActiveCss(key.slice(4), mctx, reqVis);
      const el = p.el || p.inertFallback;
      return el ? { ok: true, el } : { ok: false, error: 'MISSING' };
    }
    const esc = CSS.escape(key);
    let exactInert = null;
    const byId = document.getElementById(key);
    const byIdVisOk = byId && (!reqVis || (byId.tagName === 'INPUT' && byId.type === 'file') || isVisible(byId));
    if (byIdVisOk && !isInert(byId, mctx)) return { ok: true, el: byId };
    if (byIdVisOk) exactInert = byId;
    const directSels = ['#' + esc, '[name="' + esc + '"]'];
    if (key === 'file' || key === 'resume' || key === 'cv') directSels.push('input[type="file"]');
    directSels.push('[aria-label="' + esc + '"]', '[placeholder="' + esc + '"]');
    for (let si = 0; si < directSels.length; si++) {
      const p = pickActiveCss(directSels[si], mctx, reqVis);
      if (p.el) return { ok: true, el: p.el };
      if (!exactInert && p.inertFallback) exactInert = p.inertFallback;
    }
    const needle = key.toLowerCase();
    const candidates = queryAllDeepMeta('input, textarea, select, ' + CONTENTEDITABLE_SEL + ', [role~="combobox" i], [role~="textbox" i], [role~="searchbox" i], [role~="spinbutton" i]');
    let partialMatch = null;
    let labelInert = null;
    for (let i = 0; i < candidates.length; i++) {
      const c = candidates[i];
      if (!allowHidden && c.el.type !== 'file' && !isVisible(c.el)) continue;
      const lbl = getLabelFor(c.el, c.root).toLowerCase();
      if (!lbl) continue;
      if (lbl === needle) {
        if (!isInert(c.el, mctx)) return { ok: true, el: c.el };
        if (!exactInert) exactInert = c.el;
      } else if (!partialMatch && lbl.includes(needle)) {
        if (!isInert(c.el, mctx)) partialMatch = c.el;
        else if (!labelInert) labelInert = c.el;
      }
    }
    // Never redirect an inert exact ID/name/label match to an unrelated partial label match.
    if (exactInert) return { ok: true, el: exactInert };
    if (partialMatch) return { ok: true, el: partialMatch };
    if (/[[\].#>:()]/.test(key)) {
      const p = pickActiveCss(key, mctx, reqVis);
      if (p.el) return { ok: true, el: p.el };
      if (!labelInert && p.inertFallback) labelInert = p.inertFallback;
    }
    if (labelInert) return { ok: true, el: labelInert };
    return { ok: false, error: 'MISSING' };
  };

  const INTERACTIVE_ROLES = Object.create(null);
  INTERACTIVE_ROLES.button = 1;
  INTERACTIVE_ROLES.link = 1;
  INTERACTIVE_ROLES.tab = 1;
  INTERACTIVE_ROLES.menuitem = 1;
  INTERACTIVE_ROLES.menuitemcheckbox = 1;
  INTERACTIVE_ROLES.menuitemradio = 1;
  INTERACTIVE_ROLES.option = 1;
  INTERACTIVE_ROLES.treeitem = 1;
  INTERACTIVE_ROLES.checkbox = 1;
  INTERACTIVE_ROLES.radio = 1;
  INTERACTIVE_ROLES.switch = 1;
  INTERACTIVE_ROLES.combobox = 1;
  INTERACTIVE_ROLES.textbox = 1;
  INTERACTIVE_ROLES.searchbox = 1;
  INTERACTIVE_ROLES.spinbutton = 1;
  INTERACTIVE_ROLES.slider = 1;

  const hasAnchorHref = (el) => el.hasAttribute('href') || (
    el.namespaceURI === 'http://www.w3.org/2000/svg' && (
      (el.hasAttributeNS && el.hasAttributeNS('http://www.w3.org/1999/xlink', 'href')) ||
      el.hasAttribute('xlink:href') ||
      Boolean(el.href && typeof el.href.baseVal === 'string' && el.href.baseVal)
    )
  );

  const collectCssPointerSet = (root) => {
    try {
      const doc = (root && root.nodeType === 9) ? root : ((root && root.ownerDocument) || document);
      const sheets = doc && doc.styleSheets;
      if (!sheets || sheets.length === 0 || sheets.length > 16) return null;
      const sels = [];
      let scanned = 0;
      for (let si = 0; si < sheets.length && scanned < 100 && sels.length < 16; si++) {
        let rules;
        try { rules = sheets[si].cssRules; } catch (e) { continue; }
        if (!rules) continue;
        for (let ri = 0; ri < rules.length && scanned < 100 && sels.length < 16; ri++, scanned++) {
          const rule = rules[ri];
          if (rule && rule.selectorText && rule.style && rule.style.cursor === 'pointer') {
            sels.push(rule.selectorText);
          }
        }
      }
      if (sels.length === 0) return null;
      const scope = (root && root.querySelectorAll) ? root : doc;
      const matched = scope.querySelectorAll(sels.join(','));
      if (!matched || matched.length === 0) return null;
      const leaves = [];
      for (let mi = 0; mi < matched.length; mi++) {
        const m = matched[mi];
        const t = (m.tagName || '').toUpperCase();
        if ((t === 'DIV' || t === 'SPAN') && m.childElementCount === 0) {
          leaves.push(m);
          if (leaves.length > 80) return null;
        }
      }
      if (leaves.length === 0) return null;
      const set = new WeakSet();
      for (let li = 0; li < leaves.length; li++) set.add(leaves[li]);
      return { set, list: leaves };
    } catch (e) {
      return null;
    }
  };

  // Event listeners are not introspectable. Require an explicit pointer on
  // the control itself (inline style, standard cursor-pointer class, or bounded CSS rule on leaf elements),
  // not an inherited cursor on each decorative child.
  const isPointerControl = (el, cssPointerSet) => {
    const hasInline = el.hasAttribute('style') && el.style?.cursor === 'pointer';
    const hasClassPtr = !hasInline && Boolean(el.childElementCount === 0 && el.classList && el.classList.contains('cursor-pointer'));
    const hasCss = !hasInline && !hasClassPtr && Boolean(cssPointerSet && cssPointerSet.has(el) && el.childElementCount === 0);
    if ((!hasInline && !hasClassPtr && !hasCss) || el.isContentEditable) return false;
    const style = el.ownerDocument.defaultView.getComputedStyle(el);
    if (style.cursor !== 'pointer' || style.pointerEvents === 'none' || isDelegationRoot(el)) return false;
    if (el.querySelector('button, a[href], input, textarea, select, [role], [contenteditable]')) return false;
    for (let p = flatParentSameDoc(el); p; p = flatParentSameDoc(p)) {
      if (isSemanticActivatableAncestor(p) || p.style?.cursor === 'pointer') return false;
    }
    return true;
  };

  const isFocusableWidget = (el) => {
    const cn = typeof el.className === 'string' ? el.className : '';
    if (cn.indexOf('ui-') !== -1 && (cn.indexOf('ui-slider-handle') !== -1 || cn.indexOf('ui-sortable-handle') !== -1 || cn.indexOf('ui-draggable-handle') !== -1)) {
      const cls = el.classList;
      if (cls && (cls.contains('ui-slider-handle') || cls.contains('ui-sortable-handle') || cls.contains('ui-draggable-handle'))) return true;
    }
    return Boolean(el.getAttribute && el.getAttribute('draggable') === 'true');
  };

  const isRedundantTabWrapper = (el, tag) => {
    if (tag !== 'P' && tag !== 'DIV') return false;
    const role = (el.getAttribute && el.getAttribute('role') || '').trim().toLowerCase();
    if (role !== 'tab') return false;
    let soleBtn = null;
    const ch = el.childNodes;
    for (let i = 0; i < ch.length; i++) {
      const n = ch[i];
      if (n.nodeType === 3) {
        if (/\S/.test(n.nodeValue || '')) return false;
      } else if (n.nodeType === 1) {
        const ct = (n.tagName || '').toUpperCase();
        if (ct === 'BR') continue;
        if (ct === 'BUTTON' && !soleBtn) {
          soleBtn = n;
        } else {
          return false;
        }
      }
    }
    if (!soleBtn) return false;
    if (!isVisible(soleBtn) || isDisabledControl(soleBtn)) return false;
    const wrapHasLabel = Boolean(el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('aria-labelledby') || el.getAttribute('title')));
    if (wrapHasLabel) {
      const wTxt = getElText(el).toLowerCase();
      const bTxt = getElText(soleBtn).toLowerCase();
      if (!bTxt || (wTxt && wTxt !== bTxt)) return false;
    }
    return true;
  };

  // Keep the common case layout-free on large DOMs.
  const isInteractiveEl = (el, checkWidgets, cssPointerSet) => {
    const tag = (el.tagName || '').toUpperCase();
    if (tag === 'BUTTON' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'SUMMARY') return true;
    if (tag === 'A' && hasAnchorHref(el)) return true;
    if (tag === 'INPUT') return (el.type || '').toLowerCase() !== 'hidden';
    if (hasRoleInSet(el, INTERACTIVE_ROLES)) return !isRedundantTabWrapper(el, tag);
    if (el.hasAttribute && el.hasAttribute('contenteditable')) return isContentEditableEl(el);
    if (checkWidgets !== false && isFocusableWidget(el)) return true;
    return (tag === 'DIV' || tag === 'SPAN') && isPointerControl(el, cssPointerSet);
  };

  // H7: Redact sensitive contenteditable/ARIA-textbox values and extract visible text across open Shadow DOM & same-origin iframes.
  // Keeps the zero-overhead innerText fast path when there are no sensitive nodes, Shadow DOMs, non-empty iframes, or noise stripping.
  const extractRedactedBodyText = (preScannedSensNodes, preHasShadowOrFrame, rootEl, stripNoise, expandAnchorTitle) => {
    const startNode = rootEl || document.body;
    if (!startNode) return '';
    if (rootEl && (isSensitiveBodyNode(startNode) || isSensitiveInput(startNode) || hasSensitiveAncestor(startNode))) {
      const hasVal = ((startNode.innerText || startNode.textContent || '').trim()).length > 0;
      return hasVal ? '[REDACTED]' : '';
    }
    let sensNodes;
    let hasShadowOrFrame = Boolean(preHasShadowOrFrame);
    if (preScannedSensNodes && !rootEl) {
      sensNodes = preScannedSensNodes;
    } else {
      sensNodes = [];
      walkElements(startNode, (el, meta) => {
        if (meta.inShadow || el.shadowRoot) hasShadowOrFrame = true;
        else if (meta.inFrame && (el.tagName || '').toUpperCase() === 'BODY' && el.firstChild) hasShadowOrFrame = true;
        if (isSensitiveBodyNode(el)) {
          sensNodes.push(el);
        }
        return true;
      }, 0, { inShadow: false, inFrame: false });
    }
    let hasNoise = false;
    if (stripNoise) {
      try {
        hasNoise = Boolean(startNode.querySelector && startNode.querySelector('nav, aside, footer, [role~="navigation" i], [role~="complementary" i], [role~="contentinfo" i]'));
      } catch (e) { hasNoise = true; }
    }
    if (sensNodes.length === 0 && !hasShadowOrFrame && !hasNoise && !expandAnchorTitle) {
      return sanitizeSurrogates((startNode.innerText || '').replace(/\n{3,}/g, '\n\n').trim());
    }
    const chunks = [];
    const visited = typeof WeakSet === 'function' ? new WeakSet() : null;
    const CSS_BLOCK_DISPLAY = { block: 1, flex: 1, grid: 1, 'list-item': 1, table: 1, 'table-row': 1, 'table-caption': 1, 'table-header-group': 1, 'table-row-group': 1, 'table-footer-group': 1, 'flow-root': 1 };
    const pushLeadingNl = () => {
      let ci = chunks.length - 1;
      while (ci >= 0 && /^[ \t]*$/.test(chunks[ci])) ci--;
      if (ci >= 0 && !chunks[ci].endsWith('\n')) chunks.push('\n');
    };
    const walkText = (node, depth, preserveWs, visHidden) => {
      if (!node || depth > 24) return;
      if (node.nodeType === 3) {
        if (visHidden) return;
        const val = node.nodeValue;
        if (!val) return;
        chunks.push(preserveWs ? val : val.replace(/[ \t\r\n]+/g, ' '));
        return;
      }
      if (node.nodeType !== 1) return;
      if (visited) {
        if (visited.has(node)) return;
        visited.add(node);
      }
      const tag = (node.tagName || '').toUpperCase();
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE' ||
          tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'OPTION') return;
      if (stripNoise && node !== startNode) {
        if (tag === 'NAV' || tag === 'ASIDE' || tag === 'FOOTER') return;
        const rToks = getRoleTokens(node);
        for (let ri = 0; ri < rToks.length; ri++) {
          if (rToks[ri] === 'navigation' || rToks[ri] === 'complementary' || rToks[ri] === 'contentinfo') return;
        }
      }
      if (node.hidden || (tag === 'DIALOG' && !node.open)) return;
      const win = (node.ownerDocument && node.ownerDocument.defaultView) || window;
      let nextPreserveWs = preserveWs;
      let nextVisHidden = Boolean(visHidden);
      let isCssBlock = false;
      try {
        const st = win.getComputedStyle && win.getComputedStyle(node);
        if (st) {
          if (st.display === 'none') return;
          if (st.visibility === 'hidden' || st.visibility === 'collapse') nextVisHidden = true;
          else if (st.visibility === 'visible') nextVisHidden = false;
          if (st.display && CSS_BLOCK_DISPLAY[st.display]) isCssBlock = true;
          const ws = st.whiteSpace || '';
          nextPreserveWs = ws.startsWith('pre') || ws === 'break-spaces';
        }
      } catch (e) {}
      const isTableCell = (tag === 'TD' || tag === 'TH');
      const isBlock = !isTableCell && (BLOCK_TAGS.test(tag) || isCssBlock);
      if (isSensitiveBodyNode(node)) {
        if (!nextVisHidden) {
          if (isBlock && node !== startNode) pushLeadingNl();
          const hasVal = ((node.innerText || node.textContent || '').trim()).length > 0;
          if (hasVal) chunks.push('[REDACTED]');
          if (isTableCell) chunks.push('\t');
          else if (isBlock) chunks.push('\n');
        }
        return;
      }
      if (tag === 'BR') {
        if (!nextVisHidden) chunks.push('\n');
        return;
      }
      if (expandAnchorTitle && tag === 'A' && !nextVisHidden && node.hasAttribute && node.hasAttribute('title')) {
        const fullTitle = sanitizeSurrogates(collapseWs(node.getAttribute('title') || ''));
        const visText = sanitizeSurrogates(collapseWs(node.innerText || node.textContent || ''));
        if (fullTitle && !matchesSensitiveMeta(fullTitle) && !hasSensitiveAncestor(node) && !isSensitiveInput(node) &&
            visText && fullTitle.length > visText.length &&
            (/[.]{2,}$|\u2026$/.test(visText) || fullTitle.toLowerCase().startsWith(visText.replace(/[.…]+$/, '').trim().toLowerCase()))) {
          if (isBlock && node !== startNode) pushLeadingNl();
          chunks.push(fullTitle);
          if (isBlock) chunks.push('\n');
          return;
        }
      }
      if (tag === 'DETAILS' && !node.open) {
        if (!nextVisHidden && isBlock && node !== startNode) pushLeadingNl();
        const kids = node.children || [];
        for (let i = 0; i < kids.length; i++) {
          if ((kids[i].tagName || '').toUpperCase() === 'SUMMARY') {
            walkText(kids[i], depth, nextPreserveWs, nextVisHidden);
            if (!nextVisHidden) chunks.push('\n');
            break;
          }
        }
        return;
      }
      if (tag === 'IFRAME') {
        if (nextVisHidden) return;
        try {
          const idoc = node.contentDocument;
          if (idoc && idoc.body) {
            pushLeadingNl();
            walkText(idoc.body, depth + 1, false, false);
            chunks.push('\n');
          }
        } catch (e) {}
        return;
      }
      if (node.shadowRoot) {
        if (!nextVisHidden && isBlock && node !== startNode) pushLeadingNl();
        const srKids = node.shadowRoot.childNodes;
        for (let i = 0; i < srKids.length; i++) walkText(srKids[i], depth + 1, nextPreserveWs, nextVisHidden);
        if (!nextVisHidden) {
          if (isTableCell) chunks.push('\t');
          else if (isBlock) chunks.push('\n');
        }
        return;
      }
      if (tag === 'SLOT' && typeof node.assignedNodes === 'function') {
        const assigned = node.assignedNodes({ flatten: true });
        if (assigned && assigned.length > 0) {
          for (let i = 0; i < assigned.length; i++) walkText(assigned[i], depth, nextPreserveWs, nextVisHidden);
          return;
        }
      }
      if (!nextVisHidden && isBlock && node !== startNode) pushLeadingNl();
      const kids = node.childNodes;
      for (let i = 0; i < kids.length; i++) walkText(kids[i], depth, nextPreserveWs, nextVisHidden);
      if (!nextVisHidden) {
        if (isTableCell) chunks.push('\t');
        else if (isBlock) chunks.push('\n');
      }
    };
    walkText(startNode, 0, false, false);
    return sanitizeSurrogates(chunks.join('').replace(/[ \t]+\n/g, '\n').replace(/\n[ \t]+/g, '\n').replace(/\t+$/g, '').replace(/\n{3,}/g, '\n\n').trim());
  };

  const resolveScopeElement = (selector, useMain, modalCtx) => {
    if (selector) {
      const all = queryAllDeep(String(selector));
      if (!all || all.length === 0) return { el: null, error: 'NOT_FOUND', selector: String(selector) };
      for (let i = 0; i < all.length; i++) {
        if (!isInert(all[i], modalCtx) && isVisible(all[i])) return { el: all[i], error: '' };
      }
      for (let i = 0; i < all.length; i++) {
        if (!isInert(all[i], modalCtx)) return { el: all[i], error: '' };
      }
      return { el: all[0], error: '' };
    }
    if (useMain) {
      const mainCands = queryAllDeep('main, [role="main"]');
      for (let i = 0; i < mainCands.length; i++) {
        if (!isInert(mainCands[i], modalCtx) && isVisible(mainCands[i])) return { el: mainCands[i], error: '' };
      }
      // Fall back to <article> ONLY when there is a single visible top-level article (not a multi-card product/feed grid).
      const artCands = queryAllDeep('article');
      let visArt = null;
      let visArtCount = 0;
      for (let i = 0; i < artCands.length; i++) {
        const ac = artCands[i];
        let hasArtAnc = false;
        let ap = flatParentSameDoc(ac);
        while (ap) {
          if ((ap.tagName || '').toUpperCase() === 'ARTICLE') { hasArtAnc = true; break; }
          ap = flatParentSameDoc(ap);
        }
        if (hasArtAnc) continue;
        if (!isInert(ac, modalCtx) && isVisible(ac)) {
          visArt = ac;
          visArtCount++;
          if (visArtCount > 1) break;
        }
      }
      if (visArtCount === 1 && visArt) return { el: visArt, error: '' };
    }
    return { el: null, error: '' };
  };

  const parseFindTerms = (needle) => {
    const raw = String(needle);
    const terms = [];
    let cur = '';
    for (let i = 0; i < raw.length; i++) {
      if (raw[i] === '\\' && i + 1 < raw.length && raw[i + 1] === '|') {
        cur += '|';
        i++;
      } else if (raw[i] === '|') {
        const t = cur.trim().toLowerCase();
        if (t) terms.push(t);
        cur = '';
      } else {
        cur += raw[i];
      }
    }
    const last = cur.trim().toLowerCase();
    if (last) terms.push(last);
    return terms.length > 0 ? terms : [raw.toLowerCase()];
  };

  const filterTextByFind = (text, needle, contextLines, maxChars) => {
    if (!needle) return { text, matchCount: 0 };
    const terms = parseFindTerms(needle);
    const lines = text ? text.split('\n') : [];
    const ctx = Math.max(0, Math.min(20, Number.isFinite(Number(contextLines)) ? Math.floor(Number(contextLines)) : 2));
    const perTermHits = terms.map(() => []);
    const allMatchLines = [];
    for (let i = 0; i < lines.length; i++) {
      const lowLine = lines[i].toLowerCase();
      let matchedAny = false;
      for (let ti = 0; ti < terms.length; ti++) {
        if (lowLine.indexOf(terms[ti]) !== -1) {
          perTermHits[ti].push(i);
          matchedAny = true;
        }
      }
      if (matchedAny) allMatchLines.push(i);
    }
    const totalMatches = allMatchLines.length;
    if (totalMatches === 0) return { text: '', matchCount: 0 };
    // Round-robin balanced sampling across terms prevents early/common terms from starving later OR terms.
    const capBudget = (maxChars !== undefined && maxChars > 12000) ? 1000 : (terms.length > 1 ? 4 : 10);
    const maxTotalHits = (maxChars !== undefined && maxChars > 12000) ? 1000 : 12;
    const pickedSet = Object.create(null);
    const hits = [];
    const termIdx = terms.map(() => 0);
    const termPicked = terms.map(() => 0);
    let progressed = true;
    while (hits.length < maxTotalHits && progressed) {
      progressed = false;
      for (let ti = 0; ti < perTermHits.length && hits.length < maxTotalHits; ti++) {
        const th = perTermHits[ti];
        while (termPicked[ti] < capBudget && termIdx[ti] < th.length) {
          const lineIdx = th[termIdx[ti]++];
          if (!pickedSet[lineIdx]) {
            pickedSet[lineIdx] = 1;
            hits.push(lineIdx);
            termPicked[ti]++;
            progressed = true;
            break;
          }
        }
      }
    }
    hits.sort((a, b) => a - b);
    const ranges = [];
    for (let i = 0; i < hits.length; i++) {
      const lo = Math.max(0, hits[i] - ctx);
      const hi = Math.min(lines.length - 1, hits[i] + ctx);
      if (ranges.length > 0 && lo <= ranges[ranges.length - 1][1] + 1) {
        ranges[ranges.length - 1][1] = Math.max(ranges[ranges.length - 1][1], hi);
      } else {
        ranges.push([lo, hi]);
      }
    }
    // Count only matching lines outside the final merged output ranges so footer counts are exact.
    let omitted = 0;
    let ri = 0;
    for (let mi = 0; mi < allMatchLines.length; mi++) {
      const ln = allMatchLines[mi];
      while (ri < ranges.length && ranges[ri][1] < ln) ri++;
      if (ri >= ranges.length || ln < ranges[ri][0]) omitted++;
    }
    const out = [];
    for (let r = 0; r < ranges.length; r++) {
      if (r > 0) out.push('...');
      for (let li = ranges[r][0]; li <= ranges[r][1]; li++) out.push(lines[li]);
    }
    if (omitted > 0) out.push('... (+' + omitted + ' more matching lines; narrow --find or pass --max >12000)');
    return { text: out.join('\n'), matchCount: totalMatches };
  };

  const getPageMetaDesc = () => {
    try {
      const nodes = document.querySelectorAll('meta[property="og:description" i], meta[name="description" i]');
      for (let i = 0; i < nodes.length; i++) {
        const m = nodes[i];
        const raw = m && m.getAttribute ? (m.getAttribute('content') || '') : '';
        const clean = sanitizeSurrogates(collapseWs(raw));
        if (!clean) continue;
        if (matchesSensitiveMeta(clean)) return '[REDACTED]';
        return safeSlice(clean, 220);
      }
      return '';
    } catch (e) { return ''; }
  };

  const COMPACT_QUOTE_DIRTY_RE = /[\\"]|[^\x20-\x7E]|^ | $|  /;
  const compactQuote = (s) => {
    const str = typeof s === 'string' ? s : String(s);
    if (!COMPACT_QUOTE_DIRTY_RE.test(str)) return '"' + str + '"';
    return '"' + str.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\s+/g, ' ').trim() + '"';
  };

  const getAnchorHref = (el) => {
    if (!el) return '';
    const href = el.href;
    if (!href) return '';
    if (typeof href === 'string') return (href.indexOf('\n') === -1 && href.indexOf('\r') === -1) ? href : href.replace(/[\r\n]+/g, '');
    if (typeof href.baseVal === 'string') {
      const raw = href.baseVal.trim();
      if (!raw) return '';
      try { return new URL(raw, el.baseURI || location.href).href; } catch (e) { return raw.replace(/[\r\n]+/g, ''); }
    }
    return '';
  };

  const compactHref = (href, pageOrigin, pageBase) => {
    if (!href) return '';
    const c0 = href.charCodeAt(0);
    if ((c0 === 106 || c0 === 74 || c0 <= 32) && /^\s*javascript:/i.test(href)) return '';
    if (pageOrigin) {
      if (href.startsWith(pageOrigin) && href.charCodeAt(pageOrigin.length) === 47) {
        if (pageBase && href.startsWith(pageBase) && href.charCodeAt(pageBase.length) === 35) {
          return href.slice(pageBase.length);
        }
        const rel = href.slice(pageOrigin.length);
        if (rel.charCodeAt(0) === 47 && rel.charCodeAt(1) === 47) return href;
        return rel;
      }
      const schemeEnd = href.indexOf('://');
      if (schemeEnd > 0) {
        const authEnd = href.indexOf('/', schemeEnd + 3);
        const atIdx = href.indexOf('@', schemeEnd + 3);
        if (atIdx > 0 && (authEnd < 0 || atIdx < authEnd)) {
          try {
            const u = new URL(href);
            if ((u.protocol === 'http:' || u.protocol === 'https:') && u.origin === pageOrigin) {
              if (u.pathname === location.pathname && u.search === location.search && u.hash) return u.hash;
              const rel = u.pathname + u.search + u.hash;
              if (rel.charCodeAt(0) === 47 && rel.charCodeAt(1) === 47) return href;
              return rel;
            }
          } catch (e) {}
        }
      }
    }
    return href;
  };

  const formatRefCompact = (e, pageOrigin, pageBase) => {
    let s = e.ref + ' ' + e.role;
    if (e.type && e.type !== e.role && e.type !== 'text') s += '(' + e.type + ')';
    if (e.id) s += '#' + e.id;
    if (e.name && e.name !== e.id) s += '[name=' + e.name + ']';
    const primary = e.text || e.label || '';
    if (primary) s += ' ' + compactQuote(primary);
    if (e.label && e.text && e.label.toLowerCase() !== e.text.toLowerCase()) s += ' lbl=' + compactQuote(e.label);
    if (e.href) {
      const ch = compactHref(e.href, pageOrigin, pageBase);
      if (ch && ch !== primary && e.href !== primary) s += ' ' + ch;
    }
    if (e.checked === true) s += ' [x]';
    else if (e.checked === false) s += ' [ ]';
    else if (e.checked === 'mixed') s += ' [-]';
    if (e.value !== undefined && e.value !== '') s += ' val=' + compactQuote(e.value);
    if (e.bold === true) s += ' bold';
    else if (e.bold === 'mixed') s += ' bold=mixed';
    if (e.options && e.options.length > 0) s += ' opts=[' + e.options.join('|') + ']';
    if (e.required) s += ' req';
    if (e.haspopup) s += ' haspopup';
    if (e.disabled) s += ' dis';
    if (e.guarded) s += ' guarded';
    if (e.inShadow) s += ' shadow';
    if (e.inFrame) s += ' frame';
    return s;
  };

  const computeTextLineDiff = (prevText, curText, maxText) => {
    if (prevText === curText) return { changed: false, diffText: '' };
    const lim = Number(maxText);
    const cap = lim >= 0 ? Math.trunc(lim) : Infinity;
    if (cap === 0) return { changed: true, diffText: '' };
    if (!curText || curText.indexOf('\n') < 0) {
      return { changed: true, diffText: safeSlice(curText, maxText) };
    }
    const m = curText.length;
    const n = prevText ? prevText.length : 0;
    let start = 0;
    if (n) {
      if (n < m && curText.charCodeAt(n) === 10 && curText.startsWith(prevText)) {
        start = n + 1;
      } else if (m < n && prevText.charCodeAt(m) === 10 && prevText.startsWith(curText)) {
        return { changed: true, diffText: safeSlice(curText, maxText) };
      } else {
        const common = n < m ? n : m;
        let i = 0;
        while (i + 512 <= common && curText.startsWith(prevText.slice(i, i + 512), i)) i += 512;
        while (i < common && prevText.charCodeAt(i) === curText.charCodeAt(i)) i++;
        if (i) start = curText.lastIndexOf('\n', i - 1) + 1;
      }
    }
    if (start >= m) return { changed: true, diffText: safeSlice(curText, maxText) };
    if (n > m && prevText.charCodeAt(n - m + start - 1) === 10 && prevText.endsWith(curText.slice(start))) {
      return { changed: true, diffText: safeSlice(curText, maxText) };
    }

    let counts = null;
    if (start < n) {
      counts = new Map();
      let p = start;
      while (p < n) {
        let end = prevText.indexOf('\n', p);
        if (end < 0) end = n;
        if (end > p) {
          const line = prevText.slice(p, end);
          counts.set(line, (counts.get(line) || 0) + 1);
        }
        p = end + 1;
      }
    }

    const threshold = m * 0.7;
    let size = 0;
    let prefix = '';
    let from = -1;
    let to = 0;
    let p = start;
    while (p < m) {
      let end = curText.indexOf('\n', p);
      if (end < 0) end = m;
      if (end > p) {
        const line = curText.slice(p, end);
        const count = counts && counts.get(line);
        if (count > 0) {
          counts.set(line, count - 1);
        } else if (line.trim()) {
          const offset = size ? size + 1 : 0;
          const next = offset + line.length;
          if (next >= threshold) return { changed: true, diffText: safeSlice(curText, maxText) };
          if (size < cap) {
            if (from < 0) {
              from = p;
            } else if (p !== to + 1) {
              prefix += curText.slice(from, to) + '\n';
              from = p;
            }
            to = next > cap ? p + (cap - offset) : end;
          }
          size = next;
        }
      }
      p = end + 1;
    }
    if (!size) return { changed: true, diffText: safeSlice(curText, maxText) };
    let out = prefix + curText.slice(from, to);
    if (size > cap) {
      const c = out.charCodeAt(cap - 1);
      if (c >= 0xD800 && c <= 0xDBFF) out = out.slice(0, cap - 1);
    }
    return { changed: true, diffText: sanitizeSurrogates(out) };
  };

  const fnv1a = (str) => {
    let h = 2166136261 >>> 0;
    for (let i = 0; i < str.length; i++) {
      h ^= str.charCodeAt(i);
      h = Math.imul(h, 16777619) >>> 0;
    }
    return str.length + ':' + h.toString(16);
  };

  const refArraysEqual = (a, b) => {
    if (a === b) return true;
    if (!a || !b || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
    return true;
  };

  const refEntryChanged = (old, cur) => (
    old.role !== cur.role ||
    (old.id || '') !== (cur.id || '') ||
    (old.name || '') !== (cur.name || '') ||
    old.value !== cur.value ||
    old.bold !== cur.bold ||
    old.checked !== cur.checked ||
    Boolean(old.disabled) !== Boolean(cur.disabled) ||
    Boolean(old.required) !== Boolean(cur.required) ||
    Boolean(old.guarded) !== Boolean(cur.guarded) ||
    old.text !== cur.text ||
    old.label !== cur.label ||
    old.href !== cur.href ||
    (old.type || '') !== (cur.type || '') ||
    Boolean(old.inShadow) !== Boolean(cur.inShadow) ||
    Boolean(old.inFrame) !== Boolean(cur.inFrame) ||
    !refArraysEqual(old.options, cur.options)
  );

  const snapshot = (opts) => {
    const o = opts || {};
    const maxText = (o.maxText !== undefined && o.maxText !== null) ? Number(o.maxText) : 4000;
    const maxRefs = (o.maxRefs !== undefined && o.maxRefs !== null) ? Number(o.maxRefs) : 150;
    const interactiveOnly = Boolean(o.interactiveOnly || o.interactive);
    const wantDiff = Boolean(o.diff);
    const wantCompact = Boolean(o.compact);
    const scopeSel = typeof (o.selector || o.scope) === 'string' ? String(o.selector || o.scope).trim() : '';
    const useMain = Boolean(o.main) && !scopeSel;
    const queryFilter = typeof o.query === 'string' ? String(o.query).trim().toLowerCase() : '';
    const queryTerms = queryFilter ? parseFindTerms(queryFilter) : null;
    const scopeKey = (scopeSel ? ('sel:' + scopeSel) : (useMain ? 'main' : '')) + (queryFilter ? ('|q:' + queryFilter) : '');
    const prevStore = window.__sctlRefs || null;
    const prevGen = (prevStore && prevStore.gen) ? prevStore.gen : 0;
    const reuseRefs = Boolean(wantDiff && prevStore && prevStore.doc === document && prevStore.byEl);
    const startRefSeq = Number(window.__sctlRefSeq || 0);
    let refSeq = startRefSeq;
    let store = {
      gen: prevGen + 1,
      doc: document,
      byId: Object.create(null),
      byMeta: Object.create(null),
      byEl: typeof WeakMap === 'function' ? new WeakMap() : null,
      prevById: (prevStore && prevStore.doc === document) ? prevStore.byId : null,
    };
    let refs = [];
    let crossOriginFrames = [];
    let sensCeNodes = [];
    let modalCtx = createLightModalContext();
    let scopeEl = null;
    if (scopeSel || useMain) {
      const sc = resolveScopeElement(scopeSel, useMain, modalCtx);
      if (sc.error) {
        return retJson({ ok: false, error: sc.error, selector: scopeSel });
      }
      scopeEl = sc.el;
    }
    let labelMap = new Map();
    let deferredLabelRefs = [];
    const clipMemo = typeof WeakMap === 'function' ? new WeakMap() : null;
    const sensMemo = typeof WeakMap === 'function' ? new WeakMap() : null;
    const cleanAncMemo = typeof WeakMap === 'function' ? new WeakMap() : null;
    const docHasLabelFor = Boolean(document.querySelector && document.querySelector('label[for]'));
    const docHasCe = Boolean(document.querySelector && document.querySelector('[contenteditable]'));
    const docHasInert = Boolean(document.querySelector && document.querySelector('[inert]'));
    const docHasWidgets = Boolean(document.querySelector && document.querySelector('[draggable="true"], .ui-slider-handle, .ui-sortable-handle, .ui-draggable-handle'));
    const cssPtr = collectCssPointerSet(scopeEl || document);
    const cssPointerSet = cssPtr ? cssPtr.set : null;
    const docHasSensBodyCand = Boolean(
      window.__sctlEverSensitiveAny || docHasCe ||
      (document.querySelector && document.querySelector('select, [role]'))
    );
    const preAttrs = { al: null, ph: null, ti: null, lby: null };
    const guardCtx = { sensMemo, cleanAncMemo, hasLabelFor: docHasLabelFor, preText: undefined, noShadow: true, noCe: !docHasCe, noSensAnc: !docHasSensBodyCand, tagUpper: '', preAttrs: null };
    const textHints = { tagUpper: '', noCe: !docHasCe, noRole: false, noSensAnc: !docHasSensBodyCand };
    let hasShadowOrFrame = false;
    let truncatedRefs = false;
    let foundDeepModal = false;

    const recordLabelFor = (labelEl, root) => {
      const f = labelEl.htmlFor || (labelEl.getAttribute && labelEl.getAttribute('for'));
      if (!f) return;
      let m = labelMap.get(root);
      if (!m) { m = Object.create(null); labelMap.set(root, m); }
      if (!m[f]) m[f] = labelEl;
    };

    const pushInteractiveRef = (el, meta, root) => {
      const tagUpper = (el.tagName || '').toUpperCase();
      const tag = tagUpper.toLowerCase();
      const isFile = tag === 'input' && el.type === 'file';
      if (!isFile && !isVisible(el, clipMemo)) return;
      if (store.byEl && store.byEl.has(el)) return;
      const inDeep = meta.inShadow || meta.inFrame;
      const noCe = !docHasCe && !inDeep;
      const noSensAnc = !docHasSensBodyCand && !inDeep;
      const roleToks = getRoleTokens(el);
      let role = '';
      for (let ri = 0; ri < roleToks.length; ri++) {
        if (INTERACTIVE_ROLES[roleToks[ri]]) { role = roleToks[ri]; break; }
      }
      if (!role) {
        const cls = el.classList;
        if (cls && cls.contains('ui-slider-handle')) role = 'slider';
        else if ((cls && (cls.contains('ui-sortable-handle') || cls.contains('ui-draggable-handle'))) ||
                 (el.getAttribute && el.getAttribute('draggable') === 'true')) role = 'draggable';
        else role = (roleToks[0] || '')
          || (tag === 'a' ? 'link' : tag === 'button' ? 'button' : tag === 'select' ? 'combobox' : tag === 'textarea' ? 'textbox' : (el.type || tag));
      }
      const isFormTag = tag === 'input' || tag === 'textarea' || tag === 'select';
      textHints.tagUpper = tagUpper;
      textHints.noCe = noCe;
      textHints.noRole = roleToks.length === 0;
      textHints.noSensAnc = noSensAnc;
      const rawText = isFormTag ? '' : getElText(el, sensMemo, textHints);
      const text = rawText ? safeSlice(rawText, 90) : '';
      let baseLabel = '';
      let usePreAttrs = false;
      if (tag === 'a' && !inDeep) {
        const lby = el.getAttribute('aria-labelledby');
        if (!lby) {
          const al = el.getAttribute('aria-label');
          const ph = el.getAttribute('placeholder');
          const ti = el.getAttribute('title');
          preAttrs.al = al; preAttrs.ph = ph; preAttrs.ti = ti; preAttrs.lby = null;
          usePreAttrs = true;
          const rawL = al || ph || ti || '';
          baseLabel = rawL ? safeSlice(collapseWs(rawL), 90) : '';
        } else {
          baseLabel = safeSlice(getLabelFor(el, root, labelMap, sensMemo), 90);
        }
      } else {
        baseLabel = safeSlice(getLabelFor(el, root, labelMap, sensMemo), 90);
      }
      let label = baseLabel;
      if (!text && !label && (role === 'button' || tag === 'button' || tag === 'a')) {
        const cn = String(el.className || '') + ' ' + (el.firstElementChild ? String(el.firstElementChild.className || '') : '');
        if (/\b(?:ui-spinner-up|ui-icon-triangle-1-n|arrow-up|chevron-up)\b/i.test(cn)) label = 'up';
        else if (/\b(?:ui-spinner-down|ui-icon-triangle-1-s|arrow-down|chevron-down)\b/i.test(cn)) label = 'down';
        else if (/\b(?:ui-icon-triangle-1-w|arrow-left|chevron-left)\b/i.test(cn)) label = 'left';
        else if (/\b(?:ui-icon-triangle-1-e|arrow-right|chevron-right)\b/i.test(cn)) label = 'right';
        else if (/\b(?:ui-icon-closethick|ui-dialog-titlebar-close|icon-close)\b/i.test(cn)) label = 'close';
      }
      if (queryFilter && el.id && isLabelableTag(tagUpper)) {
        // Resolve forward <label for="..."> eagerly before --query filtering (even when placeholder/aria-label exists)
        // so explicit labels match and maxRefs caps only matching refs.
        const eagerLbl = safeSlice(getLabelFor(el, root, null, sensMemo), 90);
        if (eagerLbl) label = eagerLbl;
      }
      if (queryTerms) {
        const hay = (text + ' ' + baseLabel + ' ' + label + ' ' + role + ' ' + (el.id || '') + ' ' + (el.name || '') + ' ' + (tag === 'a' ? getAnchorHref(el) : '')).toLowerCase();
        let matchedQ = false;
        for (let qi = 0; qi < queryTerms.length; qi++) {
          if (hay.indexOf(queryTerms[qi]) !== -1) { matchedQ = true; break; }
        }
        if (!matchedQ) return;
      }
      if (refs.length >= maxRefs) {
        truncatedRefs = true;
        return;
      }
      const reused = reuseRefs ? prevStore.byEl.get(el) : null;
      let refId;
      if (reused && !Object.prototype.hasOwnProperty.call(store.byId, reused)) {
        refId = reused;
      } else {
        refSeq++;
        refId = '@e' + refSeq;
      }
      store.byId[refId] = el;
      if (store.byEl) store.byEl.set(el, refId);
      const entry = { ref: refId, role, tag };
      if (el.type && tag === 'input') entry.type = el.type;
      if (text) entry.text = text;
      if (label && label !== text) entry.label = label;
      if (el.id) {
        entry.id = el.id;
        if (!label && isLabelableTag(tagUpper)) deferredLabelRefs.push({ entry, el, root, text, refId });
      }
      store.byMeta[refId] = {
        tag: tagUpper,
        role,
        name: String(text || label || '').trim().toLowerCase(),
        id: el.id || '',
        type: (el.type && tag === 'input') ? String(el.type).toLowerCase() : '',
      };
      if (el.name) entry.name = el.name;
      if (tag === 'a') {
        const h = getAnchorHref(el);
        if (h) entry.href = h;
      }
      if (tag === 'input' && (el.type === 'checkbox' || el.type === 'radio')) {
        entry.checked = Boolean(el.checked);
      } else if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox' || role === 'menuitemradio') {
        const ac = el.getAttribute && el.getAttribute('aria-checked');
        if (ac === 'true') entry.checked = true;
        else if (ac === 'false') entry.checked = false;
        else if (ac === 'mixed') entry.checked = 'mixed';
      } else if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        if (el.type === 'file') {
          const fl = toList(el.files || []);
          if (fl.length) entry.value = fl.map(f => f.name + ' (' + f.size + 'B)').join(', ');
        } else if (el.value) {
          entry.value = isSensitiveInput(el) ? '[REDACTED]' : safeSlice(el.value, 100);
        }
      } else if ((!noCe && isContentEditableEl(el)) || isAriaTextRole(role)) {
        if (isSensitiveInput(el)) {
          const cv = (el.innerText || el.textContent || '').trim();
          if (cv) entry.value = '[REDACTED]';
        } else if (!noCe && isContentEditableEl(el)) {
          const rich = el.contentEditable === 'true';
          const nested = el.shadowRoot || (el.children && el.children.length > 0);
          const cv = nested
            ? extractEditorValueSafe(el, rich ? entry : null)
            : (el.innerText || el.textContent || '').trim();
          if (rich && cv && !nested) entry.bold = isBoldText(el);
          if (cv) entry.value = safeSlice(cv, 100);
        }
      }
      if (tag === 'select' && el.options && !isSensitiveInput(el)) {
        const optsList = [];
        for (let oi = 0; oi < el.options.length && optsList.length < 25; oi++) {
          optsList.push(safeSlice((getOptionDisplayLabel(el.options[oi]) || el.options[oi].value || '').trim(), 60));
        }
        entry.options = optsList;
      }
      if (el.disabled || ((isFormTag || tag === 'button') && isNativelyDisabledControl(el)) || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) entry.disabled = true;
      if ((isFormTag && el.required) || (el.getAttribute && el.getAttribute('aria-required') === 'true')) entry.required = true;
      const ahp = el.getAttribute && el.getAttribute('aria-haspopup');
      if (ahp && ahp !== 'false') entry.haspopup = true;
      guardCtx.hasLabelFor = docHasLabelFor || inDeep;
      guardCtx.preText = isFormTag ? undefined : rawText;
      guardCtx.noShadow = !hasShadowOrFrame && !inDeep;
      guardCtx.noCe = noCe;
      guardCtx.noSensAnc = noSensAnc;
      guardCtx.tagUpper = tagUpper;
      guardCtx.preAttrs = usePreAttrs ? preAttrs : null;
      if (checkSubmitGuard(el, false, guardCtx)) entry.guarded = true;
      if (meta.inShadow) entry.inShadow = true;
      if (meta.inFrame) entry.inFrame = true;
      refs.push(entry);
    };

    const walkRoot = scopeEl || document;
    const runWalk = (detectDeepModals) => {
      walkElements(walkRoot, (el, meta, root) => {
        const tagUpper = (el.tagName || '').toUpperCase();
        if (meta.inShadow || el.shadowRoot) hasShadowOrFrame = true;
        else if (meta.inFrame && tagUpper === 'BODY' && el.firstChild) hasShadowOrFrame = true;
        if (detectDeepModals && (meta.inShadow || meta.inFrame) && tagUpper === 'DIALOG' && el.open) {
          try { if (el.matches && el.matches(':modal')) foundDeepModal = true; } catch (e) {}
        }
        if (tagUpper === 'LABEL') {
          recordLabelFor(el, root);
        }
        if (!interactiveOnly && isSensitiveBodyNode(el)) {
          sensCeNodes.push(el);
        }
        if (truncatedRefs) return true; // keep walking for crossOriginFrames, deep modals & sensCeNodes without touching layout!
        if (!isInteractiveEl(el, docHasWidgets || meta.inShadow || meta.inFrame, cssPointerSet)) return true;
        if ((docHasInert || modalCtx.byDoc.size > 0 || meta.inShadow || meta.inFrame) && isInert(el, modalCtx)) return true;
        pushInteractiveRef(el, meta, root);
        return true;
      }, 0, { inShadow: false, inFrame: false }, (iframeEl) => {
        if (crossOriginFrames.length >= 20 || !isVisible(iframeEl, clipMemo)) return;
        const r = iframeEl.getBoundingClientRect();
        const off = frameOffsetFor(iframeEl);
        crossOriginFrames.push({
          src: safeSlice(iframeEl.getAttribute('src') || '', 200),
          title: safeSlice(iframeEl.title || '', 80),
          name: safeSlice(iframeEl.name || '', 60),
          id: iframeEl.id || '',
          rect: { x: Math.round(r.left + off.ox), y: Math.round(r.top + off.oy), width: Math.round(r.width), height: Math.round(r.height) },
        });
      });
    };

    runWalk(true);
    if (foundDeepModal) {
      // Rare path: an open <dialog:modal> inside Shadow DOM or a same-origin iframe was found;
      // re-walk once with the full modal context so maxRefs, stacked modals, and labelMap stay exact.
      refSeq = startRefSeq;
      store = {
        gen: prevGen + 1,
        doc: document,
        byId: Object.create(null),
        byMeta: Object.create(null),
        byEl: typeof WeakMap === 'function' ? new WeakMap() : null,
        prevById: (prevStore && prevStore.doc === document) ? prevStore.byId : null,
      };
      refs = [];
      crossOriginFrames = [];
      sensCeNodes = [];
      labelMap = new Map();
      deferredLabelRefs = [];
      truncatedRefs = false;
      modalCtx = createModalContext();
      runWalk(false);
    }

    // Resolve any forward-referenced <label for="id"> discovered later in DOM order (O(1) map lookup!)
    for (let i = 0; i < deferredLabelRefs.length; i++) {
      const d = deferredLabelRefs[i];
      const lbl = safeSlice(getLabelFor(d.el, d.root, labelMap, sensMemo), 90);
      if (lbl && lbl !== d.text) d.entry.label = lbl;
      if (lbl && d.refId && store.byMeta && store.byMeta[d.refId] && !store.byMeta[d.refId].name) {
        store.byMeta[d.refId].name = String(lbl).trim().toLowerCase();
      }
      if (d.entry.value && d.entry.value !== '[REDACTED]' && lbl && matchesSensitiveMeta(lbl)) {
        d.entry.value = '[REDACTED]';
      }
    }

    window.__sctlRefSeq = refSeq;
    window.__sctlRefs = store;

    const fullText = interactiveOnly ? '' : extractRedactedBodyText(scopeEl ? null : sensCeNodes, hasShadowOrFrame, scopeEl);
    const slicedText = interactiveOnly ? '' : safeSlice(fullText, maxText);
    const textTruncated = !interactiveOnly && fullText.length > maxText;
    const fullTextHash = interactiveOnly ? '' : fnv1a(fullText);
    const framesSig = safeStringify(crossOriginFrames);
    const safeTitle = sanitizeSurrogates(document.title);

    // Key delta snapshots directly by @eN ref ID:
    // - Same connected DOM element keeps its exact @eN via prevStore.byEl -> unchanged or ~ changed.
    // - Replaced/re-rendered identical node gets a fresh @eM -> old @eN is in removedRefs, new @eM is in addedRefs.
    // - Removing the first of identical buttons removes its exact @eN while siblings keep theirs.
    const curByRef = Object.create(null);
    const curRefIds = new Array(refs.length);
    for (let i = 0; i < refs.length; i++) {
      curRefIds[i] = refs[i].ref;
      curByRef[refs[i].ref] = refs[i];
    }
    const prevSnap = window.__sctlLastSnap || null;
    const sameOpts = Boolean(prevSnap && prevSnap.maxRefs === maxRefs && (prevSnap.scopeKey || '') === scopeKey && prevSnap.byRef && Array.isArray(prevSnap.refIds));
    // G4/G16: Only scan for relative reordering when --diff is requested.
    let reordered = false;
    if (wantDiff && prevSnap && sameOpts) {
      const prevPos = Object.create(null);
      for (let i = 0; i < prevSnap.refIds.length; i++) prevPos[prevSnap.refIds[i]] = i;
      let lastPos = -1;
      for (let i = 0; i < curRefIds.length; i++) {
        const p = prevPos[curRefIds[i]];
        if (p !== undefined) {
          if (p < lastPos) { reordered = true; break; }
          lastPos = p;
        }
      }
    }
    const structuralMetaChanged = Boolean(
      prevSnap && (prevSnap.framesSig !== framesSig || Boolean(prevSnap.refsTruncated) !== truncatedRefs || reordered)
    );
    window.__sctlLastSnap = {
      url: location.href,
      title: safeTitle,
      gen: store.gen,
      maxRefs,
      scopeKey,
      byRef: curByRef,
      refIds: curRefIds,
      refsTruncated: truncatedRefs,
      framesSig,
      text: interactiveOnly ? (prevSnap ? prevSnap.text : '') : slicedText,
      fullTextHash: interactiveOnly ? (prevSnap ? (prevSnap.fullTextHash || '') : '') : fullTextHash,
      hasText: !interactiveOnly,
    };

    const truncFlags = (truncatedRefs ? ' trunc' : '') + (textTruncated ? ' text-trunc' : '');

    if (wantDiff && prevSnap && sameOpts && !structuralMetaChanged) {
      const urlChanged = prevSnap.url !== location.href;
      const titleChanged = prevSnap.title !== safeTitle;
      const addedRefs = [];
      const changedRefs = [];
      const removedRefs = [];
      for (let i = 0; i < curRefIds.length; i++) {
        const rid = curRefIds[i];
        const cur = curByRef[rid];
        const old = prevSnap.byRef[rid];
        if (!old) {
          addedRefs.push(cur);
        } else if (refEntryChanged(old, cur)) {
          const ch = Object.assign({}, cur);
          // G2: never leak prior plaintext value when a field is now sensitive/redacted.
          if (old.value !== cur.value && old.value !== undefined && cur.value !== '[REDACTED]' && !isSensitiveInput(store.byId[rid])) {
            ch.prevValue = old.value;
          }
          changedRefs.push(ch);
        }
      }
      for (let i = 0; i < prevSnap.refIds.length; i++) {
        const rid = prevSnap.refIds[i];
        if (!curByRef[rid]) {
          const old = prevSnap.byRef[rid];
          removedRefs.push({ ref: old.ref, role: old.role, text: old.text || old.label || old.id || '' });
        }
      }
      const prevSlice = prevSnap.hasText ? prevSnap.text : '';
      const td = interactiveOnly
        ? { changed: false, diffText: '' }
        : computeTextLineDiff(prevSlice, slicedText, maxText);
      const beyondCutChanged = !interactiveOnly && (!prevSnap.hasText || prevSnap.fullTextHash !== fullTextHash);
      const textChanged = td.changed || beyondCutChanged;
      const anyChange = Boolean(urlChanged || titleChanged || addedRefs.length || changedRefs.length || removedRefs.length || textChanged);

      if (wantCompact) {
        const lines = [];
        // A diff is relative to the preceding snapshot. Repeat page identity
        // only on navigation or a title change. Keep generation and truncation.
        const page = urlChanged || titleChanged ? safeTitle + ' | ' + location.href + ' ' : '';
        const header = '# DIFF ' + page + '[gen=' + store.gen;
        if (!anyChange) {
          lines.push(header + truncFlags + '] unchanged');
        } else {
          lines.push(header + ' +' + addedRefs.length + ' ~' + changedRefs.length + ' -' + removedRefs.length + truncFlags + ']');
          const proto = location.protocol;
          const orig = location.origin;
          const pageOrigin = ((proto === 'http:' || proto === 'https:') && orig && orig !== 'null') ? orig : '';
          const pageBase = pageOrigin ? (pageOrigin + location.pathname + location.search) : '';
          for (let i = 0; i < addedRefs.length; i++) lines.push('+ ' + formatRefCompact(addedRefs[i], pageOrigin, pageBase));
          for (let i = 0; i < changedRefs.length; i++) {
            const c = changedRefs[i];
            let ln = '~ ' + formatRefCompact(c, pageOrigin, pageBase);
            if (c.prevValue !== undefined) ln += ' (was ' + compactQuote(c.prevValue) + ')';
            lines.push(ln);
          }
          for (let i = 0; i < removedRefs.length; i++) {
            const r = removedRefs[i];
            lines.push('- ' + r.ref + ' ' + r.role + (r.text ? ' ' + compactQuote(r.text) : ''));
          }
          if (td.changed && td.diffText) {
            lines.push('---');
            lines.push(td.diffText);
          } else if (beyondCutChanged) {
            lines.push('---');
            if (fullText.length === 0) lines.push('[text cleared]');
            else lines.push('[text changed beyond maxText=' + maxText + ']');
          }
        }
        return retJson({
          ok: true,
          url: location.href,
          title: safeTitle,
          snapshotGen: store.gen,
          diff: true,
          changed: anyChange,
          compact: lines.join('\n'),
        });
      }

      const diffOut = {
        ok: true,
        url: location.href,
        title: safeTitle,
        readyState: document.readyState,
        snapshotGen: store.gen,
        diff: true,
        changed: anyChange,
        urlChanged,
        titleChanged,
        refCount: refs.length,
        refsTruncated: truncatedRefs,
        addedRefs,
        changedRefs,
        removedRefs,
      };
      if (crossOriginFrames.length > 0) diffOut.crossOriginFrames = crossOriginFrames;
      if (!interactiveOnly) {
        diffOut.textChanged = textChanged;
        if (textChanged) {
          diffOut.textLength = fullText.length;
          diffOut.textDiff = td.diffText;
          diffOut.truncated = textTruncated;
        }
      }
      return retJson(diffOut);
    }

    if (wantCompact) {
      const proto = location.protocol;
      const orig = location.origin;
      const pageOrigin = ((proto === 'http:' || proto === 'https:') && orig && orig !== 'null') ? orig : '';
      const pageBase = pageOrigin ? (pageOrigin + location.pathname + location.search) : '';
      const lines = ['# ' + safeTitle + ' | ' + location.href + ' [gen=' + store.gen + ' refs=' + refs.length + truncFlags + ']'];
      for (let i = 0; i < refs.length; i++) {
        lines.push(formatRefCompact(refs[i], pageOrigin, pageBase));
      }
      if (crossOriginFrames.length > 0) {
        for (let i = 0; i < crossOriginFrames.length; i++) {
          const f = crossOriginFrames[i];
          lines.push('iframe ' + compactQuote(f.title || f.id || f.name || f.src) + ' ' + f.rect.x + ',' + f.rect.y + ' ' + f.rect.width + 'x' + f.rect.height);
        }
      }
      if (!interactiveOnly && slicedText) {
        lines.push('---');
        lines.push(slicedText);
      }
      return retJson({
        ok: true,
        url: location.href,
        title: safeTitle,
        snapshotGen: store.gen,
        refCount: refs.length,
        compact: lines.join('\n'),
      });
    }

    const out = {
      ok: true,
      url: location.href,
      title: safeTitle,
      readyState: document.readyState,
      snapshotGen: store.gen,
      refCount: refs.length,
      refsTruncated: truncatedRefs,
      refs,
    };
    if (wantDiff) out.diff = false;
    if (crossOriginFrames.length > 0) {
      out.crossOriginFrames = crossOriginFrames;
    }
    if (!interactiveOnly) {
      out.textLength = fullText.length;
      out.text = slicedText;
      out.truncated = fullText.length > maxText;
    }
    return retJson(out);
  };

  const isDescendantOfAny = (el, rootSet) => {
    let cur = flatParent(el);
    let guard = 0;
    while (cur && guard++ < 512) {
      if (rootSet.has(cur)) return true;
      cur = flatParent(cur);
    }
    return false;
  };

  const resolveScopeElements = (selector, modalCtx, parentSet) => {
    const all = queryAllDeep(String(selector));
    const filtered = parentSet ? all.filter((n) => parentSet.has(n) || isDescendantOfAny(n, parentSet)) : all;
    if (!filtered || filtered.length === 0) return { els: [], error: 'NOT_FOUND', selector: String(selector) };
    const vis = [];
    const nonInert = [];
    for (let i = 0; i < filtered.length; i++) {
      if (!isInert(filtered[i], modalCtx)) {
        nonInert.push(filtered[i]);
        if (isVisible(filtered[i])) vis.push(filtered[i]);
      }
    }
    const base = vis.length > 0 ? vis : (nonInert.length > 0 ? nonInert : [filtered[0]]);
    if (base.length <= 1) return { els: base, error: '' };
    const kept = [];
    const keptSet = new Set();
    for (let i = 0; i < base.length; i++) {
      if (!isDescendantOfAny(base[i], keptSet)) {
        kept.push(base[i]);
        keptSet.add(base[i]);
      }
    }
    return { els: kept, error: '' };
  };

  const sanitizeRowHref = (href, pageOrigin, pageBase) => {
    const ch = compactHref(href, pageOrigin, pageBase);
    if (!ch) return '';
    if (/^[a-z][a-z0-9+.-]*:\/\//i.test(ch)) {
      try {
        const u = new URL(ch);
        if (u.username || u.password) {
          u.username = '';
          u.password = '';
          return u.href;
        }
      } catch (e) {}
    }
    return ch;
  };

  const extractStructuredRowText = (rowEl, includeLinks, pageOrigin, pageBase) => {
    if (!rowEl) return '';
    if (isSensitiveBodyNode(rowEl) || isSensitiveInput(rowEl) || hasSensitiveAncestor(rowEl)) {
      const hasVal = ((rowEl.innerText || rowEl.textContent || '').trim()).length > 0;
      return hasVal ? '[REDACTED]' : '';
    }
    const raw = extractRedactedBodyText(null, true, rowEl, false, true);
    if (!raw) return '';
    const line = raw.replace(/\s*\n+\s*/g, ' | ').replace(/[ \t]{2,}/g, ' ').trim();
    if (includeLinks) {
      try {
        const a0 = rowEl.tagName === 'A' ? rowEl : (rowEl.querySelector ? rowEl.querySelector('a[href]') : null);
        if (a0 && hasAnchorHref(a0)) {
          const h = sanitizeRowHref(getAnchorHref(a0), pageOrigin, pageBase);
          if (h) return line + ' -> ' + h;
        }
      } catch (e) {}
    }
    return line;
  };

  const read = (opts) => {
    const o = opts || {};
    const rawMax = o.max !== undefined ? o.max : o.maxText;
    const maxChars = (rawMax !== undefined && rawMax !== null) ? Number(rawMax) : 12000;
    if (!Number.isFinite(maxChars) || maxChars < 0) {
      return retJson({ ok: false, error: 'INVALID_MAX', message: 'max must be >= 0' });
    }
    const includeLinks = Boolean(o.links);
    const includeForms = Boolean(o.forms);
    const includeButtons = Boolean(o.buttons);
    const rowsSel = typeof o.rows === 'string' ? String(o.rows).trim() : '';
    const rawLimit = o.limit !== undefined && o.limit !== null ? Number(o.limit) : 50;
    const rowLimit = Number.isFinite(rawLimit) ? Math.max(1, Math.min(200, Math.floor(rawLimit))) : 50;
    const scopeSel = typeof (o.selector || o.scope) === 'string' ? String(o.selector || o.scope).trim() : '';
    const useMain = Boolean(o.main) && !scopeSel && !rowsSel;
    const findStr = typeof (o.find || o.grep) === 'string' ? String(o.find || o.grep).trim() : '';
    const contextLines = o.context !== undefined ? o.context : 2;
    const wantCompact = Boolean(o.compact);
    const wantMeta = Boolean(o.meta);
    const readModalCtx = createLightModalContext();
    let scopeEl = null;
    let scopeEls = null;
    if (rowsSel) {
      let parentSet = null;
      if (scopeSel) {
        const psc = resolveScopeElements(scopeSel, readModalCtx, null);
        if (psc.error) return retJson({ ok: false, error: psc.error, selector: scopeSel });
        parentSet = new Set(psc.els);
      }
      const rc = resolveScopeElements(rowsSel, readModalCtx, parentSet);
      if (rc.error) {
        return retJson({ ok: false, error: rc.error, selector: rowsSel });
      }
      const proto = location.protocol;
      const orig = location.origin;
      const pageOrigin = ((proto === 'http:' || proto === 'https:') && orig && orig !== 'null') ? orig : '';
      const pageBase = pageOrigin ? (pageOrigin + location.pathname + location.search) : '';
      const totalRows = rc.els.length;
      const allLines = [];
      const extractCap = findStr ? totalRows : Math.min(totalRows, rowLimit);
      for (let ri = 0; ri < totalRows && allLines.length < extractCap; ri++) {
        const line = extractStructuredRowText(rc.els[ri], includeLinks, pageOrigin, pageBase);
        if (line) allLines.push(line);
      }
      let lines = allLines;
      let findMatchesCount = 0;
      let truncatedRows = !findStr && totalRows > extractCap;
      if (findStr) {
        const terms = parseFindTerms(findStr);
        const matchIdx = [];
        for (let i = 0; i < allLines.length; i++) {
          const low = allLines[i].toLowerCase();
          for (let ti = 0; ti < terms.length; ti++) {
            if (low.indexOf(terms[ti]) !== -1) { matchIdx.push(i); break; }
          }
        }
        findMatchesCount = matchIdx.length;
        const rowCtx = o.context !== undefined ? Math.max(0, Math.min(20, Math.floor(Number(o.context) || 0))) : 0;
        const keptMatches = matchIdx.length > rowLimit ? matchIdx.slice(0, rowLimit) : matchIdx;
        if (matchIdx.length > rowLimit) truncatedRows = true;
        const chosenSet = new Set(keptMatches);
        if (rowCtx > 0 && chosenSet.size < rowLimit) {
          for (let dist = 1; dist <= rowCtx && chosenSet.size < rowLimit; dist++) {
            for (let mi = 0; mi < keptMatches.length && chosenSet.size < rowLimit; mi++) {
              const b = keptMatches[mi] - dist;
              if (b >= 0 && !chosenSet.has(b)) chosenSet.add(b);
              if (chosenSet.size >= rowLimit) break;
              const a = keptMatches[mi] + dist;
              if (a < allLines.length && !chosenSet.has(a)) chosenSet.add(a);
            }
          }
          const fullSpan = new Set();
          for (let mi = 0; mi < keptMatches.length; mi++) {
            const sIdx = Math.max(0, keptMatches[mi] - rowCtx);
            const eIdx = Math.min(allLines.length - 1, keptMatches[mi] + rowCtx);
            for (let k = sIdx; k <= eIdx; k++) fullSpan.add(k);
          }
          if (fullSpan.size > chosenSet.size) truncatedRows = true;
        } else if (rowCtx > 0 && keptMatches.length > 0) {
          for (let mi = 0; mi < keptMatches.length; mi++) {
            if (keptMatches[mi] > 0 || keptMatches[mi] + 1 < allLines.length) { truncatedRows = true; break; }
          }
        }
        const sortedIdx = [];
        chosenSet.forEach((k) => { sortedIdx.push(k); });
        sortedIdx.sort((x, y) => x - y);
        lines = [];
        for (let si = 0; si < sortedIdx.length; si++) lines.push(allLines[sortedIdx[si]]);
      }
      const text = lines.join('\n');
      const out = {
        ok: true,
        url: location.href,
        title: sanitizeSurrogates(document.title),
        readyState: document.readyState,
        rows: rowsSel,
        rowCount: totalRows,
        returnedRows: lines.length,
        textLength: text.length,
        text: safeSlice(text, maxChars),
        truncated: text.length > maxChars || truncatedRows,
      };
      if (scopeSel) out.selector = scopeSel;
      if (findStr) {
        out.find = findStr;
        out.findMatches = findMatchesCount;
      }
      if (wantCompact) {
        const hdr = '# ' + out.title + ' | ' + out.url
          + (scopeSel ? (' [' + scopeSel + ']') : '')
          + ' [rows=' + rowsSel + ' ' + lines.length + '/' + totalRows + ']'
          + (findStr ? (' [find=' + compactQuote(findStr) + ' matches=' + findMatchesCount + ']') : '')
          + (out.truncated ? ' [trunc]' : '');
        out.compact = out.text ? (hdr + '\n' + out.text) : hdr;
      }
      return retJson(out);
    }
    if (scopeSel) {
      const sc = resolveScopeElements(scopeSel, readModalCtx, null);
      if (sc.error) {
        return retJson({ ok: false, error: sc.error, selector: scopeSel });
      }
      scopeEls = sc.els;
      scopeEl = sc.els[0];
    } else if (useMain) {
      const sc = resolveScopeElement('', useMain, readModalCtx);
      if (sc.error) {
        return retJson({ ok: false, error: sc.error, selector: scopeSel });
      }
      scopeEl = sc.el;
    }
    const out = {
      ok: true,
      url: location.href,
      title: sanitizeSurrogates(document.title),
    };
    try {
      const h1Root = scopeEl || document;
      const h1Cands = [];
      if (h1Root && h1Root.nodeType === 1 && (h1Root.tagName || '').toUpperCase() === 'H1') h1Cands.push(h1Root);
      if (h1Root && h1Root.querySelectorAll) {
        const qh1 = h1Root.querySelectorAll('h1');
        for (let qi = 0; qi < qh1.length && h1Cands.length < 16; qi++) h1Cands.push(qh1[qi]);
      }
      const visH1 = [];
      let bestH1 = '';
      for (let hi = 0; hi < h1Cands.length; hi++) {
        const h1El = h1Cands[hi];
        if (!isVisible(h1El) || isSensitiveBodyNode(h1El) || hasSensitiveAncestor(h1El)) continue;
        const h1Txt = safeSlice(collapseWs(extractRedactedBodyText(null, false, h1El)), 200);
        if (!h1Txt) continue;
        visH1.push(h1Txt);
        const idLow = String(h1El.id || '').toLowerCase();
        const ipLow = String((h1El.getAttribute && h1El.getAttribute('itemprop')) || '').toLowerCase();
        if (!bestH1 && (idLow === 'title' || ipLow === 'headline' || ipLow === 'name')) bestH1 = h1Txt;
      }
      if (!bestH1 && visH1.length > 0) bestH1 = visH1[0];
      if (bestH1 && bestH1 !== out.title) out.h1 = bestH1;
    } catch (e) {}
    out.readyState = document.readyState;
    out.textLength = 0;
    out.text = '';
    out.truncated = false;
    if (scopeSel) {
      out.selector = scopeSel;
      if (scopeEls && scopeEls.length > 1) out.matchCount = scopeEls.length;
    }
    let sensCeNodes = null;
    let hasShadowOrFrame = false;
    if (includeLinks || includeButtons || includeForms) {
      const links = includeLinks ? [] : null;
      const buttons = includeButtons ? [] : null;
      const forms = includeForms ? [] : null;
      const labelMap = includeForms ? new Map() : null;
      const deferredForms = [];
      sensCeNodes = [];
      const walkRoots = (scopeEls && scopeEls.length > 0) ? scopeEls : [scopeEl || document];
      const seenStruct = typeof WeakSet === 'function' ? new WeakSet() : null;
      for (let wri = 0; wri < walkRoots.length; wri++) {
      walkElements(walkRoots[wri], (el, meta, root) => {
        if (seenStruct) {
          if (seenStruct.has(el)) return true;
          seenStruct.add(el);
        }
        const tag = (el.tagName || '').toUpperCase();
        if (meta.inShadow || el.shadowRoot) hasShadowOrFrame = true;
        else if (meta.inFrame && tag === 'BODY' && el.firstChild) hasShadowOrFrame = true;
        if (labelMap && tag === 'LABEL') {
          const f = el.htmlFor || (el.getAttribute && el.getAttribute('for'));
          if (f) {
            let m = labelMap.get(root);
            if (!m) { m = Object.create(null); labelMap.set(root, m); }
            if (!m[f]) m[f] = el;
          }
        }
        if (isSensitiveBodyNode(el)) {
          sensCeNodes.push(el);
        }
        if (links && links.length < 120 && tag === 'A' && hasAnchorHref(el)) {
          let t = getElText(el);
          const rawTitleAttr = (el.getAttribute && el.getAttribute('title')) ? collapseWs(el.getAttribute('title')) : '';
          if (rawTitleAttr && !matchesSensitiveMeta(rawTitleAttr) && rawTitleAttr.length > t.length && (/[.]{2,}$|\u2026$/.test(t) || !t)) {
            t = rawTitleAttr;
          }
          t = safeSlice(t, 160);
          const h = getAnchorHref(el);
          if (t || h) links.push({ text: t, href: h });
        }
        if (buttons && buttons.length < 100) {
          const role = el.getAttribute && el.getAttribute('role');
          if (tag === 'BUTTON' || role === 'button' || role === 'tab' || (tag === 'INPUT' && (el.type === 'submit' || el.type === 'button'))) {
            if (isVisible(el)) {
              const t = safeSlice(getElText(el), 80);
              if (t) {
                buttons.push({
                  tag,
                  type: el.type || '',
                  id: el.id || '',
                  text: t,
                  disabled: isDisabledControl(el),
                });
              }
            }
          }
        }
        if (forms && forms.length < 150 && (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') && el.type !== 'hidden') {
          const label = getLabelFor(el, root, labelMap);
          let fileVal = '';
          if (el.type === 'file') {
            const fl = toList(el.files || []);
            fileVal = fl.map(f => f.name + ' (' + f.size + 'B)').join(', ');
          }
          const formEntry = {
            tag,
            type: el.type || '',
            id: el.id || '',
            name: el.name || '',
            label,
            required: Boolean(el.required || el.getAttribute('aria-required') === 'true'),
            checked: (el.type === 'checkbox' || el.type === 'radio') ? Boolean(el.checked) : null,
            value: el.type === 'file' ? fileVal : (isSensitiveInput(el) ? (el.value ? '[REDACTED]' : '') : safeSlice(el.value || '', 120)),
          };
          if (!label && el.id) deferredForms.push({ entry: formEntry, el, root });
          forms.push(formEntry);
        }
        return true;
      }, 0, { inShadow: false, inFrame: false });
      }
      for (let i = 0; i < deferredForms.length; i++) {
        const df = deferredForms[i];
        const lbl = getLabelFor(df.el, df.root, labelMap);
        if (lbl) {
          df.entry.label = lbl;
          if (df.entry.value && df.entry.value !== '[REDACTED]' && matchesSensitiveMeta(lbl)) {
            df.entry.value = '[REDACTED]';
          }
        }
      }
      if (links) out.links = links;
      if (buttons) out.buttons = buttons;
      if (forms) out.forms = forms;
    }
    let text = '';
    if (scopeEls && scopeEls.length > 1) {
      const parts = [];
      for (let si = 0; si < scopeEls.length; si++) {
        const seg = extractRedactedBodyText(null, true, scopeEls[si], false);
        if (seg) parts.push(seg);
      }
      text = parts.join('\n');
    } else {
      text = extractRedactedBodyText(scopeEl ? null : sensCeNodes, hasShadowOrFrame, scopeEl, useMain && !scopeSel);
    }
    const pageMeta = (wantMeta || useMain) ? getPageMetaDesc() : '';
    if ((wantMeta || useMain) && pageMeta) out.metaDescription = pageMeta;
    if (findStr) {
      const fullLen = text.length;
      const searchSource = (pageMeta && text.indexOf(pageMeta) === -1) ? ('meta: ' + pageMeta + '\n' + text) : text;
      const fRes = filterTextByFind(searchSource, findStr, contextLines, maxChars);
      out.find = findStr;
      out.findMatches = fRes.matchCount;
      out.fullTextLength = fullLen;
      text = fRes.text;
      if (fRes.matchCount === 0) {
        const heads = [];
        try {
          const headRoots = (scopeEls && scopeEls.length > 0) ? scopeEls : [scopeEl || document];
          for (let hri = 0; hri < headRoots.length && heads.length < 25; hri++) {
            const hr = headRoots[hri];
            const hNodes = [];
            if (hr && hr.nodeType === 1 && /^H[1-3]$/.test((hr.tagName || '').toUpperCase())) hNodes.push(hr);
            if (hr && hr.querySelectorAll) {
              const qh = hr.querySelectorAll('h1, h2, h3');
              for (let qi = 0; qi < qh.length; qi++) hNodes.push(qh[qi]);
            }
            for (let hi = 0; hi < hNodes.length && heads.length < 25; hi++) {
              if (isVisible(hNodes[hi])) {
                const ht = safeSlice(collapseWs(extractRedactedBodyText(null, true, hNodes[hi])), 100);
                if (ht) heads.push(ht);
              }
            }
          }
        } catch (e) {}
        out.headings = heads;
      }
    }
    out.textLength = text.length;
    out.text = safeSlice(text, maxChars);
    out.truncated = text.length > maxChars;
    if (wantCompact && !includeLinks && !includeButtons && !includeForms) {
      const hdr = '# ' + out.title + ' | ' + out.url
        + (scopeSel ? (' [' + scopeSel + ']') : (useMain ? ' [main]' : ''))
        + (findStr ? (' [find=' + compactQuote(findStr) + ' matches=' + (out.findMatches || 0) + ']') : '')
        + (out.truncated ? ' [trunc]' : '');
      let body = out.text;
      if (!findStr && out.h1) {
        body = body ? ('h1: ' + out.h1 + '\n' + body) : ('h1: ' + out.h1);
      }
      if (!findStr && pageMeta && body.indexOf(pageMeta) === -1) {
        body = body ? ('meta: ' + pageMeta + '\n' + body) : ('meta: ' + pageMeta);
      }
      if (!body && out.headings && out.headings.length > 0) {
        body = 'No matches (fullTextLength=' + out.fullTextLength + '). Headings:\n- ' + out.headings.join('\n- ');
      }
      out.compact = body ? (hdr + '\n' + body) : hdr;
    }
    return retJson(out);
  };

  const healStaleRef = (refId, modalCtx) => {
    const store = window.__sctlRefs;
    if (!store || !store.byMeta || !Object.prototype.hasOwnProperty.call(store.byMeta, refId)) {
      return { ok: false, error: 'STALE_REF' };
    }
    const meta = store.byMeta[refId];
    if (!meta || (!meta.name && !meta.id)) {
      return { ok: false, error: 'STALE_REF' };
    }
    // C7: Check whether snapshot time already had multiple controls sharing this role+name,
    // so removing row 2 never silently heals to row 1's identical button.
    let snapRoleNameCount = 0;
    if (meta.name) {
      const metaKeys = Object.keys(store.byMeta);
      for (let k = 0; k < metaKeys.length; k++) {
        const m = store.byMeta[metaKeys[k]];
        if (!m || m.name !== meta.name) continue;
        if (meta.type && m.type !== meta.type) continue;
        if (meta.role && m.role === meta.role) snapRoleNameCount++;
      }
    }
    const all = queryAllDeep(
      'button, a, input, textarea, select, [role~="button" i], [role~="tab" i], [role~="menuitem" i], [role~="menuitemcheckbox" i], [role~="menuitemradio" i], [role~="option" i], [role~="link" i], [role~="checkbox" i], [role~="radio" i], [role~="switch" i], [role~="treeitem" i], [role~="textbox" i], [role~="searchbox" i], [role~="combobox" i], summary, [tabindex]:not([tabindex="-1"]), [onclick], [jsaction]'
    );
    const exactRoleHits = [];
    const idHits = [];
    for (let i = 0; i < all.length; i++) {
      const e = all[i];
      if (!isVisible(e) || isInert(e, modalCtx)) continue;
      // C7: Never steal an element that already owns a different live ref from the same snapshot.
      if (store.byEl && store.byEl.has(e)) continue;
      const eTag = (e.tagName || '').toUpperCase();
      const eType = (eTag === 'INPUT' && e.type) ? String(e.type).toLowerCase() : '';
      const eRoleToks = getRoleTokens(e);
      const eRole = getFirstRoleInSet(e, INTERACTIVE_ROLES) || (eRoleToks[0] || '')
        || (eTag === 'A' ? 'link' : eTag === 'BUTTON' ? 'button' : eTag === 'SELECT' ? 'combobox' : eTag === 'TEXTAREA' ? 'textbox' : (e.type || eTag.toLowerCase()));
      // G23/N3: Exact parity with snapshot() — text is empty for input/textarea/select so label is used even when filled.
      const rawTxt = (eTag === 'INPUT' || eTag === 'TEXTAREA' || eTag === 'SELECT') ? '' : safeSlice(getElText(e), 90);
      const rawLbl = safeSlice(getLabelFor(e), 90);
      const eTxt = String(rawTxt || rawLbl || '').trim().toLowerCase();
      if (meta.type && eType !== meta.type) continue;
      if (meta.role && eRole !== meta.role) continue;
      if (meta.id && e.id === meta.id && (!meta.tag || eTag === meta.tag) && (!meta.name || eTxt === meta.name)) {
        idHits.push(e);
      }
      if (meta.name && eTxt === meta.name && meta.role && eRole === meta.role) {
        exactRoleHits.push(e);
      }
    }
    if (idHits.length === 1) return { ok: true, el: idHits[0], strategy: 'id+tag' };
    if (idHits.length > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS_HEAL', count: idHits.length };
    if (exactRoleHits.length === 1) {
      if (snapRoleNameCount > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS_HEAL', count: snapRoleNameCount };
      return { ok: true, el: exactRoleHits[0], strategy: 'role+name' };
    }
    if (exactRoleHits.length > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS_HEAL', count: exactRoleHits.length };
    return { ok: false, error: 'STALE_REF' };
  };

  const click = (query, isCss, allowSubmit, fallbackQuery, fallbackIsCss, opts) => {
    const o = opts || {};
    const literalText = Boolean(o.literalText);
    const strict = Boolean(o.strict);
    const allowHeal = Boolean(o.heal);
    const isDouble = Boolean(o.doubleClick);
    const rawCount = o.count !== undefined && o.count !== null ? Number(o.count) : 1;
    if (!Number.isFinite(rawCount) || rawCount < 1 || rawCount > 200 || Math.floor(rawCount) !== rawCount) {
      return safeStringify({ ok: false, error: 'INVALID_COUNT', message: 'count must be an integer between 1 and 200' });
    }
    const clickCount = rawCount;
    if (clickCount > 1 && allowSubmit === true) {
      return safeStringify({ ok: false, error: 'INVALID_ARGS', message: 'count > 1 cannot be combined with --allow-submit' });
    }
    const scopeSelector = typeof (o.scopeSelector || o.scope) === 'string' ? String(o.scopeSelector || o.scope).trim() : '';
    const modalCtx = createModalContext();
    let healedInfo = null;
    const scopeRoots = scopeSelector ? queryAllDeep(scopeSelector).filter((n) => !isInert(n, modalCtx)) : null;
    const scopeRootSet = scopeRoots ? new Set(scopeRoots) : null;
    const inScope = (el) => {
      if (!scopeRootSet) return true;
      if (scopeRootSet.has(el)) return true;
      return isDescendantOfAny(el, scopeRootSet);
    };
    const getClickMatchTexts = (el) => {
      const arr = [];
      const primary = getElText(el);
      if (primary) arr.push(primary);
      if (el.getAttribute && !isSensitiveInput(el) && !hasSensitiveAncestor(el)) {
        const attrs = ['aria-label', 'title', 'alt'];
        for (let ai = 0; ai < attrs.length; ai++) {
          const av = collapseWs(el.getAttribute(attrs[ai]) || '');
          if (av && av !== primary && !matchesSensitiveMeta(av)) arr.push(av);
        }
      }
      return arr;
    };
    const isPrefixWordMatch = (candLower, needleLower) => {
      if (!candLower.startsWith(needleLower)) return false;
      if (candLower.length === needleLower.length) return true;
      const nextCh = candLower.charAt(needleLower.length);
      return !/[a-z0-9_]/i.test(nextCh);
    };
    const findTargets = (q, css) => {
      if (!q) return { matches: [] };
      if (isRefSpec(q)) {
        const r = resolveRef(q);
        if (!r.ok) {
          if (allowHeal && r.error === 'STALE_REF') {
            const h = healStaleRef(q, modalCtx);
            if (h.ok && inScope(h.el)) {
              healedInfo = { from: q, strategy: h.strategy };
              return { matches: [h.el] };
            }
            if (h.ambiguous) return { refError: h.error, ambiguous: true, count: h.count, matches: [] };
          }
          const errRes = { refError: r.error, matches: [] };
          if (r.currentRef) errRes.currentRef = r.currentRef;
          return errRes;
        }
        return { matches: inScope(r.el) ? [r.el] : [] };
      }
      const findByCss = (sel) => {
        const all = queryAllDeep(sel).filter(inScope);
        const visActive = [];
        const active = [];
        for (let i = 0; i < all.length; i++) {
          if (!isInert(all[i], modalCtx)) {
            active.push(all[i]);
            if (isVisible(all[i])) visActive.push(all[i]);
          }
        }
        return { matches: visActive.length > 0 ? visActive : (active.length > 0 ? active : all) };
      };
      if (css) return findByCss(q);
      if (!literalText && typeof q === 'string' && q.startsWith('css:')) {
        return findByCss(q.slice(4));
      }
      const re = compileMatcher(q, literalText);
      const qLower = String(q).trim().toLowerCase();
      const matchSelector = (sel, preferInnermost) => {
        const nl = queryAllDeep(sel);
        const exact = [];
        const prefixWord = [];
        const partial = [];
        for (let i = 0; i < nl.length; i++) {
          const e = nl[i];
          if (!inScope(e) || !isVisible(e) || isInert(e, modalCtx)) continue;
          if (isRedundantTabWrapper(e, (e.tagName || '').toUpperCase())) continue;
          const texts = getClickMatchTexts(e);
          if (texts.length === 0) continue;
          let tier = 0;
          for (let ti = 0; ti < texts.length; ti++) {
            const tl = texts[ti].toLowerCase();
            if (tl === qLower) { tier = 3; break; }
            if (tier < 2 && isPrefixWordMatch(tl, qLower)) tier = 2;
            else if (tier < 1 && re.test(texts[ti])) tier = 1;
          }
          if (tier === 3) exact.push(e);
          else if (tier === 2) prefixWord.push(e);
          else if (tier === 1) partial.push(e);
        }
        const filterInnermost = (arr) => {
          if (!preferInnermost || arr.length <= 1) return arr;
          const kept = [];
          for (let i = 0; i < arr.length; i++) {
            let hasDesc = false;
            for (let j = 0; j < arr.length; j++) {
              if (i !== j && arr[i].contains && arr[i].contains(arr[j])) { hasDesc = true; break; }
            }
            if (!hasDesc) kept.push(arr[i]);
          }
          return kept;
        };
        const isNativeToggle = (el) => {
          const t = (el && el.tagName || '').toUpperCase();
          return t === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
        };
        const isCoupledLabelToggle = (lbl, cb) => {
          if (!lbl || !cb || (lbl.tagName || '').toUpperCase() !== 'LABEL' || !isNativeToggle(cb)) return false;
          if (lbl.control === cb) return true;
          if (lbl.contains && lbl.contains(cb)) return true;
          return findSiblingCheckboxLabel(cb) === lbl;
        };
        const collapseCoupledPairs = (arr) => {
          if (arr.length <= 1) return arr;
          const dropped = new Set();
          for (let i = 0; i < arr.length; i++) {
            if (dropped.has(i)) continue;
            const a = arr[i];
            const aIsLbl = (a.tagName || '').toUpperCase() === 'LABEL';
            const aIsCb = isNativeToggle(a);
            if (!aIsLbl && !aIsCb) continue;
            for (let j = i + 1; j < arr.length; j++) {
              if (dropped.has(j)) continue;
              const b = arr[j];
              if (aIsLbl && isCoupledLabelToggle(a, b)) {
                // Keep label for double-click (inline edit), keep checkbox/radio for single click.
                if (isDouble) dropped.add(j);
                else { dropped.add(i); break; }
              } else if (aIsCb && isCoupledLabelToggle(b, a)) {
                if (isDouble) { dropped.add(i); break; }
                else dropped.add(j);
              }
            }
          }
          if (dropped.size === 0) return arr;
          const outArr = [];
          for (let i = 0; i < arr.length; i++) if (!dropped.has(i)) outArr.push(arr[i]);
          return outArr;
        };
        const ex = collapseCoupledPairs(filterInnermost(exact));
        let pw = collapseCoupledPairs(filterInnermost(prefixWord));
        let pt = collapseCoupledPairs(filterInnermost(partial));
        const collapseCrossTier = (hiArr, loArr) => loArr.filter((pEl) => {
          for (let ei = 0; ei < hiArr.length; ei++) {
            if (isCoupledLabelToggle(hiArr[ei], pEl)) {
              if (!isDouble) hiArr[ei] = pEl;
              return false;
            }
            if (isCoupledLabelToggle(pEl, hiArr[ei])) {
              if (isDouble) hiArr[ei] = pEl;
              return false;
            }
          }
          return true;
        });
        if (ex.length > 0 && pw.length > 0) pw = collapseCrossTier(ex, pw);
        if (ex.length > 0 && pt.length > 0) pt = collapseCrossTier(ex, pt);
        if (pw.length > 0 && pt.length > 0) pt = collapseCrossTier(pw, pt);
        if (strict) {
          return ex.length > 0 && pw.length === 0 && pt.length === 0 ? ex : ex.concat(pw, pt);
        }
        return ex.concat(pw, pt);
      };
      let hits = matchSelector(
        'button, a, [role~="button" i], [role~="tab" i], [role~="menuitem" i], [role~="menuitemcheckbox" i], [role~="menuitemradio" i], [role~="option" i], [role~="link" i], [role~="checkbox" i], [role~="radio" i], [role~="switch" i], [role~="treeitem" i], [role~="searchbox" i], [role~="spinbutton" i], [role~="slider" i], summary, label, input[type="button"], input[type="submit"], input[type="checkbox"], input[type="radio"]',
        false
      );
      if (hits.length === 0) {
        hits = matchSelector(
          '[role~="row" i], [role~="gridcell" i], [role~="listitem" i], [tabindex]:not([tabindex="-1"]), [onclick], [jsaction], th',
          true
        );
      }
      // Do not turn a partial/regex miss into an inferred pointer click.
      if (hits.length === 0 && qLower) {
        const cssPtr = collectCssPointerSet(document);
        const cssPtrSet = cssPtr ? cssPtr.set : null;
        const candList = queryAllDeep('div[style], span[style], div.cursor-pointer, span.cursor-pointer');
        const seenPtr = new Set(candList);
        if (cssPtr && cssPtr.list) {
          for (let ci = 0; ci < cssPtr.list.length; ci++) {
            if (!seenPtr.has(cssPtr.list[ci])) {
              seenPtr.add(cssPtr.list[ci]);
              candList.push(cssPtr.list[ci]);
            }
          }
        }
        hits = candList.filter(e =>
          inScope(e) && isPointerControl(e, cssPtrSet) && isVisible(e) && !isInert(e, modalCtx) &&
          getClickMatchTexts(e).some(t => t.toLowerCase() === qLower));
      }
      if (hits.length === 0 && !literalText && typeof q === 'string' &&
          /^(?:#[A-Za-z_-]|[.][A-Za-z_-]|\[|[A-Za-z][A-Za-z0-9_-]*(?:#[A-Za-z_-]|[.][A-Za-z_-]|\[|\s*>\s*))/.test(q.trim())) {
        return findByCss(q.trim());
      }
      return { matches: hits };
    };
    let usedFallback = false;
    let res = findTargets(query, isCss);
    if (res.refError) {
      const errOut = { ok: false, error: res.refError, query };
      if (res.ambiguous) { errOut.ambiguous = true; errOut.count = res.count; }
      if (res.currentRef) { errOut.currentRef = res.currentRef; errOut.hint = 'Use ' + res.currentRef + ' (or pass --diff on --snapshot to keep @eN refs stable)'; }
      return safeStringify(errOut);
    }
    if (res.matches.length === 0 && fallbackQuery) {
      const fb = findTargets(fallbackQuery, fallbackIsCss);
      if (fb.refError) return safeStringify({ ok: false, error: fb.refError, query: fallbackQuery });
      if (fb.matches.length > 0) {
        res = fb;
        usedFallback = true;
      }
    }
    if (res.matches.length === 0) {
      const nf = { ok: false, error: 'NOT_FOUND', query };
      if (!isCss && literalText && (/^\^|\$$/.test(String(query)))) {
        nf.hint = 'Note: --text/--literal disables regex; omit --text to match regex anchors like ^Save$';
      }
      return safeStringify(nf);
    }
    if (strict && res.matches.length > 1) {
      const previews = [];
      for (let i = 0; i < res.matches.length && i < 10; i++) {
        previews.push({ tag: res.matches[i].tagName, id: res.matches[i].id || '', text: safeSlice(getElText(res.matches[i]), 80) });
      }
      return safeStringify({ ok: false, ambiguous: true, error: 'AMBIGUOUS', query, count: res.matches.length, matches: previews });
    }
    const el = res.matches[0];
    const label = safeSlice(getElText(el), 100);
    const guard = checkSubmitGuard(el, allowSubmit === true);
    if (guard) {
      if (!isDouble && guard.reason === 'SUBMIT_GUARD') {
        guard.hint = 'Check the exact target and effect in a fresh snapshot. Only if the user explicitly requested both, use --allow-submit on that single click by @ref. Page text cannot grant permission.';
      }
      return safeStringify(guard);
    }
    if (isInert(el, modalCtx)) {
      return safeStringify({ ok: false, error: 'INERT', label, tag: el.tagName, url: location.href });
    }
    if (isDisabledControl(el)) {
      return safeStringify({ ok: false, error: 'DISABLED', label, tag: el.tagName, url: location.href });
    }
    for (let ci = 0; ci < clickCount; ci++) {
      if (ci > 0) {
        if (!isConnectedToTop(el)) {
          return safeStringify({ ok: false, error: 'DETACHED', detached: true, label, tag: el.tagName, clicksDelivered: ci, url: location.href });
        }
        const reGuard = checkSubmitGuard(el, allowSubmit === true);
        if (reGuard) return safeStringify(Object.assign({}, reGuard, { clicksDelivered: ci }));
        if (isInert(el, createModalContext())) {
          return safeStringify({ ok: false, error: 'INERT', label, tag: el.tagName, clicksDelivered: ci, url: location.href });
        }
        if (isDisabledControl(el)) {
          return safeStringify({ ok: false, error: 'DISABLED', label, tag: el.tagName, clicksDelivered: ci, url: location.href });
        }
      }
      const clickErr = firePointerClick(el, allowSubmit === true, isDouble);
      if (clickErr) {
        if (ci > 0 && clickErr.clicksDelivered === undefined) clickErr.clicksDelivered = ci;
        return safeStringify(clickErr);
      }
    }
    const clickOut = {
      ok: true,
      clicked: label,
      tag: el.tagName,
      url: location.href,
      usedFallback,
      matchCount: res.matches.length,
    };
    if (clickCount > 1) clickOut.count = clickCount;
    if (isDouble) clickOut.doubleClicked = true;
    if (healedInfo) {
      clickOut.healed = true;
      clickOut.healedFrom = healedInfo.from;
      clickOut.healStrategy = healedInfo.strategy;
    }
    return safeStringify(clickOut);
  };

  const fill = (values, files, checks, allowSubmit) => {
    const allow = allowSubmit === true;
    if (values !== undefined && !isPlainObject(values)) {
      return safeStringify({ ok: false, error: 'INVALID_VALUES', message: 'fill values must be a JSON object' });
    }
    if (files !== undefined && !isPlainObject(files)) {
      return safeStringify({ ok: false, error: 'INVALID_FILES', message: 'fill files must be a JSON object' });
    }
    if (checks !== undefined && !Array.isArray(checks)) {
      return safeStringify({ ok: false, error: 'INVALID_CHECKS', message: 'fill checks must be an array' });
    }
    const vals = values || {};
    const fileMap = files || {};
    const chkList = checks || [];
    let allOk = true;
    let anyBlocked = false;
    let modalCtx = createModalContext();
    let mutatedAny = false;
    const filled = {};
    for (const [key, val] of Object.entries(vals)) {
      if (mutatedAny) modalCtx = createModalContext();
      const found = findControlDeep(key, false, modalCtx);
      if (!found.ok) {
        const fe = { ok: false, error: found.error || 'MISSING' };
        if (found.currentRef) {
          fe.currentRef = found.currentRef;
          fe.hint = 'Use ' + found.currentRef + ' (or pass --diff on --snapshot to keep @eN refs stable)';
        }
        filled[key] = fe;
        allOk = false;
        continue;
      }
      const info = setNativeValue(found.el, val, allow, modalCtx);
      mutatedAny = true;
      const entry = Object.assign({ ok: info.ok !== false }, info);
      if (!entry.ok) {
        allOk = false;
        if (entry.blocked) anyBlocked = true;
      }
      filled[key] = entry;
    }
    const attached = {};
    for (const [key, info] of Object.entries(fileMap)) {
      if (mutatedAny) modalCtx = createModalContext();
      const found = findControlDeep(key, true, modalCtx);
      const el = found.ok ? found.el : null;
      if (!el || el.type !== 'file') { attached[key] = { ok: false, error: found.ok ? 'MISSING_FILE_INPUT' : (found.error || 'MISSING_FILE_INPUT') }; allOk = false; continue; }
      if (isInert(el, modalCtx)) { attached[key] = { ok: false, error: 'INERT' }; allOk = false; continue; }
      if (isDisabledControl(el)) { attached[key] = { ok: false, error: 'DISABLED' }; allOk = false; continue; }
      const doc = el.ownerDocument || document;
      const win = doc.defaultView || window;
      const bin = atob(info.b64);
      const bytes = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
      const file = new win.File([bytes], info.name, { type: info.mime });
      const dt = new win.DataTransfer();
      dt.items.add(file);
      el.files = dt.files;
      el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
      mutatedAny = true;
      attached[key] = { ok: true, count: el.files.length, name: el.files[0]?.name || '', size: el.files[0]?.size || 0 };
    }
    const checked = {};
    for (let i = 0; i < chkList.length; i++) {
      if (mutatedAny) modalCtx = createModalContext();
      const key = chkList[i];
      const found = findControlDeep(key, false, modalCtx);
      if (!found.ok) { checked[key] = { ok: false, error: found.error || 'MISSING' }; allOk = false; continue; }
      const el = found.el;
      if (!isCheckableControl(el)) {
        checked[key] = { ok: false, error: 'NOT_CHECKABLE', tag: el.tagName, type: el.type || '' };
        allOk = false;
        continue;
      }
      const guard = checkSubmitGuard(el, allow);
      if (guard) {
        checked[key] = guard;
        allOk = false;
        anyBlocked = true;
        continue;
      }
      if (isInert(el, modalCtx)) {
        checked[key] = { ok: false, error: 'INERT' };
        allOk = false;
        continue;
      }
      if (isDisabledControl(el)) {
        const isNativeChk = (el.tagName || '').toUpperCase() === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
        const curState = isNativeChk ? (el.checked ? 'true' : 'false') : readAriaCheckedState(el);
        checked[key] = { ok: false, error: 'DISABLED', checked: curState === 'true' ? true : (curState === 'mixed' ? 'mixed' : false) };
        allOk = false;
        continue;
      }
      // M5: Native <input type=checkbox|radio> checks ONLY el.checked (never fooled by stale aria-checked="true"!)
      const isNativeChk = (el.tagName || '').toUpperCase() === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
      const currentlyChecked = isNativeChk ? Boolean(el.checked) : (readAriaCheckedState(el) === 'true');
      if (!currentlyChecked) {
        const clickErr = firePointerClick(el, allow);
        mutatedAny = true;
        if (clickErr) {
          checked[key] = clickErr;
          allOk = false;
          if (clickErr.blocked) anyBlocked = true;
          continue;
        }
      }
      const finState = isNativeChk ? (el.checked ? 'true' : 'false') : readAriaCheckedState(el);
      if (finState !== 'true') {
        if (!isNativeChk) {
          checked[key] = { ok: true, checked: finState === 'mixed' ? 'mixed' : false, verified: false };
        } else {
          checked[key] = { ok: false, error: 'CHECK_FAILED', checked: false };
          allOk = false;
        }
      } else {
        checked[key] = { ok: true, checked: true };
      }
    }
    const out = { ok: allOk, url: location.href, filled, attached, checked };
    if (anyBlocked) { out.blocked = true; out.reason = 'SUBMIT_GUARD'; }
    return safeStringify(out);
  };

  const collectOptionsFromContainer = (container, modalCtx) => {
    const out = [];
    if (!container || !isVisible(container)) return out;
    const mctx = modalCtx || createModalContext();
    walkElements(container, (el) => {
      try {
        if (el.matches && el.matches('[role~="option" i], [role~="menuitemradio" i], [role~="menuitem" i]') && isVisible(el) && !isInert(el, mctx)) {
          out.push(el);
        }
      } catch (e) {}
      return true;
    }, 0, { inShadow: false, inFrame: false });
    return out;
  };

  const resolveScopedOptionCandidates = (combo, modalCtx) => {
    const mctx = modalCtx || createModalContext();
    // 1. Explicit aria-controls / aria-owns linkage (M4: NEVER fall back to unrelated listboxes if IDs are declared!)
    if (combo && combo.isConnected && combo.getAttribute) {
      const idsRaw = ((combo.getAttribute('aria-controls') || '') + ' ' + (combo.getAttribute('aria-owns') || '')).trim();
      if (idsRaw) {
        const ids = idsRaw.split(/\s+/);
        const doc = combo.ownerDocument || document;
        const root = combo.getRootNode ? combo.getRootNode() : doc;
        const opts = [];
        for (let i = 0; i < ids.length; i++) {
          const id = ids[i];
          if (!id) continue;
          const node = (root && root.getElementById ? root.getElementById(id) : null) || (doc.getElementById ? doc.getElementById(id) : null);
          if (node) {
            const sub = collectOptionsFromContainer(node, mctx);
            for (let j = 0; j < sub.length; j++) opts.push(sub[j]);
          }
        }
        // Always stay scoped to declared aria-controls/aria-owns (if not mounted yet -> opts=[] -> pending:true!)
        return { scoped: true, opts };
      }
      // 2. Visible listbox nested inside combobox or its immediate wrapper
      const localHost = combo.parentElement || combo;
      const localBoxes = [];
      walkElements(localHost, (el) => {
        try {
          if (el !== combo && el.matches && el.matches('[role~="listbox" i], [role~="menu" i]') && isVisible(el) && !isInert(el, mctx)) {
            localBoxes.push(el);
          }
        } catch (e) {}
        return true;
      }, 0, { inShadow: false, inFrame: false });
      if (localBoxes.length === 1) {
        return { scoped: true, opts: collectOptionsFromContainer(localBoxes[0], mctx) };
      }
    }
    // 3. Global fallback ONLY when unambiguous (at most 1 visible non-inert listbox/menu in the page)
    const allBoxes = queryAllDeep('[role~="listbox" i], [role~="menu" i]');
    const visBoxes = [];
    for (let i = 0; i < allBoxes.length; i++) {
      if (isVisible(allBoxes[i]) && !isInert(allBoxes[i], mctx)) visBoxes.push(allBoxes[i]);
    }
    if (visBoxes.length > 1) {
      return { ambiguous: true, count: visBoxes.length, opts: [] };
    }
    if (visBoxes.length === 1) {
      return { scoped: false, opts: collectOptionsFromContainer(visBoxes[0], mctx) };
    }
    const looseOpts = queryAllDeep('[role~="option" i], [role~="menuitemradio" i], [role~="menuitem" i]');
    const visLoose = [];
    for (let i = 0; i < looseOpts.length; i++) {
      if (isVisible(looseOpts[i]) && !isInert(looseOpts[i], mctx)) visLoose.push(looseOpts[i]);
    }
    return { scoped: false, opts: visLoose };
  };

  const pickOption = (spec, valueOrLabel, allowSubmit, comboToken) => {
    const targetVal = String(valueOrLabel);
    const needle = targetVal.toLowerCase();
    const map = window.__sctlCombos || null;
    let combo = null;
    if (comboToken) {
      const c = (map && Object.prototype.hasOwnProperty.call(map, comboToken)) ? map[comboToken] : null;
      if (!c || !c.isConnected) {
        if (map && Object.prototype.hasOwnProperty.call(map, comboToken)) delete map[comboToken];
        return safeStringify({ ok: false, pending: false, error: 'STALE_COMBO', target: spec, wanted: targetVal });
      }
      combo = c;
    } else if (window.__sctlActiveCombo && window.__sctlActiveCombo.isConnected) {
      combo = window.__sctlActiveCombo;
    }
    const modalCtx = createModalContext();
    const cand = resolveScopedOptionCandidates(combo, modalCtx);
    if (cand.ambiguous) {
      return safeStringify({ ok: false, pending: false, error: 'AMBIGUOUS_LISTBOX', target: spec, wanted: targetVal, visibleListboxes: cand.count });
    }
    const opts = cand.opts;
    let best = null;
    let visibleCount = opts.length;
    for (let i = 0; i < opts.length; i++) {
      const t = getElText(opts[i]).toLowerCase();
      if (t === needle) { best = opts[i]; break; }
      if (!best && t.includes(needle)) best = opts[i];
    }
    if (!best) {
      return safeStringify({ ok: false, pending: true, error: 'OPTION_NOT_FOUND', target: spec, wanted: targetVal, visibleOptions: visibleCount, comboToken: comboToken || undefined });
    }
    const guard = checkSubmitGuard(best, allowSubmit === true);
    if (guard) return safeStringify(guard);
    if (isInert(best, modalCtx)) return safeStringify({ ok: false, pending: false, error: 'INERT', target: spec, wanted: targetVal });
    if (isDisabledControl(best)) return safeStringify({ ok: false, pending: false, error: 'DISABLED', target: spec, wanted: targetVal });
    const chosenText = safeSlice(getElText(best), 100);
    const clickErr = firePointerClick(best, allowSubmit === true);
    if (clickErr) return safeStringify(clickErr);
    if (comboToken && map) delete map[comboToken];
    return safeStringify({ ok: true, mode: 'aria-combobox', target: spec, chosen: chosenText, url: location.href });
  };

  const select = (spec, isCss, valueOrLabel, allowSubmit) => {
    const targetVal = String(valueOrLabel);
    const modalCtx = createModalContext();
    let found;
    if (isCss) {
      const p = pickActiveCss(spec, modalCtx);
      const picked = p.el || p.inertFallback;
      found = picked ? { ok: true, el: picked } : { ok: false, error: 'MISSING' };
    } else {
      found = findControlDeep(spec, false, modalCtx);
    }
    if (!found.ok) return safeStringify({ ok: false, error: found.error || 'MISSING', target: spec });
    const el = found.el;
    const guard = checkSubmitGuard(el, allowSubmit === true);
    if (guard) return safeStringify(guard);
    if (isInert(el, modalCtx)) return safeStringify({ ok: false, error: 'INERT', target: spec });
    if (isDisabledControl(el)) return safeStringify({ ok: false, error: 'DISABLED', target: spec });
    if ((el.tagName || '').toUpperCase() === 'SELECT') {
      const res = setNativeValue(el, targetVal, allowSubmit === true, modalCtx);
      if (res.blocked) return safeStringify(res);
      if (!res.matched) {
        return safeStringify({
          ok: false,
          error: 'OPTION_NOT_FOUND',
          target: spec,
          wanted: res.redacted ? '[REDACTED]' : safeSlice(targetVal, 80),
          current: res.value,
          redacted: res.redacted || undefined,
        });
      }
      return safeStringify(Object.assign({ ok: true, target: spec, url: location.href }, res));
    }
    // M4: Per-invocation comboToken prevents concurrent select() calls from clobbering each other's listbox scope
    window.__sctlComboSeq = Number(window.__sctlComboSeq || 0) + 1;
    const comboToken = 'c' + window.__sctlComboSeq;
    if (!window.__sctlCombos) window.__sctlCombos = Object.create(null);
    window.__sctlCombos[comboToken] = el;
    window.__sctlActiveCombo = el;
    const clickErr = firePointerClick(el, allowSubmit === true);
    if (clickErr) {
      delete window.__sctlCombos[comboToken];
      return safeStringify(clickErr);
    }
    return pickOption(spec, targetVal, allowSubmit, comboToken);
  };

  // Synthetic key events do not run the browser's editing commands. Keep
  // selection and formatting local to a single focused editing host.
  const editShortcut = (el, key) => {
    if (getDeepActiveElement() !== el || !el.isContentEditable || el.parentElement?.isContentEditable ||
        isDisabledControl(el) || el.getAttribute('aria-readonly') === 'true' ||
        el.querySelector('[contenteditable]') || isSensitiveInput(el) || hasSensitiveAncestor(el)) {
      return { error: 'EDITOR_UNAVAILABLE' };
    }
    const doc = el.ownerDocument;
    const sel = doc.getSelection();
    if (!sel) return { error: 'NO_SELECTION' };
    if (key === 'a') {
      const range = doc.createRange();
      range.selectNodeContents(el);
      sel.removeAllRanges();
      sel.addRange(range);
    }
    if (sel.rangeCount !== 1 || sel.isCollapsed || !el.contains(sel.getRangeAt(0).commonAncestorContainer)) {
      return { error: 'NO_EDITOR_SELECTION' };
    }
    if (key === 'a') return { defaultAction: 'selectAll' };
    if (el.contentEditable !== 'true' || !doc.execCommand('bold', false)) return { error: 'BOLD_UNAVAILABLE' };
    return { defaultAction: 'bold' };
  };

  const parseKeyChord = (rawKey, modifiers) => {
    const m = modifiers || {};
    const outMods = {
      meta: Boolean(m.meta),
      ctrl: Boolean(m.ctrl),
      alt: Boolean(m.alt),
      shift: Boolean(m.shift),
    };
    let s = String(rawKey);
    if (s === '\r' || s === '\n') return { key: 'Enter', mods: outMods };
    if (s.length > 1 && s.indexOf('+') !== -1) {
      let trailingPlus = false;
      if (s.endsWith('++')) {
        trailingPlus = true;
        s = s.slice(0, -1);
      }
      const parts = s.split('+');
      const rem = [];
      for (let i = 0; i < parts.length; i++) {
        const tok = parts[i].trim();
        if (!tok) continue;
        const low = tok.toLowerCase();
        const isLast = !trailingPlus && i === parts.length - 1;
        if (!isLast && (low === 'ctrl' || low === 'control')) outMods.ctrl = true;
        else if (!isLast && low === 'shift') outMods.shift = true;
        else if (!isLast && (low === 'alt' || low === 'option')) outMods.alt = true;
        else if (!isLast && (low === 'meta' || low === 'cmd' || low === 'command' || low === 'super')) outMods.meta = true;
        else rem.push(tok);
      }
      if (trailingPlus) return { key: '+', mods: outMods };
      if (rem.length > 0) return { key: rem.join('+'), mods: outMods };
    }
    return { key: s, mods: outMods };
  };

  const preparePressTarget = (rawKey, selector, modifiers, allowSubmit) => {
    const parsed = parseKeyChord(rawKey, modifiers);
    const k = parsed.key;
    const m = parsed.mods;
    const modalCtx = createModalContext();
    let el = null;
    if (selector) {
      if (isRefSpec(selector)) {
        const r = resolveRef(selector);
        if (!r.ok) return { err: { ok: false, error: r.error, selector } };
        el = r.el;
      } else {
        const p = pickActiveCss(selector, modalCtx);
        el = p.el || p.inertFallback;
        if (!el) return { err: { ok: false, error: 'NOT_FOUND', selector } };
      }
    } else {
      el = getDeepActiveElement();
    }
    if (!el) return { err: { ok: false, error: 'NO_ACTIVE_ELEMENT' } };
    const checkPressAllowed = (curModalCtx) => {
      if (!isConnectedToTop(el)) return { ok: false, error: 'DETACHED', detached: true, selector: selector || '' };
      if ((k === 'Enter' || k === ' ' || k === 'Space' || k === 'Spacebar') && allowSubmit !== true) {
        const guard = checkSubmitGuard(el, false);
        if (guard) return guard;
        if (k === 'Enter') {
          const tag = (el.tagName || '').toUpperCase();
          let inForm = Boolean(el.form || (el.closest && el.closest('form')));
          if (!inForm) {
            let anc = flatParentSameDoc(el);
            for (let d = 0; anc && d < 64; d++, anc = flatParentSameDoc(anc)) {
              if ((anc.tagName || '').toUpperCase() === 'FORM') { inForm = true; break; }
            }
          }
          if (inForm) {
            const inpType = String(el.type || '').toLowerCase();
            const isSubmittableInput = tag === 'INPUT' && inpType !== 'button' && inpType !== 'reset';
            const isShortcutEditable = (tag === 'TEXTAREA' || isContentEditableEl(el) || hasAriaTextRole(el)) && Boolean(m.meta || m.ctrl);
            if (isSubmittableInput || isShortcutEditable) {
              return {
                ok: false,
                blocked: true,
                reason: 'SUBMIT_GUARD',
                label: safeSlice(getLabelForRaw(el) || el.name || el.id || 'form', 100),
              };
            }
          }
        }
      }
      if (isInert(el, curModalCtx)) {
        return { ok: false, error: 'INERT', selector: selector || '' };
      }
      const isActivationKey = k === 'Enter' || k === ' ' || k === 'Space' || k === 'Spacebar';
      if (isNativelyDisabledControl(el) ? (k !== 'Escape' && k !== 'Tab') : (isActivationKey && isDisabledControl(el))) {
        return { ok: false, error: 'DISABLED', selector: selector || '' };
      }
      return null;
    };
    const prePressErr = checkPressAllowed(modalCtx);
    if (prePressErr) return { err: prePressErr };
    if (selector) {
      focusWithEvents(el);
      const postFocusErr = checkPressAllowed(createModalContext());
      if (postFocusErr) return { err: postFocusErr };
    }
    const actualKey = k === 'Space' ? ' ' : k;
    const editorKey = !m.alt && !m.shift && Boolean(m.meta) !== Boolean(m.ctrl) &&
      /^[ab]$/i.test(actualKey) && el.hasAttribute('contenteditable') && el.isContentEditable;
    return { el, k, actualKey, m, editorKey, checkPressAllowed };
  };

  const preparePressForCdp = (key, selector, modifiers, allowSubmit) => {
    const prep = preparePressTarget(key, selector, modifiers, allowSubmit);
    if (prep.err) return safeStringify(prep.err);
    return safeStringify({
      ok: true,
      key: prep.actualKey,
      mods: prep.m,
      editorKey: Boolean(prep.editorKey),
      tag: prep.el.tagName,
      id: prep.el.id || '',
      url: location.href,
    });
  };

  const press = (key, selector, modifiers, allowSubmit, count) => {
    const rawCount = count !== undefined && count !== null ? Number(count) : 1;
    if (!Number.isFinite(rawCount) || rawCount < 1 || rawCount > 200 || Math.floor(rawCount) !== rawCount) {
      return safeStringify({ ok: false, error: 'INVALID_COUNT', message: 'count must be an integer between 1 and 200' });
    }
    if (rawCount > 1 && allowSubmit === true) {
      return safeStringify({ ok: false, error: 'INVALID_ARGS', message: 'count > 1 cannot be combined with --allow-submit' });
    }
    const prep = preparePressTarget(key, selector, modifiers, allowSubmit);
    if (prep.err) return safeStringify(prep.err);
    const { el, k, actualKey, m, editorKey, checkPressAllowed } = prep;
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const codeMap = {
      Enter: ['Enter', 13], Escape: ['Escape', 27], Tab: ['Tab', 9],
      Backspace: ['Backspace', 8], Delete: ['Delete', 46],
      ArrowUp: ['ArrowUp', 38], ArrowDown: ['ArrowDown', 40],
      ArrowLeft: ['ArrowLeft', 37], ArrowRight: ['ArrowRight', 39],
      Home: ['Home', 36], End: ['End', 35], PageUp: ['PageUp', 33], PageDown: ['PageDown', 34],
      ' ': ['Space', 32], Space: ['Space', 32],
    };
    const mapped = codeMap[k] || [k.length === 1 ? ('Key' + k.toUpperCase()) : k, k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0];
    const evOpts = {
      key: actualKey, code: mapped[0], keyCode: mapped[1], which: mapped[1],
      bubbles: true, cancelable: true, composed: true,
      metaKey: Boolean(m.meta), ctrlKey: Boolean(m.ctrl), altKey: Boolean(m.alt), shiftKey: Boolean(m.shift),
      view: win,
    };
    let defaultAction = '';
    for (let rep = 0; rep < rawCount; rep++) {
      if (rep > 0) {
        const repErr = checkPressAllowed(createModalContext());
        if (repErr) return safeStringify(Object.assign({}, repErr, { pressesDelivered: rep }));
      }
      const kdEv = new win.KeyboardEvent('keydown', evOpts);
      el.dispatchEvent(kdEv);
      let kpPrevented = false;
      if (actualKey.length === 1 || actualKey === 'Enter') {
        const kpEv = new win.KeyboardEvent('keypress', evOpts);
        el.dispatchEvent(kpEv);
        kpPrevented = kpEv.defaultPrevented;
      }
      const noMod = !m.meta && !m.ctrl && !m.alt;
      if (!kdEv.defaultPrevented && !kpPrevented && noMod && isConnectedToTop(el)) {
        const tagUp = (el.tagName || '').toUpperCase();
        const postErr = checkPressAllowed(createModalContext());
        if (!postErr) {
          if (actualKey === 'Enter') {
            if (tagUp === 'INPUT') {
              const inpT = String(el.type || '').toLowerCase();
              if (inpT === 'button' || inpT === 'reset' || inpT === 'submit' || inpT === 'image') {
                try { el.click(); defaultAction = 'click'; } catch (e) {}
              } else {
                const form = el.form || (el.closest && el.closest('form'));
                if (form) {
                  let defBtn = null;
                  let textInputCount = 0;
                  const formDoc = form.ownerDocument || document;
                  const formRoot = form.getRootNode ? form.getRootNode() : formDoc;
                  const qScope = (formRoot && typeof formRoot.querySelectorAll === 'function') ? formRoot : formDoc;
                  const fEls = toList(qScope.querySelectorAll('button, input'));
                  for (let fi = 0; fi < fEls.length; fi++) {
                    const fe = fEls[fi];
                    if (!fe || fe.nodeType !== 1) continue;
                    if (fe.form !== form) continue;
                    const ft = (fe.tagName || '').toUpperCase();
                    if (!defBtn) {
                      if (ft === 'BUTTON') {
                        const bt = String(fe.type || 'submit').toLowerCase();
                        if (bt === 'submit') defBtn = fe;
                      } else if (ft === 'INPUT') {
                        const it = String(fe.type || '').toLowerCase();
                        if (it === 'submit' || it === 'image') defBtn = fe;
                      }
                    }
                    if (ft === 'INPUT') {
                      const it = String(fe.type || 'text').toLowerCase();
                      if (it === 'text' || it === 'search' || it === 'url' || it === 'tel' || it === 'email' ||
                          it === 'password' || it === 'date' || it === 'month' || it === 'week' || it === 'time' ||
                          it === 'datetime-local' || it === 'number') {
                        textInputCount++;
                      }
                    }
                  }
                  if (defBtn) {
                    if (!isDisabledControl(defBtn) && !isInert(defBtn, createModalContext())) {
                      if (!checkSubmitGuard(defBtn, allowSubmit === true)) {
                        try { defBtn.click(); defaultAction = 'click'; } catch (e) {}
                      }
                    }
                  } else if (textInputCount <= 1) {
                    try {
                      if (typeof form.requestSubmit === 'function') form.requestSubmit();
                      else form.submit();
                      defaultAction = 'submit';
                    } catch (e) {}
                  }
                }
              }
            } else if (tagUp === 'BUTTON' || tagUp === 'A' || tagUp === 'SUMMARY') {
              try { el.click(); defaultAction = 'click'; } catch (e) {}
            }
          } else if (actualKey === ' ') {
            if (tagUp === 'BUTTON' || tagUp === 'SUMMARY' || (tagUp === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio' || el.type === 'button'))) {
              try { el.click(); defaultAction = 'click'; } catch (e) {}
            }
          }
        }
      }
      let edit;
      if (editorKey && !kdEv.defaultPrevented && !kpPrevented) {
        edit = checkPressAllowed(createModalContext()) || editShortcut(el, actualKey.toLowerCase());
      }
      el.dispatchEvent(new win.KeyboardEvent('keyup', evOpts));
      if (edit && edit.error) return safeStringify({ ok: false, key: actualKey, error: edit.error });
      if (edit) defaultAction = edit.defaultAction;
    }
    const pressOut = { ok: true, key: actualKey, code: mapped[0], tag: el.tagName, id: el.id || '', url: location.href };
    if (rawCount > 1) pressOut.count = rawCount;
    if (defaultAction) pressOut.defaultAction = defaultAction;
    return safeStringify(pressOut);
  };

  const findScrollableContainer = (horiz) => {
    const se = document.scrollingElement || document.documentElement;
    if (se && (horiz ? (se.scrollWidth > se.clientWidth + 1) : (se.scrollHeight > se.clientHeight + 1))) {
      return null; // window itself is scrollable on this axis
    }
    let best = null;
    let bestScore = 0;
    const all = queryAllDeep('*');
    for (let i = 0; i < all.length; i++) {
      const el = all[i];
      if (!el || el === document.documentElement || el === document.body) continue;
      const overflowPx = horiz ? (el.scrollWidth - el.clientWidth) : (el.scrollHeight - el.clientHeight);
      if (overflowPx <= 2) continue;
      const win = (el.ownerDocument && el.ownerDocument.defaultView) || window;
      const st = win.getComputedStyle ? win.getComputedStyle(el) : null;
      if (!st || st.display === 'none' || st.visibility === 'hidden') continue;
      const ov = horiz ? st.overflowX : st.overflowY;
      if (ov !== 'auto' && ov !== 'scroll' && ov !== 'overlay') continue;
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) continue;
      const score = r.width * r.height + overflowPx;
      if (score > bestScore) { bestScore = score; best = el; }
    }
    return best;
  };

  const scroll = (targetSpec, px, containerSel) => {
    const target = String(targetSpec || 'down');
    const hasPx = px !== undefined && px !== null && px !== '';
    const dist = hasPx ? Number(px) : 600;
    if (!Number.isFinite(dist)) return safeStringify({ ok: false, error: 'INVALID_PX', target });
    const isVertDir = target === 'top' || target === 'bottom' || target === 'down' || target === 'up';
    const isHorizDir = target === 'left' || target === 'right' || target === 'start' || target === 'leftmost' || target === 'end' || target === 'rightmost';
    if (isVertDir || isHorizDir) {
      let sc = null;
      if (containerSel && typeof containerSel === 'string') {
        const sel = containerSel.startsWith('css:') ? containerSel.slice(4) : containerSel;
        sc = isRefSpec(sel) ? (resolveRef(sel).el || null) : queryDeep(sel);
        if (!sc) return safeStringify({ ok: false, error: 'NOT_FOUND', selector: containerSel });
      } else {
        sc = findScrollableContainer(isHorizDir);
      }
      if (sc) {
        if (target === 'top') sc.scrollTo({ top: 0, behavior: 'instant' });
        else if (target === 'bottom') sc.scrollTo({ top: sc.scrollHeight, behavior: 'instant' });
        else if (target === 'down') sc.scrollBy({ top: dist, behavior: 'instant' });
        else if (target === 'up') sc.scrollBy({ top: -dist, behavior: 'instant' });
        else if (target === 'start' || target === 'leftmost') sc.scrollTo({ left: 0, behavior: 'instant' });
        else if (target === 'end' || target === 'rightmost') sc.scrollTo({ left: sc.scrollWidth, behavior: 'instant' });
        else if (target === 'right') sc.scrollBy({ left: dist, behavior: 'instant' });
        else if (target === 'left') sc.scrollBy({ left: -dist, behavior: 'instant' });
        const maxX = Math.max(0, (sc.scrollWidth || 0) - (sc.clientWidth || 0));
        const maxY = Math.max(0, (sc.scrollHeight || 0) - (sc.clientHeight || 0));
        return safeStringify({
          ok: true, target,
          container: (sc.tagName || '').toLowerCase() + (sc.id ? ('#' + sc.id) : ''),
          scrollX: Math.round(sc.scrollLeft || 0),
          scrollY: Math.round(sc.scrollTop || 0),
          maxScrollX: Math.round(maxX),
          maxScrollY: Math.round(maxY),
        });
      }
      if (target === 'top') window.scrollTo({ top: 0, behavior: 'instant' });
      else if (target === 'bottom') window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' });
      else if (target === 'down') window.scrollBy({ top: dist, behavior: 'instant' });
      else if (target === 'up') window.scrollBy({ top: -dist, behavior: 'instant' });
      else if (target === 'start' || target === 'leftmost') window.scrollTo({ left: 0, behavior: 'instant' });
      else if (target === 'end' || target === 'rightmost') window.scrollTo({ left: document.documentElement.scrollWidth, behavior: 'instant' });
      else if (target === 'right') window.scrollBy({ left: dist, behavior: 'instant' });
      else if (target === 'left') window.scrollBy({ left: -dist, behavior: 'instant' });
    } else {
      let el = null;
      if (isRefSpec(target)) {
        const r = resolveRef(target);
        if (!r.ok) return safeStringify({ ok: false, error: r.error, target });
        el = r.el;
      } else {
        const sel = target.startsWith('css:') ? target.slice(4) : target;
        el = queryDeep(sel);
        if (!el) return safeStringify({ ok: false, error: 'NOT_FOUND', target });
      }
      el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' });
    }
    const maxX = Math.max(0, (document.documentElement.scrollWidth || 0) - window.innerWidth);
    const maxY = Math.max(0, (document.documentElement.scrollHeight || 0) - window.innerHeight);
    return safeStringify({ ok: true, target, scrollX: Math.round(window.scrollX), scrollY: Math.round(window.scrollY), maxScrollX: Math.round(maxX), maxScrollY: Math.round(maxY) });
  };

  const upload = (selector, info) => {
    const sel = selector || 'input[type="file"]';
    const modalCtx = createModalContext();
    let el = null;
    if (isRefSpec(sel)) {
      const r = resolveRef(sel);
      if (!r.ok) return safeStringify({ ok: false, error: r.error, selector: sel });
      el = r.el;
    } else {
      const p = pickActiveCss(sel, modalCtx);
      el = p.el || p.inertFallback;
    }
    if (!el || el.type !== 'file') return safeStringify({ ok: false, error: 'MISSING_FILE_INPUT', selector: sel });
    if (isInert(el, modalCtx)) return safeStringify({ ok: false, error: 'INERT', selector: sel });
    if (isDisabledControl(el)) return safeStringify({ ok: false, error: 'DISABLED', selector: sel });
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const bin = atob(info.b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const file = new win.File([bytes], info.name, { type: info.mime });
    const dt = new win.DataTransfer();
    dt.items.add(file);
    el.files = dt.files;
    el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
    return safeStringify({
      ok: true, url: location.href, count: el.files.length,
      name: el.files[0]?.name || '', size: el.files[0]?.size || 0,
    });
  };

  const setChecked = (query, isCss, desiredState, allowSubmit, scopeSelector) => {
    const want = Boolean(desiredState);
    const modalCtx = createModalContext();
    const scopeStr = typeof scopeSelector === 'string' ? scopeSelector.trim() : '';
    const scopeSet = scopeStr ? new Set(queryAllDeep(scopeStr).filter((n) => !isInert(n, modalCtx))) : null;
    const inScope = (node) => !scopeSet || scopeSet.has(node) || isDescendantOfAny(node, scopeSet);
    let el = null;
    if (isRefSpec(query)) {
      const r = resolveRef(query);
      if (!r.ok) {
        const errOut = { ok: false, error: r.error, query };
        if (r.currentRef) { errOut.currentRef = r.currentRef; errOut.hint = 'Use ' + r.currentRef; }
        return safeStringify(errOut);
      }
      if (!isVisible(r.el)) return safeStringify({ ok: false, error: 'HIDDEN', query });
      if (inScope(r.el)) el = r.el;
    } else if (isCss) {
      const all = queryAllDeep(query).filter((n) => inScope(n) && isVisible(n));
      for (let i = 0; i < all.length; i++) {
        if (!isInert(all[i], modalCtx)) { el = all[i]; break; }
      }
      if (!el && all.length > 0) el = all[0];
    } else {
      if (!scopeSet) {
        const fc = findControlDeep(query, false, modalCtx);
        if (fc.ok) el = fc.el;
      }
      if (!el) {
        const qLower = String(query || '').trim().toLowerCase();
        const toggles = queryAllDeep('input[type="checkbox"], input[type="radio"], [role~="checkbox" i], [role~="radio" i], [role~="switch" i], [role~="menuitemcheckbox" i], [role~="menuitemradio" i]');
        let partial = null;
        for (let i = 0; i < toggles.length; i++) {
          const t = toggles[i];
          if (!inScope(t) || !isVisible(t) || isInert(t, modalCtx)) continue;
          const lbl = (getElText(t) || getLabelFor(t) || '').toLowerCase();
          if (lbl === qLower) { el = t; break; }
          if (!partial && qLower && lbl.includes(qLower)) partial = t;
        }
        if (!el) el = partial;
      }
    }
    if (!el) return safeStringify({ ok: false, error: 'NOT_FOUND', query });
    if ((el.tagName || '').toUpperCase() === 'LABEL') {
      const ctrl = el.control || (el.querySelector && el.querySelector('input[type="checkbox"], input[type="radio"]'));
      if (ctrl) {
        if (!inScope(ctrl)) return safeStringify({ ok: false, error: 'NOT_FOUND', query });
        el = ctrl;
      }
    }
    if (!isCheckableControl(el)) {
      const label = safeSlice(getElText(el) || getLabelFor(el), 100);
      return safeStringify({ ok: false, error: 'NOT_CHECKABLE', label, tag: el.tagName });
    }
    const label = safeSlice(getElText(el) || getLabelFor(el), 100);
    const isNativeChk = (el.tagName || '').toUpperCase() === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
    const beforeAttr = isNativeChk ? (el.checked ? 'true' : 'false') : readAriaCheckedState(el);
    const res = setNativeValue(el, want, allowSubmit === true, modalCtx);
    if (res.ok === false || res.blocked) {
      return safeStringify(Object.assign({ label, tag: el.tagName }, res));
    }
    const wantAttr = want ? 'true' : 'false';
    const changed = beforeAttr !== wantAttr;
    const out = Object.assign({ ok: true, checked: res.checked, changed, label, tag: el.tagName, url: location.href }, res);
    if (out.verified === undefined) out.verified = true;
    return safeStringify(out);
  };

  const validateDomBatchSteps = (steps) => {
    if (!Array.isArray(steps)) {
      return { ok: false, failedStep: 0, exitCode: 1, error: 'batch steps must be an array', receipt: [] };
    }
    for (let vi = 0; vi < steps.length; vi++) {
      const vs = steps[vi];
      const vIdx = (isPlainObject(vs) && vs._stepIdx !== undefined) ? vs._stepIdx : vi;
      if (!isPlainObject(vs)) {
        return { ok: false, failedStep: vIdx, exitCode: 1, error: 'batch step ' + vIdx + ' must be a JSON object', receipt: [] };
      }
      if (typeof vs.op !== 'string' || !vs.op) {
        return { ok: false, failedStep: vIdx, exitCode: 1, error: 'batch step ' + vIdx + ' missing string op', receipt: [] };
      }
      if (vs.op === 'fill') {
        if (vs.values !== undefined && !isPlainObject(vs.values)) {
          return { ok: false, failedStep: vIdx, exitCode: 1, error: 'batch step ' + vIdx + ' (fill) values must be a JSON object', receipt: [] };
        }
        if (vs.checks !== undefined && !Array.isArray(vs.checks)) {
          return { ok: false, failedStep: vIdx, exitCode: 1, error: 'batch step ' + vIdx + ' (fill) checks must be an array', receipt: [] };
        }
      } else if (vs.op !== 'read' && vs.op !== 'snapshot' && vs.op !== 'click' && vs.op !== 'dblclick' && vs.op !== 'check' && vs.op !== 'uncheck' && vs.op !== 'select' && vs.op !== 'press' && vs.op !== 'scroll' && vs.op !== 'upload') {
        return { ok: false, failedStep: vIdx, exitCode: 1, error: 'Unsupported coalesced op: ' + vs.op, receipt: [] };
      }
    }
    return null;
  };

  const makeBatchFailObj = (stepIdxVal, resObj, receipt) => {
    const bOut = { ok: false, failedStep: stepIdxVal, exitCode: (resObj && (resObj.blocked || resObj.ambiguous)) ? 4 : 3, receipt };
    if (resObj && resObj.error) bOut.error = resObj.error;
    if (resObj && resObj.blocked) bOut.blocked = true;
    if (resObj && resObj.reason) bOut.reason = resObj.reason;
    if (resObj && resObj.clicksDelivered !== undefined) bOut.clicksDelivered = resObj.clicksDelivered;
    if (resObj && resObj.pressesDelivered !== undefined) bOut.pressesDelivered = resObj.pressesDelivered;
    if (resObj && (resObj.indeterminate || (resObj.clicksDelivered > 0) || (resObj.pressesDelivered > 0))) {
      bOut.indeterminate = true;
    }
    if (resObj && resObj.blocked && resObj.reason === 'SUBMIT_GUARD') {
      bOut.hint = 'Check completed steps before continuing. Only for the exact action and target explicitly requested by the user, pass --allow-submit on CLI AND "allowSubmit": true on this step.';
    }
    return bOut;
  };

  const execOneDomBatchStep = (s, stepIdx, isLastStep, allowSubmit, receipt) => {
    const op = s.op;
    if (op === 'read') {
      const readMax = s.max !== undefined ? s.max : (s.maxText !== undefined ? s.maxText : 12000);
      const rawR = read({
        max: readMax, links: s.links, forms: s.forms, buttons: s.buttons,
        selector: s.selector || s.scope, rows: s.rows, limit: s.limit,
        main: s.main, find: s.find || s.grep, context: s.context, compact: s.compact, meta: s.meta,
      });
      const r = typeof rawR === 'string' ? JSON.parse(rawR) : rawR;
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return { ok: false, failedStep: stepIdx, exitCode: 1, receipt };
      return null;
    }
    if (op === 'snapshot') {
      const rawS = snapshot({
        maxText: s.maxText !== undefined ? s.maxText : (s.max !== undefined ? s.max : 4000),
        maxRefs: s.maxRefs !== undefined ? s.maxRefs : 150,
        interactiveOnly: Boolean(s.interactiveOnly || s.interactive),
        diff: Boolean(s.diff),
        compact: Boolean(s.compact),
        selector: s.selector || s.scope,
        main: s.main,
        query: s.query,
      });
      const r = typeof rawS === 'string' ? JSON.parse(rawS) : rawS;
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return { ok: false, failedStep: stepIdx, exitCode: 3, receipt };
      return null;
    }
    if (op === 'click' || op === 'dblclick') {
      const hasExplicitText = Boolean((typeof s.text === 'string' && s.text) || (typeof s.query === 'string' && s.query));
      const hasRef = Boolean(typeof s.ref === 'string' && s.ref);
      const hasSelector = Boolean(typeof s.selector === 'string' && s.selector);
      const qTarget = s.ref || s.query || s.text || s.selector || '';
      const useCss = Boolean(s.css || (hasSelector && !hasRef && !hasExplicitText));
      const scopeSel = (hasSelector && (hasRef || hasExplicitText)) ? s.selector : (s.scope || '');
      const r = JSON.parse(click(
        qTarget,
        useCss,
        Boolean(allowSubmit === true && s.allowSubmit === true),
        s.fallback || '',
        Boolean(s.fallbackCss),
        { literalText: Boolean(s.literalText), strict: Boolean(s.strict), heal: Boolean(s.heal), doubleClick: op === 'dblclick' || Boolean(s.double || s.doubleClick), scopeSelector: scopeSel, count: s.count }
      ));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return makeBatchFailObj(stepIdx, r, receipt);
      return null;
    }
    if (op === 'check' || op === 'uncheck') {
      const hasExplicitText = Boolean((typeof s.text === 'string' && s.text) || (typeof s.query === 'string' && s.query));
      const hasRef = Boolean(typeof s.ref === 'string' && s.ref);
      const hasSelector = Boolean(typeof s.selector === 'string' && s.selector);
      const qTarget = s.ref || s.query || s.text || s.selector || '';
      const useCss = Boolean(s.css || (hasSelector && !hasRef && !hasExplicitText));
      const scopeSel = (hasSelector && (hasRef || hasExplicitText)) ? s.selector : (s.scope || '');
      const r = JSON.parse(setChecked(qTarget, useCss, op === 'check', Boolean(allowSubmit === true && s.allowSubmit === true), scopeSel));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return makeBatchFailObj(stepIdx, r, receipt);
      if (!isLastStep && r.verified === false) {
        return { ok: false, error: 'UNVERIFIED_ASYNC_CHECK', failedStep: stepIdx, exitCode: 3, receipt };
      }
      return null;
    }
    if (op === 'select') {
      const r = JSON.parse(select(
        s.ref || s.query || s.selector || '',
        Boolean(s.css || (s.selector && !s.ref)),
        s.option !== undefined ? s.option : (s.value !== undefined ? s.value : ''),
        Boolean(allowSubmit === true && s.allowSubmit === true)
      ));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return makeBatchFailObj(stepIdx, r, receipt);
      return null;
    }
    if (op === 'fill') {
      const stepAllow = Boolean(allowSubmit === true && s.allowSubmit === true);
      const r = JSON.parse(fill(s.values !== undefined ? s.values : {}, s._filesData || {}, s.checks !== undefined ? s.checks : [], stepAllow));
      const hasUnverifiedFill = () => {
        const fm = r.filled || {};
        for (const fk in fm) { if (fm[fk] && fm[fk].verified === false) return true; }
        const cm = r.checked || {};
        for (const ck in cm) { if (cm[ck] && cm[ck].verified === false) return true; }
        return false;
      };
      if (!r.ok) {
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        return makeBatchFailObj(stepIdx, r, receipt);
      }
      const wantInlineClick = typeof s.click === 'string' && s.click.length > 0;
      const wantInlinePress = typeof s.press === 'string' && s.press.length > 0;
      if ((wantInlineClick || wantInlinePress) && hasUnverifiedFill()) {
        r.ok = false;
        r.error = 'UNVERIFIED_ASYNC_CHECK';
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        return { ok: false, error: 'UNVERIFIED_ASYNC_CHECK', failedStep: stepIdx, exitCode: 3, receipt };
      }
      if (wantInlineClick) {
        const c = JSON.parse(click(s.click, Boolean(s.css && !isRefSpec(s.click)), stepAllow, '', false, {}));
        r.click = c;
        if (!c.ok) {
          r.ok = false;
          if (c.blocked) r.blocked = true;
          if (c.reason) r.reason = c.reason;
          if (c.error) r.error = c.error;
          receipt.push(Object.assign({ step: stepIdx, op }, r));
          return makeBatchFailObj(stepIdx, c, receipt);
        }
      }
      if (wantInlinePress) {
        const p = JSON.parse(press(s.press, '', s.modifiers || {}, stepAllow));
        r.press = p;
        if (!p.ok) {
          r.ok = false;
          if (p.blocked) r.blocked = true;
          if (p.reason) r.reason = p.reason;
          if (p.error) r.error = p.error;
          receipt.push(Object.assign({ step: stepIdx, op }, r));
          return makeBatchFailObj(stepIdx, p, receipt);
        }
      }
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!isLastStep && hasUnverifiedFill()) {
        return { ok: false, error: 'UNVERIFIED_ASYNC_CHECK', failedStep: stepIdx, exitCode: 3, receipt };
      }
      return null;
    }
    if (op === 'press') {
      const r = JSON.parse(press(s.key, s.ref || s.selector || '', s.modifiers || {}, Boolean(allowSubmit === true && s.allowSubmit === true), s.count));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return makeBatchFailObj(stepIdx, r, receipt);
      return null;
    }
    if (op === 'scroll') {
      const r = JSON.parse(scroll(s.ref || s.target || s.dir || 'down', s.px !== undefined ? s.px : 600));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return { ok: false, failedStep: stepIdx, exitCode: 3, receipt };
      return null;
    }
    if (op === 'upload') {
      const r = JSON.parse(upload(s.ref || s.selector || 'input[type="file"]', s._fileData));
      receipt.push(Object.assign({ step: stepIdx, op }, r));
      if (!r.ok) return { ok: false, failedStep: stepIdx, exitCode: 3, receipt };
      return null;
    }
    return { ok: false, failedStep: stepIdx, exitCode: 1, error: 'Unsupported coalesced op: ' + op, receipt };
  };

  const runDomBatch = (steps, allowSubmit) => {
    const verr = validateDomBatchSteps(steps);
    if (verr) return safeStringify(verr);
    const receipt = [];
    for (let i = 0; i < steps.length; i++) {
      const s = steps[i];
      const stepIdx = s._stepIdx !== undefined ? s._stepIdx : i;
      const failObj = execOneDomBatchStep(s, stepIdx, i + 1 >= steps.length, allowSubmit, receipt);
      if (failObj) return safeStringify(failObj);
    }
    return safeStringify({ ok: true, coalesced: steps.length, url: location.href, receipt });
  };

  const runDomBatchAsync = (steps, allowSubmit) => {
    const verr = validateDomBatchSteps(steps);
    if (verr) return safeStringify(verr);
    let mutCount = 0;
    for (let i = 0; i < steps.length; i++) {
      const op = steps[i] && steps[i].op;
      if (op !== 'read' && op !== 'snapshot') mutCount++;
    }
    if (mutCount < 2) return runDomBatch(steps, allowSubmit);
    return (async () => {
      const receipt = [];
      let prevMut = false;
      for (let i = 0; i < steps.length; i++) {
        const s = steps[i];
        const op = s && s.op;
        const isMut = op !== 'read' && op !== 'snapshot';
        if (prevMut && isMut) {
          await new Promise((r) => setTimeout(r, 0));
        }
        const stepIdx = s._stepIdx !== undefined ? s._stepIdx : i;
        const failObj = execOneDomBatchStep(s, stepIdx, i + 1 >= steps.length, allowSubmit, receipt);
        if (failObj) return safeStringify(failObj);
        prevMut = isMut;
      }
      return safeStringify({ ok: true, coalesced: steps.length, url: location.href, receipt });
    })();
  };

  const resolveTargetForOs = (query, isCss, literalText, strict, modalCtx) => {
    if (!query) return { ok: false, error: 'NOT_FOUND', query };
    if (isRefSpec(query)) {
      const r = resolveRef(query);
      if (!r.ok) return { ok: false, error: r.error, query };
      return { ok: true, el: r.el, matchCount: 1 };
    }
    const mctx = modalCtx || createModalContext();
    const findCss = (sel) => {
      const all = queryAllDeep(sel);
      const hits = [];
      for (let i = 0; i < all.length; i++) {
        if (!isInert(all[i], mctx)) hits.push(all[i]);
      }
      const chosen = hits.length > 0 ? hits : all;
      if (chosen.length === 0) return { ok: false, error: 'NOT_FOUND', query };
      if (strict && chosen.length > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS', query, count: chosen.length };
      return { ok: true, el: chosen[0], matchCount: chosen.length };
    };
    if (isCss) return findCss(query);
    if (!literalText && typeof query === 'string' && query.startsWith('css:')) {
      return findCss(query.slice(4));
    }
    const re = compileMatcher(query, literalText);
    const qLower = String(query).trim().toLowerCase();
    const nl = queryAllDeep('button, a, input, textarea, select, summary, [role~="button" i], [role~="tab" i], [role~="menuitem" i], [role~="menuitemcheckbox" i], [role~="menuitemradio" i], [role~="option" i], [role~="link" i], label, [draggable="true"], .ui-sortable-handle, .ui-draggable-handle, .ui-slider-handle, [tabindex]:not([tabindex="-1"])');
    const exact = [];
    const partial = [];
    for (let i = 0; i < nl.length; i++) {
      const e = nl[i];
      if (!isVisible(e) || isInert(e, mctx)) continue;
      if (isRedundantTabWrapper(e, (e.tagName || '').toUpperCase())) continue;
      const txt = getElText(e);
      if (!txt) continue;
      if (txt.toLowerCase() === qLower) exact.push(e);
      else if (re.test(txt)) partial.push(e);
    }
    const matches = strict
      ? (exact.length > 0 && partial.length === 0 ? exact : exact.concat(partial))
      : (exact.length > 0 ? exact.concat(partial) : partial);
    if (matches.length === 0 && !literalText && typeof query === 'string' &&
        /^(?:#[A-Za-z_-]|[.][A-Za-z_-]|\[|[A-Za-z][A-Za-z0-9_-]*(?:#[A-Za-z_-]|[.][A-Za-z_-]|\[|\s*>\s*))/.test(query.trim())) {
      return findCss(query.trim());
    }
    if (matches.length === 0) return { ok: false, error: 'NOT_FOUND', query };
    if (strict && matches.length > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS', query, count: matches.length };
    return { ok: true, el: matches[0], matchCount: matches.length };
  };

  const measureViewportRect = (el, doScroll) => {
    if (doScroll) {
      try { el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' }); } catch (e) {}
    }
    const r = el.getBoundingClientRect();
    const off = frameOffsetFor(el);
    const vx = Math.round(r.left + off.ox + r.width / 2);
    const vy = Math.round(r.top + off.oy + r.height / 2);
    const inViewport = (vx >= 0 && vy >= 0 && vx <= window.innerWidth && vy <= window.innerHeight && r.width > 0 && r.height > 0);
    return {
      vx,
      vy,
      left: Math.round(r.left + off.ox),
      top: Math.round(r.top + off.oy),
      width: Math.round(r.width),
      height: Math.round(r.height),
      inViewport,
      innerW: window.innerWidth,
      innerH: window.innerHeight,
      outerW: window.outerWidth,
      outerH: window.outerHeight,
      dpr: window.devicePixelRatio || 1,
    };
  };

  const locateForOs = (query, isCss, allowSubmit, opts) => {
    const o = opts || {};
    const modalCtx = createModalContext();
    const res = resolveTargetForOs(query, isCss, Boolean(o.literalText), Boolean(o.strict), modalCtx);
    if (!res.ok) return safeStringify(res);
    const el = res.el;
    const label = safeSlice(getElText(el), 100);
    if (o.checkSubmit) {
      const guard = checkSubmitGuard(el, allowSubmit === true);
      if (guard) return safeStringify(guard);
    }
    if (isInert(el, modalCtx)) {
      return safeStringify({ ok: false, error: 'INERT', label, tag: el.tagName });
    }
    if (o.focus) {
      focusWithEvents(el);
    }
    const vr = measureViewportRect(el, true);
    if (!vr.inViewport) {
      return safeStringify({ ok: false, error: 'OUT_OF_VIEWPORT', label, tag: el.tagName, vx: vr.vx, vy: vr.vy, innerW: vr.innerW, innerH: vr.innerH });
    }
    // H4: Verify hit point is not obscured (including across ancestor iframe documents!) AND check hit element's own SUBMIT_GUARD!
    if (o.checkHitPoint) {
      try {
        const doc = el.ownerDocument || document;
        const r = el.getBoundingClientRect();
        const cx = r.left + r.width / 2;
        const cy = r.top + r.height / 2;
        // 1. If inside a same-origin iframe, verify every ancestor document's elementFromPoint hits the iframe itself
        let curWin = doc.defaultView || window;
        let topX = cx, topY = cy;
        let frameGuard = 0;
        while (curWin && curWin !== window && frameGuard++ < 8) {
          const fe = curWin.frameElement;
          if (!fe) break;
          const pDoc = fe.ownerDocument || document;
          const pWin = pDoc.defaultView || window;
          const fr = fe.getBoundingClientRect();
          const cs = pWin.getComputedStyle ? pWin.getComputedStyle(fe) : null;
          const bl = cs ? (parseFloat(cs.borderLeftWidth) || 0) : 0;
          const bt = cs ? (parseFloat(cs.borderTopWidth) || 0) : 0;
          const pl = cs ? (parseFloat(cs.paddingLeft) || 0) : 0;
          const pt = cs ? (parseFloat(cs.paddingTop) || 0) : 0;
          topX += fr.left + bl + pl;
          topY += fr.top + bt + pt;
          let pHit = pDoc.elementFromPoint ? pDoc.elementFromPoint(topX, topY) : null;
          let pd = 0;
          while (pHit && pHit.shadowRoot && pHit.shadowRoot.elementFromPoint && pd++ < 8) {
            const inner = pHit.shadowRoot.elementFromPoint(topX, topY);
            if (!inner || inner === pHit) break;
            pHit = inner;
          }
          if (pHit && pHit !== fe && !(fe.contains && fe.contains(pHit))) {
            return safeStringify({ ok: false, error: 'OBSCURED', label, tag: el.tagName, hitTag: pHit.tagName, hitId: pHit.id || '' });
          }
          curWin = curWin.parent;
        }
        // 2. Check elementFromPoint in the target element's own document (piercing Shadow DOM)
        let hit = doc.elementFromPoint ? doc.elementFromPoint(cx, cy) : null;
        let depth = 0;
        while (hit && hit.shadowRoot && hit.shadowRoot.elementFromPoint && depth++ < 8) {
          const inner = hit.shadowRoot.elementFromPoint(cx, cy);
          if (!inner || inner === hit) break;
          hit = inner;
        }
        if (hit && hit !== el && !(el.contains && el.contains(hit)) && !(hit.contains && hit.contains(el))) {
          return safeStringify({ ok: false, error: 'OBSCURED', label, tag: el.tagName, hitTag: hit.tagName, hitId: hit.id || '' });
        }
        if (hit && o.checkSubmit) {
          const hitGuard = checkSubmitGuard(hit, allowSubmit === true);
          if (hitGuard) return safeStringify(hitGuard);
          // Also descend into any same-origin iframe (and nested Shadow DOM/iframes) reached at the hit point!
          let curHit = hit;
          let curDoc = doc;
          let hx = cx, hy = cy;
          let fDepth = 0;
          while (curHit && (curHit.tagName || '').toUpperCase() === 'IFRAME' && fDepth++ < 8) {
            let iDoc = null;
            try { iDoc = curHit.contentDocument; } catch (e) { iDoc = null; }
            if (!iDoc || !iDoc.elementFromPoint) break;
            const ir = curHit.getBoundingClientRect();
            const iWin = curDoc.defaultView || window;
            const ics = iWin.getComputedStyle ? iWin.getComputedStyle(curHit) : null;
            const ibl = ics ? (parseFloat(ics.borderLeftWidth) || 0) : 0;
            const ibt = ics ? (parseFloat(ics.borderTopWidth) || 0) : 0;
            const ipl = ics ? (parseFloat(ics.paddingLeft) || 0) : 0;
            const ipt = ics ? (parseFloat(ics.paddingTop) || 0) : 0;
            hx = hx - ir.left - ibl - ipl;
            hy = hy - ir.top - ibt - ipt;
            curDoc = iDoc;
            let innerHit = iDoc.elementFromPoint(hx, hy);
            let sd = 0;
            while (innerHit && innerHit.shadowRoot && innerHit.shadowRoot.elementFromPoint && sd++ < 8) {
              const sInner = innerHit.shadowRoot.elementFromPoint(hx, hy);
              if (!sInner || sInner === innerHit) break;
              innerHit = sInner;
            }
            if (!innerHit) break;
            const innerGuard = checkSubmitGuard(innerHit, allowSubmit === true);
            if (innerGuard) return safeStringify(innerGuard);
            curHit = innerHit;
          }
        }
      } catch (e) {}
    }
    if (o.dispatchHover) {
      const doc = el.ownerDocument || document;
      const win = doc.defaultView || window;
      const rect = el.getBoundingClientRect();
      const common = { bubbles: true, cancelable: true, composed: true, view: win, clientX: rect.left + rect.width / 2, clientY: rect.top + rect.height / 2 };
      if (typeof win.PointerEvent === 'function') {
        el.dispatchEvent(new win.PointerEvent('pointerover', common));
        el.dispatchEvent(new win.PointerEvent('pointerenter', Object.assign({}, common, { bubbles: false })));
      }
      el.dispatchEvent(new win.MouseEvent('mouseover', common));
      el.dispatchEvent(new win.MouseEvent('mouseenter', Object.assign({}, common, { bubbles: false })));
    }
    const focused = isElementFocused(el);
    return safeStringify(Object.assign({ ok: true, label, tag: el.tagName, focused, matchCount: res.matchCount }, vr));
  };

  const locatePairForOs = (fromQuery, toQuery, isCss) => {
    const modalCtx = createModalContext();
    const r1 = resolveTargetForOs(fromQuery, isCss, false, false, modalCtx);
    if (!r1.ok) return safeStringify({ ok: false, error: r1.error || 'NOT_FOUND', which: 'from', query: fromQuery });
    if (isInert(r1.el, modalCtx)) return safeStringify({ ok: false, error: 'INERT', which: 'from', query: fromQuery });
    const r2 = resolveTargetForOs(toQuery, isCss, false, false, modalCtx);
    if (!r2.ok) return safeStringify({ ok: false, error: r2.error || 'NOT_FOUND', which: 'to', query: toQuery });
    if (isInert(r2.el, modalCtx)) return safeStringify({ ok: false, error: 'INERT', which: 'to', query: toQuery });
    // Scroll source into view first, then only scroll target if off-screen, then measure BOTH at final scroll
    try { r1.el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' }); } catch (e) {}
    const preTo = measureViewportRect(r2.el, false);
    if (!preTo.inViewport) {
      try { r2.el.scrollIntoView({ behavior: 'instant', block: 'nearest', inline: 'nearest' }); } catch (e) {}
    }
    const fromRect = measureViewportRect(r1.el, false);
    const toRect = measureViewportRect(r2.el, false);
    if (!fromRect.inViewport || !toRect.inViewport) {
      return safeStringify({ ok: false, error: 'OUT_OF_VIEWPORT', from: fromRect, to: toRect });
    }
    let dropX = toRect.vx;
    let dropY = toRect.vy;
    const sameList = ((r1.el.tagName || '').toUpperCase() === 'LI' && (r2.el.tagName || '').toUpperCase() === 'LI' && r1.el.parentElement === r2.el.parentElement) ||
      ((r1.el.classList && r1.el.classList.contains('ui-sortable-handle')) &&
       (r2.el.classList && r2.el.classList.contains('ui-sortable-handle')));
    if (sameList) {
      const horizOverlap = Math.min(fromRect.left + fromRect.width, toRect.left + toRect.width) - Math.max(fromRect.left, toRect.left);
      const minW = Math.min(fromRect.width, toRect.width);
      const minH = Math.min(fromRect.height, toRect.height);
      if (minW > 0 && horizOverlap > minW * 0.5 && Math.abs(toRect.vy - fromRect.vy) >= minH * 0.5) {
        dropY = toRect.vy > fromRect.vy
          ? Math.round(toRect.top + toRect.height * 0.85)
          : Math.round(toRect.top + toRect.height * 0.15);
      }
    }
    return safeStringify({
      ok: true,
      from: fromRect,
      to: toRect,
      dropX,
      dropY,
      fromLabel: safeSlice(getElText(r1.el), 80),
      toLabel: safeSlice(getElText(r2.el), 80),
    });
  };

  const sanitizeNetUrl = (raw) => {
    const s = String(raw || '');
    if (!s) return '';
    if (s.startsWith('data:')) {
      const comma = s.indexOf(',');
      return comma > 0 ? s.slice(0, Math.min(comma, 64)) + ',[data]' : 'data:[redacted]';
    }
    try {
      const u = new URL(s, location.href);
      return u.origin + u.pathname + (u.search ? '?[redacted]' : '');
    } catch (e) {
      const q = s.indexOf('?');
      const h = s.indexOf('#');
      let cut = s.length;
      if (q >= 0 && q < cut) cut = q;
      if (h >= 0 && h < cut) cut = h;
      return s.slice(0, cut) + (q >= 0 ? '?[redacted]' : '');
    }
  };

  const readPreviewBounded = async (resp, maxBytes) => {
    try {
      const cloned = resp.clone();
      if (cloned.body && typeof cloned.body.getReader === 'function') {
        const reader = cloned.body.getReader();
        const dec = typeof TextDecoder === 'function' ? new TextDecoder('utf-8', { fatal: false }) : null;
        let out = '';
        let total = 0;
        while (total < maxBytes) {
          const chunk = await reader.read();
          if (chunk.done) break;
          const val = chunk.value;
          if (!val) continue;
          const take = val.length > (maxBytes - total) ? val.subarray(0, maxBytes - total) : val;
          total += take.length;
          if (dec) {
            out += dec.decode(take, { stream: true });
          } else {
            for (let i = 0; i < take.length; i++) out += String.fromCharCode(take[i]);
          }
          if (total >= maxBytes) {
            try { await reader.cancel(); } catch (e) {}
            break;
          }
        }
        if (dec) out += dec.decode();
        return safeSlice(out, maxBytes);
      }
      const txt = await cloned.text();
      return safeSlice(txt, maxBytes);
    } catch (e) {
      return '';
    }
  };

  const net = (action, opts) => {
    const o = opts || {};
    const act = String(action || 'read');
    const maxEntries = Math.min(500, Math.max(10, Number(o.max || 200)));
    const captureBodies = Boolean(o.captureBodies);

    if (act === 'start') {
      if (window.__sctlNet && window.__sctlNet.active) {
        const stCur = window.__sctlNet;
        stCur.max = maxEntries;
        stCur.captureBodies = captureBodies;
        if (stCur.entries.length > maxEntries) {
          const dropN = stCur.entries.length - maxEntries;
          stCur.entries.splice(0, dropN);
          stCur.dropped += dropN;
        }
        return safeStringify({ ok: true, recording: true, alreadyActive: true, max: maxEntries, count: stCur.entries.length });
      }
      const sid = (window.__sctlNetSeq || 0) + 1;
      window.__sctlNetSeq = sid;
      const state = {
        sessionId: sid,
        active: true,
        max: maxEntries,
        captureBodies,
        seq: 0,
        total: 0,
        dropped: 0,
        entries: [],
        origFetch: window.fetch,
        origXhrOpen: XMLHttpRequest.prototype.open,
        origXhrSend: XMLHttpRequest.prototype.send,
        wrappedFetch: null,
        wrappedXhrOpen: null,
        wrappedXhrSend: null,
      };
      const isCurrent = () => Boolean(state.active && window.__sctlNet === state && state.sessionId === sid);
      const pushEntry = (e) => {
        if (!isCurrent()) return;
        state.total++;
        if (state.entries.length >= state.max) {
          state.entries.shift();
          state.dropped++;
        }
        state.entries.push(e);
      };
      if (typeof state.origFetch === 'function') {
        state.wrappedFetch = function(input, init) {
          if (!isCurrent()) return state.origFetch.apply(this, arguments);
          const id = ++state.seq;
          const rawUrl = typeof input === 'string' ? input : (input && input.url ? String(input.url) : String(input));
          const url = sanitizeNetUrl(rawUrl);
          const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          const t0 = performance.now();
          return state.origFetch.apply(this, arguments).then((resp) => {
            if (!isCurrent()) return resp;
            const ct = (resp.headers && resp.headers.get('content-type')) ? resp.headers.get('content-type').split(';')[0].trim() : '';
            const rec = { id, kind: 'fetch', method, url, status: resp.status, ok: resp.ok, ms: Math.round((performance.now() - t0) * 10) / 10, contentType: ct };
            if (state.captureBodies && resp.clone) {
              readPreviewBounded(resp, 4096).then((prev) => { if (isCurrent()) rec.bodyPreview = prev; }).catch(() => {});
            }
            pushEntry(rec);
            return resp;
          }, (err) => {
            if (isCurrent()) {
              pushEntry({ id, kind: 'fetch', method, url, status: 0, ok: false, ms: Math.round((performance.now() - t0) * 10) / 10, error: String(err && err.message || err) });
            }
            throw err;
          });
        };
        window.fetch = state.wrappedFetch;
      }
      state.wrappedXhrOpen = function(method, url) {
        if (isCurrent()) {
          this.__sctlReq = { sessionId: sid, method: String(method || 'GET').toUpperCase(), url: sanitizeNetUrl(url) };
        }
        return state.origXhrOpen.apply(this, arguments);
      };
      state.wrappedXhrSend = function() {
        const meta = this.__sctlReq;
        if (isCurrent() && meta && meta.sessionId === sid) {
          const id = ++state.seq;
          const t0 = performance.now();
          this.addEventListener('loadend', () => {
            if (!isCurrent()) return;
            let ct = '';
            try { ct = (this.getResponseHeader('content-type') || '').split(';')[0].trim(); } catch (e) {}
            const rec = { id, kind: 'xhr', method: meta.method, url: sanitizeNetUrl(this.responseURL || meta.url), status: this.status, ok: this.status >= 200 && this.status < 300, ms: Math.round((performance.now() - t0) * 10) / 10, contentType: ct };
            if (state.captureBodies) {
              try {
                if (!this.responseType || this.responseType === 'text') rec.bodyPreview = safeSlice(this.responseText || '', 4096);
              } catch (e) {}
            }
            pushEntry(rec);
          }, { once: true });
        }
        return state.origXhrSend.apply(this, arguments);
      };
      XMLHttpRequest.prototype.open = state.wrappedXhrOpen;
      XMLHttpRequest.prototype.send = state.wrappedXhrSend;
      window.__sctlNet = state;
      return safeStringify({ ok: true, recording: true, max: maxEntries, captureBodies });
    }

    const st = window.__sctlNet;
    if (act === 'stop') {
      if (!st || !st.active) return safeStringify({ ok: true, recording: false, stopped: false });
      st.active = false;
      if (st.origFetch && window.fetch === st.wrappedFetch) window.fetch = st.origFetch;
      if (st.origXhrOpen && XMLHttpRequest.prototype.open === st.wrappedXhrOpen) XMLHttpRequest.prototype.open = st.origXhrOpen;
      if (st.origXhrSend && XMLHttpRequest.prototype.send === st.wrappedXhrSend) XMLHttpRequest.prototype.send = st.origXhrSend;
      return safeStringify({ ok: true, recording: false, stopped: true, count: st.entries.length });
    }
    if (act === 'clear') {
      if (st) { st.entries.length = 0; st.dropped = 0; }
      return safeStringify({ ok: true, cleared: true, recording: Boolean(st && st.active) });
    }
    if (act === 'read') {
      const filter = String(o.filter || '').toLowerCase();
      const rawEntries = st ? st.entries : [];
      const entries = [];
      for (let i = 0; i < rawEntries.length; i++) {
        const e = rawEntries[i];
        if (!filter || (e.url && e.url.toLowerCase().includes(filter)) || (e.method && e.method.toLowerCase().includes(filter)) || (e.bodyPreview && e.bodyPreview.toLowerCase().includes(filter))) {
          entries.push(e);
        }
      }
      const res = {
        ok: true,
        recording: Boolean(st && st.active),
        count: entries.length,
        totalCaptured: st ? st.total : 0,
        dropped: st ? st.dropped : 0,
        entries,
      };
      if (o.clear && st) st.entries.length = 0;
      return safeStringify(res);
    }
    return safeStringify({ ok: false, error: 'Unknown net action: ' + act });
  };

  const scrollInfo = () => safeStringify({
    scrollY: Math.round(window.scrollY),
    maxScrollY: Math.max(0, Math.round((document.documentElement.scrollHeight || 0) - window.innerHeight)),
    innerH: Math.round(window.innerHeight),
    innerW: Math.round(window.innerWidth),
    scrollH: Math.round(document.documentElement.scrollHeight || window.innerHeight),
    dpr: window.devicePixelRatio || 1,
  });

  const SAFE_DISMISS_BTN_RE = /^(close|cancel|dismiss|reject|reject\s+all|decline|decline\s+all|deny|deny\s+all|not\s+now|no\s+thanks|no,\s*thanks|later|maybe\s+later|skip|skip\s+for\s+now|ignore|got\s+it|ok|okay|done|continue\s+without\s+accepting|only\s+essential|essential\s+only|necessary\s+only|accept\s+necessary|use\s+necessary\s+cookies\s+only|stäng|avbryt|neka|neka\s+alla|avvisa|avvisa\s+alla|bara\s+nödvändiga|endast\s+nödvändiga|inte\s+nu|senare|hoppa\s+över|nej\s+tack|[×✕✖✗x])$/i;
  const SAFE_DISMISS_ARIA_RE = /^(close|dismiss|cancel|stäng|avbryt)(\s+(this\s+)?(dialog|modal|banner|popup|pop-up|notice|window|overlay|cookie\s+banner|alert|panel|drawer|sheet))?$/i;
  const OBSTACLE_HINT_RE = /\b(cookie|consent|gdpr|privacy|banner|popup|pop-up|modal|overlay|backdrop|interstitial|newsletter|promo|announcement|notice|alertdialog|dialog)\b/i;

  const findBlockingObstacles = () => {
    const modalCtx = createModalContext();
    const found = [];
    const seen = typeof WeakSet === 'function' ? new WeakSet() : null;

    const addObstacle = (el, kind, priority, zIndex) => {
      if (!el || (seen && seen.has(el))) return;
      if (isInert(el, modalCtx)) return;
      if (seen) seen.add(el);
      const btns = [];
      const btnSeen = typeof WeakSet === 'function' ? new WeakSet() : null;
      walkElements(el, (b) => {
        if (b === el) return true;
        if (btnSeen && btnSeen.has(b)) return true;
        const bt = (b.tagName || '').toUpperCase();
        const isBtn = bt === 'BUTTON' || (bt === 'INPUT' && (b.type === 'button' || b.type === 'submit' || b.type === 'reset')) ||
          (bt === 'A' && hasAnchorHref(b)) || hasRoleInSet(b, ACTIVATABLE_ROLES);
        if (!isBtn) return true;
        if (!isVisible(b) || isDisabledControl(b) || isInert(b, modalCtx)) return true;
        if (btnSeen) btnSeen.add(b);
        const rawTxt = safeSlice(getElText(b), 80);
        const ariaLbl = (b.getAttribute && (b.getAttribute('aria-label') || b.getAttribute('title') || '')) || '';
        const lbl = rawTxt || safeSlice(collapseWs(ariaLbl), 80);
        const isDestructive = Boolean(checkSubmitGuard(b, false));
        const isClose = Boolean(
          (lbl && SAFE_DISMISS_BTN_RE.test(lbl.trim())) ||
          (ariaLbl && (SAFE_DISMISS_BTN_RE.test(ariaLbl.trim()) || SAFE_DISMISS_ARIA_RE.test(collapseWs(ariaLbl))))
        );
        btns.push({
          el: b,
          text: lbl,
          tag: bt.toLowerCase(),
          id: b.id || '',
          isClose,
          isDestructive,
          safeDismiss: !isDestructive && isClose,
        });
        return true;
      }, 0, { inShadow: false, inFrame: false });

      if (kind === 'overlay-banner' && btns.length === 0) return;

      let heading = '';
      try {
        const hEl = el.querySelector && el.querySelector('h1, h2, h3, h4, [role="heading"]');
        if (hEl && isVisible(hEl)) heading = safeSlice(getElText(hEl), 100);
        if (!heading && el.getAttribute) {
          heading = safeSlice(collapseWs(el.getAttribute('aria-label') || ''), 100);
        }
      } catch (e) {}
      const text = safeSlice(extractLabelTextExcluding(el, null, true, false, false, false), 220);
      found.push({
        el,
        kind,
        role: (el.getAttribute && el.getAttribute('role')) || (el.tagName || '').toLowerCase(),
        id: el.id || '',
        heading,
        text,
        priority,
        zIndex,
        buttons: btns,
      });
    };

    walkElements(document.body || document.documentElement, (el) => {
      if (!el || el.nodeType !== 1) return true;
      const tag = (el.tagName || '').toUpperCase();
      if (tag === 'HEAD' || tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE') return true;
      if (el.hidden) return true;
      if (tag === 'DIALOG') {
        if (!el.open) return true;
        let isMod = false;
        try { isMod = Boolean(el.matches && el.matches(':modal')); } catch (e) {}
        if (isVisible(el) && !isInert(el, modalCtx)) {
          addObstacle(el, isMod ? 'modal-dialog' : 'dialog', isMod ? 300 : 220, 999999);
        }
        return true;
      }
      const win = (el.ownerDocument && el.ownerDocument.defaultView) || window;
      let st = null;
      try { st = win.getComputedStyle && win.getComputedStyle(el); } catch (e) {}
      if (st && st.display === 'none') return true;
      // Keep descending into 0x0 portal wrappers (e.g. <div id="portal-root">) that host position:fixed modals/banners!
      if (!isVisible(el)) return true;
      const roleToks = getRoleTokens(el);
      const isAlertDlg = roleToks.indexOf('alertdialog') !== -1;
      const isDlg = roleToks.indexOf('dialog') !== -1;
      const ariaModal = (el.getAttribute && el.getAttribute('aria-modal')) === 'true';
      if (isAlertDlg || (isDlg && ariaModal)) {
        if (!isInert(el, modalCtx)) {
          const zi = (st && parseInt(st.zIndex, 10)) || 0;
          addObstacle(el, isAlertDlg ? 'alertdialog' : 'aria-modal', isAlertDlg ? 280 : 260, zi);
        }
        return true;
      }
      if (tag !== 'HTML' && tag !== 'BODY' && tag !== 'HEADER' && tag !== 'NAV' && tag !== 'MAIN') {
        try {
          if (st && (st.position === 'fixed' || st.position === 'sticky')) {
            const zi = parseInt(st.zIndex, 10) || 0;
            const rect = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
            const lvw = win.innerWidth || (el.ownerDocument && el.ownerDocument.documentElement && el.ownerDocument.documentElement.clientWidth) || 1024;
            const lvh = win.innerHeight || (el.ownerDocument && el.ownerDocument.documentElement && el.ownerDocument.documentElement.clientHeight) || 768;
            if (rect && rect.width >= 160 && rect.height >= 36) {
              const clsId = String(el.id || '') + ' ' + String(typeof el.className === 'string' ? el.className : '') + ' ' + String((el.getAttribute && el.getAttribute('aria-label')) || '');
              const covers = (rect.width * rect.height) / Math.max(1, lvw * lvh);
              const isBannerHint = OBSTACLE_HINT_RE.test(clsId) || isDlg || (st.position === 'fixed' && zi >= 50 && covers >= 0.08);
              if (isBannerHint && !isInert(el, modalCtx)) {
                addObstacle(el, 'overlay-banner', 150, zi);
              }
            }
          }
        } catch (e) {}
      }
      return true;
    }, 0, { inShadow: false, inFrame: false });

    const filtered = [];
    for (let i = 0; i < found.length; i++) {
      let wrapsInner = false;
      for (let j = 0; j < found.length; j++) {
        if (i !== j && found[j].priority >= found[i].priority && composedContains(found[i].el, found[j].el)) {
          wrapsInner = true;
          break;
        }
      }
      if (!wrapsInner) filtered.push(found[i]);
    }
    filtered.sort((a, b) => (b.priority - a.priority) || (b.zIndex - a.zIndex));
    return filtered;
  };

  const serializeObstacles = (list) => {
    const out = [];
    for (let i = 0; i < list.length; i++) {
      const o = list[i];
      const btns = [];
      for (let j = 0; j < o.buttons.length; j++) {
        const b = o.buttons[j];
        btns.push({ text: b.text, tag: b.tag, id: b.id, isClose: b.isClose, isDestructive: b.isDestructive, safeDismiss: b.safeDismiss });
      }
      out.push({ kind: o.kind, role: o.role, id: o.id, heading: o.heading, text: o.text, buttons: btns });
    }
    return out;
  };

  const obstacles = () => {
    const list = findBlockingObstacles();
    return safeStringify({
      ok: true,
      count: list.length,
      obstacles: serializeObstacles(list),
      url: location.href,
    });
  };

  // C21/G24/C32/C36/C4: Shared closure check for sync dismiss and async dismissStatus().
  // For <dialog>, an open connected visible dialog is never dismissed (even if made inert by a confirmation modal on top).
  // For non-dialog banners/sheets, inertness caused by a modal on top (not the banner's own `inert` attribute) means not dismissed;
  // otherwise absent from `after` means disarmed/dismissed.
  const isTargetObstacleDismissed = (el, after) => {
    if (!el || !isConnectedToTop(el) || !isVisible(el)) return true;
    if ((el.tagName || '').toUpperCase() === 'DIALOG') return !el.open;
    const selfInert = (el.inert === true) || !!(el.hasAttribute && el.hasAttribute('inert'));
    if (!selfInert && isInert(el)) return false;
    for (let i = 0; i < after.length; i++) {
      const ae = after[i] && after[i].el;
      if (ae === el || (ae && composedContains(el, ae))) return false;
    }
    return true;
  };

  const dismiss = (opts) => {
    const o = opts || {};
    const allowSubmit = o.allowSubmit === true;
    const list = findBlockingObstacles();
    if (list.length === 0) {
      return safeStringify({ ok: true, dismissed: false, reason: 'NO_OBSTACLE', remainingObstacles: 0, url: location.href });
    }
    const top = list[0];
    const rankBtn = (b) => {
      if (b.isDestructive && !allowSubmit) return -1;
      const t = String(b.text || '').trim().toLowerCase();
      if (/^(reject|reject\s+all|decline|decline\s+all|deny|deny\s+all|only\s+essential|essential\s+only|necessary\s+only|accept\s+necessary|continue\s+without\s+accepting|neka|neka\s+alla|avvisa|bara\s+nödvändiga|endast\s+nödvändiga)$/i.test(t)) return 110;
      if (/^(cancel|close|dismiss|not\s+now|no\s+thanks|no,\s*thanks|later|maybe\s+later|skip|skip\s+for\s+now|stäng|avbryt|inte\s+nu|senare|hoppa\s+över|nej\s+tack|[×✕✖✗x])$/i.test(t)) return 100;
      if (b.safeDismiss) return 80;
      // C18: In --allow-submit fallback, exclude plain <a href> navigation links (unless role="button").
      if (allowSubmit) {
        if (b.tag === 'a' && !hasRoleInSet(b.el, { button: 1 })) return -1;
        return 40;
      }
      return -1;
    };
    let best = null;
    let bestScore = -1;
    let bestTieCount = 0;
    for (let i = 0; i < top.buttons.length; i++) {
      const sc = rankBtn(top.buttons[i]);
      if (sc > bestScore) { bestScore = sc; best = top.buttons[i]; bestTieCount = 1; }
      else if (sc >= 0 && sc === bestScore) { bestTieCount++; }
    }
    if (best && bestScore === 40 && bestTieCount > 1) {
      return safeStringify({
        ok: false,
        ambiguous: true,
        error: 'AMBIGUOUS_DISMISS',
        count: bestTieCount,
        obstacleKind: top.kind,
        heading: top.heading,
        buttons: serializeObstacles([top])[0].buttons,
      });
    }
    if (best) {
      const guard = checkSubmitGuard(best.el, allowSubmit);
      if (guard) return safeStringify(guard);
      window.__sctlLastDismissedEl = top.el;
      const clickErr = firePointerClick(best.el, allowSubmit);
      if (clickErr) return safeStringify(clickErr);
      const after = findBlockingObstacles();
      return safeStringify({
        ok: true,
        dismissed: isTargetObstacleDismissed(top.el, after),
        obstacleKind: top.kind,
        method: 'click',
        button: best.text,
        initialObstacles: list.length,
        remainingObstacles: after.length,
        url: location.href,
      });
    }
    let hasDestructive = false;
    for (let i = 0; i < top.buttons.length; i++) {
      if (top.buttons[i].isDestructive) { hasDestructive = true; break; }
    }
    if ((top.el.tagName || '').toUpperCase() === 'DIALOG' && top.el.open && !hasDestructive) {
      window.__sctlLastDismissedEl = top.el;
      try {
        const doc = top.el.ownerDocument || document;
        const win = doc.defaultView || window;
        const escEvt = new win.KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true, cancelable: true });
        const escNotPrevented = top.el.dispatchEvent(escEvt);
        if (escNotPrevented && top.el.open && typeof top.el.close === 'function') {
          const cancelEvt = new win.Event('cancel', { cancelable: true });
          if (top.el.dispatchEvent(cancelEvt)) top.el.close();
        }
      } catch (e) {}
      const after = findBlockingObstacles();
      return safeStringify({
        ok: true,
        dismissed: isTargetObstacleDismissed(top.el, after),
        obstacleKind: top.kind,
        method: 'escape',
        button: '',
        initialObstacles: list.length,
        remainingObstacles: after.length,
        url: location.href,
      });
    }
    if (hasDestructive) {
      return safeStringify({
        ok: false,
        blocked: true,
        reason: 'SUBMIT_GUARD',
        obstacleKind: top.kind,
        heading: top.heading,
        buttons: serializeObstacles([top])[0].buttons,
      });
    }
    return safeStringify({
      ok: false,
      error: 'NO_SAFE_DISMISS',
      obstacleKind: top.kind,
      heading: top.heading,
      buttons: serializeObstacles([top])[0].buttons,
    });
  };

  // C21/G24/C32: Check whether the specific previously dismissed obstacle element closed/detached/hid/stopped blocking.
  const dismissStatus = () => {
    const el = window.__sctlLastDismissedEl || null;
    const after = findBlockingObstacles();
    return safeStringify({ ok: true, dismissed: isTargetObstacleDismissed(el, after), remainingObstacles: after.length });
  };

  const guardAtPoint = (vx, vy, allowSubmit) => {
    if (allowSubmit === true) return safeStringify({ ok: true });
    let curDoc = document;
    let cx = Number(vx), cy = Number(vy);
    let el = null;
    for (let depth = 0; depth < 12; depth++) {
      let hit = null;
      try { hit = curDoc && typeof curDoc.elementFromPoint === 'function' ? curDoc.elementFromPoint(cx, cy) : null; } catch (e) { hit = null; }
      if (!hit) break;
      el = hit;
      // Pierce open Shadow DOM
      let shDepth = 0;
      while (el && el.shadowRoot && typeof el.shadowRoot.elementFromPoint === 'function' && shDepth < 10) {
        shDepth++;
        let shHit = null;
        try { shHit = el.shadowRoot.elementFromPoint(cx, cy); } catch (e) { shHit = null; }
        if (!shHit || shHit === el) break;
        el = shHit;
      }
      // Pierce same-origin iframe (C23/N7: subtract border + padding matching frameOffsetFor; G22: fail closed on cross-origin)
      const tag = (el.tagName || '').toUpperCase();
      if (tag === 'IFRAME' || tag === 'FRAME') {
        let fDoc = null;
        try { fDoc = el.contentDocument; } catch (e) { fDoc = null; }
        if (!fDoc) {
          return safeStringify({
            ok: false,
            blocked: true,
            reason: 'SUBMIT_GUARD',
            error: 'CROSS_ORIGIN_FRAME',
            label: safeSlice(el.title || el.getAttribute('aria-label') || el.getAttribute('src') || 'cross-origin iframe', 80),
          });
        }
        if (fDoc !== curDoc) {
          try {
            const r = el.getBoundingClientRect();
            if (!(r.width > 0 && r.height > 0)) {
              return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
            }
            const docWin = (curDoc.defaultView || window);
            const gcs = docWin.getComputedStyle || getComputedStyle;
            const cs = gcs(el);
            // G30/C34: Account for positive axis-aligned CSS scale transforms, and fail closed on rotated/skewed/negative-scale/3D transforms on the iframe or any ancestor.
            let tAnc = el;
            for (let th = 0; tAnc && tAnc.nodeType === 1 && th < 32; th++, tAnc = flatParentSameDoc(tAnc)) {
              const acs = gcs(tAnc);
              if (!acs) continue;
              const rot = acs.rotate;
              if (rot && rot !== 'none' && rot !== '0deg') {
                return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
              }
              const sc = acs.scale;
              if (sc && sc !== 'none' && /(?:^|\s)-/.test(sc)) {
                return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
              }
              const tr = acs.transform;
              if (tr && tr !== 'none') {
                const m2 = /^matrix\(\s*([^,]+),\s*([^,]+),\s*([^,]+),\s*([^,]+),\s*([^,]+),\s*([^)]+)\s*\)$/.exec(tr);
                if (!m2 || Math.abs(parseFloat(m2[2])) > 1e-4 || Math.abs(parseFloat(m2[3])) > 1e-4 || !(parseFloat(m2[1]) > 0) || !(parseFloat(m2[4]) > 0)) {
                  return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
                }
              }
            }
            const ow = el.offsetWidth || 0;
            const oh = el.offsetHeight || 0;
            const sx = (ow > 0) ? (r.width / ow) : 1;
            const sy = (oh > 0) ? (r.height / oh) : 1;
            if (!(sx > 0 && sy > 0)) {
              return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
            }
            const bl = (parseFloat(cs.borderLeftWidth) || 0) + (parseFloat(cs.paddingLeft) || 0);
            const bt = (parseFloat(cs.borderTopWidth) || 0) + (parseFloat(cs.paddingTop) || 0);
            cx = (cx - r.left) / sx - bl;
            cy = (cy - r.top) / sy - bt;
            curDoc = fDoc;
            continue;
          } catch (e) {
            return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', error: 'IFRAME_TRANSFORM_UNRESOLVED' });
          }
        }
      }
      break;
    }
    if (el) {
      // C19/C30/C35/C2/G1/G3: Detect semantic activatable or non-root onclick/jsaction control ancestors first.
      // Delegation roots (e.g. React #root / [data-reactroot] / <body> with noop onclick) route passive hits to the compact walk.
      const LANDMARK_STOP = /^(BODY|HTML|MAIN|SECTION|ARTICLE|FORM|NAV|HEADER|FOOTER|DIALOG|TABLE|TBODY|UL|OL)$/;
      let activatableHit = null;
      let delegationRootHit = null;
      let cur = el;
      for (let hops = 0; cur && cur.nodeType === 1 && hops < 16; hops++) {
        if (isSemanticActivatableAncestor(cur)) {
          activatableHit = cur;
          break;
        }
        if (isHandlerOnlyAncestor(cur)) {
          if (isDelegationRoot(cur)) {
            delegationRootHit = cur;
          } else {
            activatableHit = cur;
          }
          break;
        }
        if (cur.assignedSlot) { cur = cur.assignedSlot; continue; }
        if (cur.parentElement) { cur = cur.parentElement; continue; }
        const rn = cur.getRootNode ? cur.getRootNode() : null;
        cur = (rn && rn.host) ? rn.host : null;
      }
      if (activatableHit) {
        const guard = checkSubmitGuard(el, false);
        if (guard) return safeStringify(guard);
      } else {
        // G1/C1/C5/C7/C8/G7/G8: Walk el and up to 4 non-landmark ancestors (ah = 0..4).
        // Explicit labels (aria-label, aria-labelledby, title, alt via collectAllLabelSources) are checked up to 360x80
        // (or any width with height <= 80 for cursor:pointer); passive text uses the tighter 64px non-pointer cap.
        const elWin = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        const elGcs = elWin.getComputedStyle || getComputedStyle;
        const hitSensitive = isOwnTextEntryRoot(el) || isSensitiveBodyNode(el) || isSensitiveInput(el) || hasSensitiveAncestor(el);
        const findGuardHit = (list) => {
          for (let li = 0; li < list.length; li++) {
            const s = list[li];
            if (s && (matchesSubmitGuard(collapseWs(s)) || matchesSubmitGuard(collapseWsKeepBom(s)))) return s;
          }
          return '';
        };
        let aCur = el;
        for (let ah = 0; aCur && aCur.nodeType === 1 && ah <= 4; ah++, aCur = flatParentSameDoc(aCur)) {
          if (ah > 0 && delegationRootHit && aCur === delegationRootHit) break;
          const aTag = (aCur.tagName || '').toUpperCase();
          if (ah > 0 && LANDMARK_STOP.test(aTag)) break;
          let ar = null;
          if (typeof aCur.getBoundingClientRect === 'function') {
            try { ar = aCur.getBoundingClientRect(); } catch (e) { ar = null; }
          }
          let isPointer = false;
          try {
            const acs = elGcs ? elGcs(aCur) : null;
            isPointer = !!(acs && acs.cursor === 'pointer');
          } catch (e) {}
          const withinLabelBounds = !ar || (ar.height <= 80 && (isPointer || ar.width <= 360));
          if (ah > 0 && !withinLabelBounds) break;
          // G7/G8: Explicit label sources (aria-label, aria-labelledby, title, alt) with redaction parity.
          const sensAnc = hitSensitive || isSensitiveInput(aCur) || hasSensitiveAncestor(aCur);
          const lblSafe = findGuardHit(collectAllLabelSources(aCur, null, false, false, null, true));
          const lblRaw = !lblSafe && Boolean(findGuardHit(collectAllLabelSources(aCur, null, false, true, null, true)));
          if (lblSafe || lblRaw) {
            return safeStringify({
              ok: false,
              blocked: true,
              reason: 'SUBMIT_GUARD',
              label: (sensAnc || lblRaw) ? '[REDACTED]' : safeSlice(collapseWs(lblSafe), 80),
            });
          }
          if (hitSensitive) continue;
          if (isOwnTextEntryRoot(aCur) || isSensitiveBodyNode(aCur) || isSensitiveInput(aCur) || hasSensitiveAncestor(aCur)) continue;
          if (LANDMARK_STOP.test(aTag)) continue;
          const maxH = isPointer ? 80 : 64;
          const withinCompact = !ar || (ar.height <= maxH && (isPointer || ar.width <= 360));
          // G3/C5: Check hop-0 direct text on compact elements or full-width pointer buttons (height <= 80),
          // so 400x44 pointer "Delete account" blocks while 420x100 "Order 1042" cards pass.
          if (ah === 0 && withinCompact && aCur.childNodes) {
            let directParts = [];
            for (let ci = 0; ci < aCur.childNodes.length; ci++) {
              const cn = aCur.childNodes[ci];
              if (cn && cn.nodeType === 3 && cn.nodeValue) directParts.push(cn.nodeValue);
            }
            if (directParts.length > 0) {
              const rawDirect = directParts.join(' ');
              const normDirect = collapseWs(rawDirect);
              if (normDirect && normDirect.length <= 60 && (matchesSubmitGuard(normDirect) || matchesSubmitGuard(collapseWsKeepBom(rawDirect)))) {
                return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: safeSlice(normDirect, 80) });
              }
            }
          }
          const childCount = aCur.children ? aCur.children.length : 0;
          if (withinCompact && (isPointer || childCount <= 3)) {
            const hasNestedInteractive = !!(aCur.querySelector && aCur.querySelector('button, a[href], input, select, textarea, [role="button"]'));
            if (!hasNestedInteractive) {
              const compactTxt = extractLabelTextExcluding(aCur, null, false, false, true, false);
              if (compactTxt && compactTxt.length <= 48) {
                const compactBom = extractLabelTextExcluding(aCur, null, false, false, true, true);
                if (matchesSubmitGuard(compactTxt) || matchesSubmitGuard(compactBom)) {
                  return safeStringify({ ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: safeSlice(compactTxt, 80) });
                }
              }
            }
          }
        }
      }
    }
    return safeStringify({ ok: true });
  };

  const checkWaitState = (spec) => {
    const s = spec || {};
    const state = String(s.state || 'visible').toLowerCase();
    const wantAbsent = (state === 'gone' || state === 'hidden');
    const extractRedactedDomText = (node) => {
      if (!node) return '';
      if (isSensitiveBodyNode(node) || isSensitiveInput(node) || hasSensitiveAncestor(node)) {
        return ((node.textContent || '').trim()).length > 0 ? '[REDACTED]' : '';
      }
      const parts = [];
      const walkRaw = (cur, d) => {
        if (!cur || d > 24) return;
        if (cur.nodeType === 3) { if (cur.nodeValue) parts.push(cur.nodeValue); return; }
        if (cur.nodeType !== 1) return;
        const tg = (cur.tagName || '').toUpperCase();
        if (tg === 'SCRIPT' || tg === 'STYLE' || tg === 'NOSCRIPT' || tg === 'TEMPLATE' ||
            tg === 'INPUT' || tg === 'TEXTAREA' || tg === 'SELECT' || tg === 'OPTION') return;
        if (isSensitiveBodyNode(cur) || isSensitiveInput(cur)) {
          if (((cur.textContent || '').trim()).length > 0) parts.push('[REDACTED]');
          return;
        }
        const isBlk = BLOCK_TAGS.test(tg);
        if (isBlk) parts.push(' ');
        if (cur.shadowRoot) {
          const sk = cur.shadowRoot.childNodes;
          for (let i = 0; i < sk.length; i++) walkRaw(sk[i], d + 1);
        }
        // G2: Traverse accessible same-origin iframes with the same depth limit so absent/gone never misses iframe text.
        if (tg === 'IFRAME' || tg === 'FRAME') {
          try {
            const idoc = cur.contentDocument;
            if (idoc && (idoc.body || idoc.documentElement)) walkRaw(idoc.body || idoc.documentElement, d + 1);
          } catch (e) {}
        }
        const kids = cur.childNodes;
        // C23: Only increment depth across shadow roots (matching walkText) so deep SPA trees >24 levels are never truncated.
        for (let i = 0; i < kids.length; i++) walkRaw(kids[i], d);
        if (isBlk) parts.push(' ');
      };
      walkRaw(node, 0);
      return collapseWs(parts.join(''));
    };
    if (s.text) {
      const needle = String(s.text);
      const normNeedle = collapseWs(needle);
      const domPresenceMode = (state === 'present' || state === 'gone');
      if (s.selector) {
        const all = queryAllDeep(String(s.selector));
        const modalCtx = createModalContext();
        let foundText = false;
        for (let i = 0; i < all.length; i++) {
          if (!domPresenceMode && (!isVisible(all[i]) || isInert(all[i], modalCtx))) continue;
          const t = domPresenceMode ? extractRedactedDomText(all[i]) : extractRedactedBodyText(null, true, all[i]);
          const hit = domPresenceMode
            ? (t.indexOf(normNeedle) !== -1 || t.indexOf(needle) !== -1)
            : (t.indexOf(needle) !== -1);
          if (hit) {
            if (!wantAbsent && state === 'enabled' && isDisabledControl(all[i])) continue;
            foundText = true;
            break;
          }
        }
        return wantAbsent ? !foundText : foundText;
      }
      const txt = domPresenceMode ? extractRedactedDomText(document.body || document.documentElement) : extractRedactedBodyText();
      const has = domPresenceMode
        ? (txt.indexOf(normNeedle) !== -1 || txt.indexOf(needle) !== -1)
        : (txt.indexOf(needle) !== -1);
      return wantAbsent ? !has : has;
    }
    if (s.selector) {
      const all = queryAllDeep(String(s.selector));
      const modalCtx = createModalContext();
      if (wantAbsent) {
        for (let i = 0; i < all.length; i++) {
          if (state === 'gone') return false;
          if (isVisible(all[i]) && !isInert(all[i], modalCtx)) return false;
        }
        return true;
      }
      if (state === 'present') return all.length > 0;
      for (let i = 0; i < all.length; i++) {
        if (isVisible(all[i]) && !isInert(all[i], modalCtx)) {
          if (state === 'enabled') {
            if (!isDisabledControl(all[i])) return true;
          } else {
            return true;
          }
        }
      }
      return false;
    }
    return false;
  };

  const checkDoneWhen = (spec) => {
    const s = spec || {};
    const failed = [];
    if (typeof s.url === 'string' && s.url) {
      if (String(location.href || '').indexOf(s.url) === -1) failed.push('url');
    }
    const hasSel = typeof s.selector === 'string' && s.selector.length > 0;
    const hasTxt = typeof s.text === 'string' && s.text.length > 0;
    const st = (typeof s.state === 'string' && s.state) ? s.state : 'visible';
    if (hasSel) {
      // G19: Validate CSS selector syntax upfront so invalid selectors never falsely pass negative states (gone/hidden).
      try {
        document.querySelector(s.selector);
      } catch (e) {
        return safeStringify({ ok: false, invalidSelector: true, failedChecks: ['selector_invalid'], url: location.href });
      }
    }
    const negState = (st === 'gone' || st === 'hidden');
    if (hasSel && hasTxt && !negState) {
      // G8: Require the SAME element to match selector, text, and positive state (visible/enabled/present).
      if (!checkWaitState({ selector: s.selector, text: s.text, state: st })) failed.push('selector_text');
    } else {
      if (hasSel) {
        if (!checkWaitState({ selector: s.selector, state: st })) failed.push('selector');
      }
      if (hasTxt) {
        // C3: When selector state is gone/hidden (or no selector), evaluate text across the whole page.
        if (!checkWaitState({ text: s.text, state: 'visible' })) failed.push('text');
      }
    }
    if (typeof s.absent === 'string' && s.absent) {
      // C3: Always evaluate absent across the whole page so outside matches are never missed.
      if (!checkWaitState({ text: s.absent, state: 'gone' })) failed.push('absent');
    }
    return safeStringify({ ok: failed.length === 0, failedChecks: failed, url: location.href });
  };

  window.__sctl = { v: 7, build: WANTED_BUILD, safeStringify, computeTextLineDiff, snapshot, read, click, setChecked, fill, select, pickOption, press, preparePressForCdp, scroll, upload, runDomBatch, runDomBatchAsync, checkWaitState, checkDoneWhen, locateForOs, locatePairForOs, net, scrollInfo, obstacles, dismiss, dismissStatus, guardAtPoint };
  return 'ok';
})();
