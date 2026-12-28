(() => {
  'use strict';
  const WANTED_BUILD = typeof window.__sctlWantedBuild === 'string' ? window.__sctlWantedBuild : 'v7-standalone';
  if (window.__sctl && window.__sctl.v === 7 && window.__sctl.build === WANTED_BUILD) return 'ok';

  const SUBMIT_GUARD_RE = /(?:^|[^\p{L}\p{N}_])(submit|send(\s+application)?|apply\s+now|confirm|pay|purchase|checkout|check\s+out|place\s+(your\s+)?order|complete\s+(your\s+)?order|(make|complete)\s+(your\s+)?payment|order(\s+now)?|buy(\s+now)?|transfer(\s+funds)?|subscribe|delete|remove|destroy|bekräfta|skicka(\s+in)?|betala|(lägg|slutför|genomför)\s+(din\s+|ditt\s+)?(köp(et)?|beställning(en)?|betalning(en)?)|beställ|till\s+kassan|lägg\s+order|överför|prenumerera|radera|ta\s+bort|köp)(?=$|[^\p{L}\p{N}_])/iu;
  const matchesSubmitGuard = (s) => Boolean(s && SUBMIT_GUARD_RE.test(String(s).normalize('NFC')));
  const SENSITIVE_FIELD_RE = /(?:passw|pwd|secret|token|cvv|cvc|csc|pin\b|ssn|personnummer|credit[-_ ]?card|card[-_ ]?num|iban|bankid|passphrase|api[-_ ]?key|security[-_ ]?code|verification[-_ ]?code)/i;
  const SENSITIVE_AUTOCOMPLETE_RE = /\b(?:current-password|new-password|one-time-code|cc-number|cc-csc|cc-exp|cc-exp-month|cc-exp-year|cc-name|cc-given-name|cc-family-name|cc-type)\b/i;
  const ACTIVATABLE_ANCESTOR_SEL = 'button, a, label, [role="button"], [role="link"], [role="menuitem"], [role="option"], [role="tab"], [role="checkbox"], [role="radio"], [role="switch"], input[type="submit"], input[type="image"], input[type="button"], input[type="reset"]';

  const CONTENTEDITABLE_SEL = '[contenteditable="true" i], [contenteditable=""], [contenteditable="plaintext-only" i]';

  const isContentEditableEl = (el) => {
    if (!el || el.nodeType !== 1) return false;
    if (el.isContentEditable) return true;
    const attr = el.getAttribute && el.getAttribute('contenteditable');
    if (attr === null || attr === undefined) return false;
    const low = String(attr).toLowerCase();
    return low === '' || low === 'true' || low === 'plaintext-only';
  };

  const isSensitiveInput = (el) => {
    if (!el) return false;
    const tag = (el.tagName || '').toUpperCase();
    const isTextCtrl = tag === 'INPUT' || tag === 'TEXTAREA' || isContentEditableEl(el);
    if (!isTextCtrl) return false;
    if (tag === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      if (t === 'password') return true;
      if (t === 'checkbox' || t === 'radio' || t === 'button' || t === 'submit' || t === 'reset' || t === 'image' || t === 'file') return false;
    }
    const ac = String((el.getAttribute && el.getAttribute('autocomplete')) || '');
    if (ac && SENSITIVE_AUTOCOMPLETE_RE.test(ac)) return true;
    const meta = (el.name || '') + ' ' + (el.id || '') + ' ' + ac + ' ' +
      ((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title'))) || '');
    if (SENSITIVE_FIELD_RE.test(meta)) return true;
    try {
      const rn = el.getRootNode ? el.getRootNode() : (el.ownerDocument || document);
      const lbl = getLabelForRaw(el, rn);
      if (lbl && SENSITIVE_FIELD_RE.test(lbl)) return true;
    } catch (e) {}
    return false;
  };

  const isCheckableControl = (el) => {
    if (!el) return false;
    if (el.tagName === 'INPUT') {
      const t = String(el.type || '').toLowerCase();
      return t === 'checkbox' || t === 'radio';
    }
    const role = (el.getAttribute && el.getAttribute('role') || '').toLowerCase();
    return role === 'checkbox' || role === 'radio' || role === 'switch';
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
      if (el.tagName === 'IFRAME') {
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

  const resolveRef = (refId) => {
    const store = window.__sctlRefs;
    const seq = Number(window.__sctlRefSeq || 0);
    const num = Number(String(refId).slice(2));
    if (!store || !store.byId || !Object.prototype.hasOwnProperty.call(store.byId, refId)) {
      if (num > 0 && num <= seq) {
        return { ok: false, error: 'STALE_REF', ref: refId };
      }
      return { ok: false, error: 'UNKNOWN_REF', ref: refId };
    }
    const el = store.byId[refId];
    if (!el || !el.isConnected || (store.doc && store.doc !== document)) {
      return { ok: false, error: 'STALE_REF', ref: refId };
    }
    return { ok: true, el };
  };

  const isVisible = (el) => {
    if (!el || !el.isConnected) return false;
    try {
      const win = (el.ownerDocument && el.ownerDocument.defaultView) || window;
      if (typeof el.checkVisibility === 'function') {
        if (!el.checkVisibility({ checkVisibilityCSS: true })) return false;
        const r = el.getBoundingClientRect();
        if (r.width <= 0 && r.height <= 0) return false;
        const st = win.getComputedStyle(el);
        return !(st && st.opacity === '0');
      }
      const r = el.getBoundingClientRect();
      if (r.width <= 0 && r.height <= 0) return false;
      const st = win.getComputedStyle(el);
      if (st && (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0')) return false;
      return true;
    } catch (e) {
      return el.offsetParent !== null;
    }
  };

  // Extract label text excluding the associated control and any nested form/contenteditable controls (H7)
  const extractLabelTextExcluding = (container, excludeEl) => {
    if (!container) return '';
    const parts = [];
    const visit = (node) => {
      if (!node || node === excludeEl) return;
      if (node.nodeType === 3) {
        if (node.nodeValue) parts.push(node.nodeValue);
        return;
      }
      if (node.nodeType !== 1) return;
      const tag = (node.tagName || '').toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'SCRIPT' || tag === 'STYLE') return;
      if (isContentEditableEl(node)) return;
      const kids = node.childNodes;
      for (let i = 0; i < kids.length; i++) {
        visit(kids[i]);
      }
    };
    visit(container);
    return parts.join('').replace(/\s+/g, ' ').trim();
  };

  // Full untruncated label helper for security guards & sensitivity classification (H1 + H7)
  const isLabelableTag = (tag) => (
    tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON' ||
    tag === 'METER' || tag === 'OUTPUT' || tag === 'PROGRESS'
  );

  const getLabelForRaw = (el, root, labelMap) => {
    const doc = el.ownerDocument || document;
    const rn = root || (el.getRootNode ? el.getRootNode() : doc);
    const scope = rn && rn.querySelector ? rn : doc;
    let label = '';
    const tag = (el.tagName || '').toUpperCase();
    if (el.id && isLabelableTag(tag)) {
      if (labelMap) {
        const scopedMap = labelMap.get(rn);
        const lEl = (scopedMap && scopedMap[el.id]) || (rn !== doc && labelMap.get(doc) && labelMap.get(doc)[el.id]) || null;
        if (lEl) label = extractLabelTextExcluding(lEl, el);
      } else {
        try {
          const lEl = scope.querySelector('label[for="' + CSS.escape(el.id) + '"]')
            || (scope !== doc ? doc.querySelector('label[for="' + CSS.escape(el.id) + '"]') : null);
          if (lEl) label = extractLabelTextExcluding(lEl, el);
        } catch (e) {}
      }
    }
    if (!label) {
      const aria = el.getAttribute && el.getAttribute('aria-label');
      if (aria) label = aria;
    }
    if (!label && el.getAttribute && el.getAttribute('aria-labelledby')) {
      const ids = el.getAttribute('aria-labelledby').split(/\s+/);
      const parts = [];
      for (let i = 0; i < ids.length; i++) {
        const n = (scope.getElementById ? scope.getElementById(ids[i]) : null) || doc.getElementById(ids[i]);
        if (n) {
          const nt = extractLabelTextExcluding(n, el);
          if (nt) parts.push(nt);
        }
      }
      label = parts.join(' ').trim();
    }
    if (!label && el.closest && isLabelableTag(tag)) {
      const wrap = el.closest('label');
      if (wrap) label = extractLabelTextExcluding(wrap, el);
    }
    if (!label && el.getAttribute) {
      label = el.getAttribute('placeholder') || el.getAttribute('title') || '';
    }
    return String(label).replace(/\s+/g, ' ').trim();
  };

  const getLabelFor = (el, root, labelMap) => getLabelForRaw(el, root, labelMap).slice(0, 120);

  const getElText = (el) => {
    if (!el) return '';
    if (isSensitiveInput(el)) {
      const safe = (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title'))) || '';
      return String(safe).replace(/\s+/g, ' ').trim();
    }
    const tag = (el.tagName || '').toUpperCase();
    const t = (el.type || '').toLowerCase();
    if (tag === 'LABEL') {
      return extractLabelTextExcluding(el, null);
    }
    if (tag === 'INPUT' && (t === 'checkbox' || t === 'radio')) {
      return getLabelForRaw(el) || String((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title'))) || '').replace(/\s+/g, ' ').trim();
    }
    if (tag === 'SELECT') {
      return getLabelForRaw(el) || String((el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title'))) || '').replace(/\s+/g, ' ').trim();
    }
    if (tag === 'INPUT' && t === 'image') {
      const imgTxt = (el.getAttribute && (el.getAttribute('alt') || el.getAttribute('aria-label') || el.getAttribute('title'))) || el.value || '';
      return String(imgTxt).replace(/\s+/g, ' ').trim();
    }
    const raw = (el.innerText || el.value || (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('alt'))) || el.textContent || '');
    return String(raw).replace(/\s+/g, ' ').trim();
  };

  // H1: Walk the full composed event ancestor chain (following assignedSlot, parentElement, and shadow host;
  // up to 1024 levels) AND label.control targets, using FULL untruncated labels/text.
  const checkSubmitGuard = (el, allowSubmit) => {
    if (allowSubmit === true || !el) return null;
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
        let checkThis = (cur === el || cur === queue[qi]);
        if (!checkThis && cur.matches) {
          try { checkThis = cur.matches(ACTIVATABLE_ANCESTOR_SEL); } catch (e) {}
        }
        if (checkThis) {
          const fullTxt = getElText(cur);
          const fullAssoc = getLabelForRaw(cur);
          const altTxt = (cur.getAttribute && cur.getAttribute('alt')) || '';
          const typeAttr = (cur.getAttribute && (cur.getAttribute('type') || '').toLowerCase()) || '';
          const explicitSubmit = (typeAttr === 'submit' || typeAttr === 'image');
          const isFormSubmit = Boolean((tag === 'BUTTON' || tag === 'INPUT') && (cur.type === 'submit' || cur.type === 'image') && (cur.form || cur.hasAttribute('form')));
          if (explicitSubmit || isFormSubmit ||
              matchesSubmitGuard(fullTxt) ||
              matchesSubmitGuard(fullAssoc) ||
              matchesSubmitGuard(altTxt)) {
            return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', label: (fullTxt || fullAssoc || altTxt || typeAttr || tag).slice(0, 100) };
          }
        }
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

  const firePointerClick = (el) => {
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    try { el.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (e) {}
    const rect = el.getBoundingClientRect ? el.getBoundingClientRect() : { left: 0, top: 0, width: 0, height: 0 };
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const common = { bubbles: true, cancelable: true, composed: true, view: win, clientX: cx, clientY: cy, button: 0, buttons: 1 };
    if (typeof win.PointerEvent === 'function') {
      el.dispatchEvent(new win.PointerEvent('pointerover', common));
      el.dispatchEvent(new win.PointerEvent('pointerdown', common));
    }
    el.dispatchEvent(new win.MouseEvent('mouseover', common));
    el.dispatchEvent(new win.MouseEvent('mousedown', common));
    try { if (typeof el.focus === 'function') el.focus(); } catch (e) {}
    const upOpts = Object.assign({}, common, { buttons: 0 });
    if (typeof win.PointerEvent === 'function') {
      el.dispatchEvent(new win.PointerEvent('pointerup', upOpts));
    }
    el.dispatchEvent(new win.MouseEvent('mouseup', upOpts));
    if (typeof el.click === 'function') {
      el.click();
    } else {
      el.dispatchEvent(new win.MouseEvent('click', upOpts));
    }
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

  const setNativeValue = (el, val, allowSubmit) => {
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const strVal = String(val);
    const cmView = findCm6View(el);
    if (cmView) {
      cmView.dispatch({ changes: { from: 0, to: cmView.state.doc.length, insert: strVal } });
      const sensCm = isSensitiveInput(el);
      return { mode: 'cm6', value: sensCm ? '[REDACTED]' : cmView.state.doc.toString().slice(0, 80), redacted: sensCm || undefined, length: cmView.state.doc.length };
    }
    if (isContentEditableEl(el)) {
      try { el.focus(); } catch (e) {}
      let usedExec = false;
      try {
        const sel = win.getSelection();
        const range = doc.createRange();
        range.selectNodeContents(el);
        sel.removeAllRanges();
        sel.addRange(range);
        if (typeof doc.execCommand === 'function') {
          usedExec = doc.execCommand('insertText', false, strVal);
        }
      } catch (e) {}
      if (!usedExec) {
        el.textContent = strVal;
        el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
      }
      el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
      const got = el.innerText || el.textContent || '';
      const sensCe = isSensitiveInput(el);
      return { mode: 'contenteditable', value: sensCe ? '[REDACTED]' : got.slice(0, 80), redacted: sensCe || undefined, length: got.length };
    }
    if (el.tagName === 'SELECT') {
      const selGuard = checkSubmitGuard(el, allowSubmit === true);
      if (selGuard) return selGuard;
      const hit = findSelectOption(el, strVal);
      if (!hit) {
        const curText = el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0].text : '';
        return { ok: false, error: 'OPTION_NOT_FOUND', mode: 'select', wanted: strVal, value: el.value, label: curText, matched: false, length: (el.value || '').length };
      }
      const optLabel = getOptionAttrLabel(hit.opt);
      const optText = String(hit.opt.text || '').trim();
      const optVal = String(hit.opt.value || '').trim();
      if (allowSubmit !== true && (
          matchesSubmitGuard(optLabel) ||
          matchesSubmitGuard(optText) ||
          matchesSubmitGuard(optVal)
      )) {
        return { ok: false, blocked: true, reason: 'SUBMIT_GUARD', mode: 'select', label: (optLabel || optText || optVal).slice(0, 100), matched: false };
      }
      // Set exact selectedIndex so duplicate option.value attributes NEVER pick the wrong option!
      const idxSetter = Object.getOwnPropertyDescriptor(win.HTMLSelectElement.prototype, 'selectedIndex')?.set;
      if (idxSetter) idxSetter.call(el, hit.idx);
      else el.selectedIndex = hit.idx;
      el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
      el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
      const selOpt = el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0] : null;
      const selText = selOpt ? getOptionDisplayLabel(selOpt) : '';
      return { mode: 'select', value: el.value, label: selText, selectedIndex: el.selectedIndex, matched: true, length: (el.value || '').length };
    }
    const proto = el.tagName === 'TEXTAREA'
      ? win.HTMLTextAreaElement.prototype
      : win.HTMLInputElement.prototype;
    const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
    if (setter) setter.call(el, strVal);
    else el.value = strVal;
    el.dispatchEvent(new win.Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new win.Event('change', { bubbles: true, composed: true }));
    el.dispatchEvent(new win.Event('blur', { bubbles: true, composed: true }));
    const sens = isSensitiveInput(el);
    return { mode: 'input', value: sens ? '[REDACTED]' : (el.value || '').slice(0, 80), redacted: sens || undefined, length: (el.value || '').length };
  };

  const findControlDeep = (key, allowHidden) => {
    if (typeof key !== 'string' || key.trim().length === 0) {
      return { ok: false, error: 'EMPTY_KEY' };
    }
    if (isRefSpec(key)) return resolveRef(key);
    if (key.startsWith('css:')) {
      const el = queryDeep(key.slice(4));
      return el ? { ok: true, el } : { ok: false, error: 'MISSING' };
    }
    const esc = CSS.escape(key);
    let el = document.getElementById(key) || queryDeep('#' + esc) || queryDeep('[name="' + esc + '"]');
    if (el) return { ok: true, el };
    if (key === 'file' || key === 'resume' || key === 'cv') {
      el = queryDeep('input[type="file"]');
      if (el) return { ok: true, el };
    }
    el = queryDeep('[aria-label="' + esc + '"]') || queryDeep('[placeholder="' + esc + '"]');
    if (el) return { ok: true, el };
    const needle = key.toLowerCase();
    const candidates = queryAllDeepMeta('input, textarea, select, ' + CONTENTEDITABLE_SEL + ', [role="combobox"], [role="textbox"]');
    for (let i = 0; i < candidates.length; i++) {
      const c = candidates[i];
      if (!allowHidden && c.el.type !== 'file' && !isVisible(c.el)) continue;
      const lbl = getLabelFor(c.el, c.root).toLowerCase();
      if (lbl && (lbl === needle || lbl.includes(needle))) {
        return { ok: true, el: c.el };
      }
    }
    if (/[[\].#>:()]/.test(key)) {
      const cssEl = queryDeep(key);
      if (cssEl) return { ok: true, el: cssEl };
    }
    return { ok: false, error: 'MISSING' };
  };

  const INTERACTIVE_ROLES = Object.create(null);
  INTERACTIVE_ROLES.button = 1;
  INTERACTIVE_ROLES.link = 1;
  INTERACTIVE_ROLES.tab = 1;
  INTERACTIVE_ROLES.menuitem = 1;
  INTERACTIVE_ROLES.checkbox = 1;
  INTERACTIVE_ROLES.radio = 1;
  INTERACTIVE_ROLES.switch = 1;
  INTERACTIVE_ROLES.combobox = 1;
  INTERACTIVE_ROLES.textbox = 1;

  // Fast O(1) check replacing CSS el.matches(INTERACTIVE_SEL) on every DOM node (~10x faster on large DOMs)
  const isInteractiveEl = (el) => {
    const tag = el.tagName;
    if (tag === 'BUTTON' || tag === 'TEXTAREA' || tag === 'SELECT') return true;
    if (tag === 'A') return el.hasAttribute('href');
    if (tag === 'INPUT') return (el.type || '').toLowerCase() !== 'hidden';
    const role = el.getAttribute && el.getAttribute('role');
    if (role && INTERACTIVE_ROLES[role]) return true;
    if (el.hasAttribute && el.hasAttribute('contenteditable')) return isContentEditableEl(el);
    return false;
  };

  // H7: Redact sensitive contenteditable values (including plaintext-only and 1-char values) by DOM traversal.
  // Accepts optional preScannedSensNodes from snapshot()/read() single-pass walk to avoid a second full-DOM walk.
  const extractRedactedBodyText = (preScannedSensNodes) => {
    if (!document.body) return '';
    let sensNodes;
    if (preScannedSensNodes) {
      sensNodes = preScannedSensNodes;
    } else {
      sensNodes = [];
      walkElements(document, (el) => {
        if ((el.isContentEditable || (el.hasAttribute && el.hasAttribute('contenteditable'))) &&
            isContentEditableEl(el) && isSensitiveInput(el)) {
          sensNodes.push(el);
        }
        return true;
      }, 0, { inShadow: false, inFrame: false });
    }
    if (sensNodes.length === 0) {
      return (document.body.innerText || document.body.textContent || '').replace(/\n{3,}/g, '\n\n').trim();
    }
    const isSensNode = (node) => {
      for (let i = 0; i < sensNodes.length; i++) {
        if (sensNodes[i] === node) return true;
      }
      return false;
    };
    const BLOCK_TAGS = /^(ADDRESS|ARTICLE|ASIDE|BLOCKQUOTE|BR|DD|DIV|DL|DT|FIELDSET|FIGCAPTION|FIGURE|FOOTER|FORM|H1|H2|H3|H4|H5|H6|HEADER|HR|LI|MAIN|NAV|OL|P|PRE|SECTION|TABLE|TR|UL)$/;
    const chunks = [];
    const walkText = (node) => {
      if (!node) return;
      if (node.nodeType === 3) {
        if (node.nodeValue) chunks.push(node.nodeValue);
        return;
      }
      if (node.nodeType !== 1) return;
      const tag = (node.tagName || '').toUpperCase();
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE' ||
          tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'OPTION') return;
      if (node.hidden) return;
      try {
        const st = window.getComputedStyle && window.getComputedStyle(node);
        if (st && (st.display === 'none' || st.visibility === 'hidden')) return;
      } catch (e) {}
      if (isSensNode(node)) {
        const hasVal = ((node.innerText || node.textContent || '').trim()).length > 0;
        if (hasVal) chunks.push('[REDACTED]');
        if (BLOCK_TAGS.test(tag)) chunks.push('\n');
        return;
      }
      if (tag === 'BR') {
        chunks.push('\n');
        return;
      }
      const kids = node.childNodes;
      for (let i = 0; i < kids.length; i++) walkText(kids[i]);
      if (BLOCK_TAGS.test(tag)) chunks.push('\n');
    };
    walkText(document.body);
    return chunks.join('').replace(/[ \t]+\n/g, '\n').replace(/\n[ \t]+/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
  };

  const compactQuote = (s) => '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\s+/g, ' ').trim() + '"';

  const compactHref = (href) => {
    if (!href) return '';
    try {
      const orig = location.origin;
      if (orig && orig !== 'null' && href.startsWith(orig + '/')) {
        return href.slice(orig.length);
      }
    } catch (e) {}
    return href;
  };

  const formatRefCompact = (e) => {
    let s = e.ref + ' ' + e.role;
    if (e.type && e.type !== e.role && e.type !== 'text') s += '(' + e.type + ')';
    if (e.id) s += '#' + e.id;
    if (e.name && e.name !== e.id) s += '[name=' + e.name + ']';
    const primary = e.text || e.label || '';
    if (primary) s += ' ' + compactQuote(primary);
    if (e.label && e.text && e.label !== e.text) s += ' lbl=' + compactQuote(e.label);
    if (e.href) s += ' ' + compactHref(e.href);
    if (e.checked === true) s += ' [x]';
    else if (e.checked === false) s += ' [ ]';
    else if (e.checked === 'mixed') s += ' [-]';
    if (e.value !== undefined && e.value !== '') s += ' val=' + compactQuote(e.value);
    if (e.options && e.options.length > 0) s += ' opts=[' + e.options.join('|') + ']';
    if (e.required) s += ' req';
    if (e.disabled) s += ' dis';
    if (e.inShadow) s += ' shadow';
    if (e.inFrame) s += ' frame';
    return s;
  };

  const computeTextLineDiff = (prevText, curText, maxText) => {
    if (prevText === curText) return { changed: false, diffText: '' };
    const pLines = prevText ? prevText.split('\n') : [];
    const cLines = curText ? curText.split('\n') : [];
    const pSet = Object.create(null);
    for (let i = 0; i < pLines.length; i++) pSet[pLines[i]] = (pSet[pLines[i]] || 0) + 1;
    const added = [];
    for (let i = 0; i < cLines.length; i++) {
      const ln = cLines[i];
      if (pSet[ln] > 0) { pSet[ln]--; }
      else if (ln.trim()) { added.push(ln); }
    }
    const joined = added.join('\n');
    if (joined.length > 0 && joined.length < curText.length * 0.7) {
      return { changed: true, diffText: joined.slice(0, maxText) };
    }
    return { changed: true, diffText: curText.slice(0, maxText) };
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
    old.checked !== cur.checked ||
    Boolean(old.disabled) !== Boolean(cur.disabled) ||
    Boolean(old.required) !== Boolean(cur.required) ||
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
    const maxText = Number(o.maxText || 4000);
    const maxRefs = Number(o.maxRefs || 150);
    const interactiveOnly = Boolean(o.interactiveOnly);
    const wantDiff = Boolean(o.diff);
    const wantCompact = Boolean(o.compact);
    const prevStore = window.__sctlRefs || null;
    const prevGen = (prevStore && prevStore.gen) ? prevStore.gen : 0;
    const reuseRefs = Boolean(wantDiff && prevStore && prevStore.doc === document && prevStore.byEl);
    let refSeq = Number(window.__sctlRefSeq || 0);
    const store = { gen: prevGen + 1, doc: document, byId: Object.create(null), byEl: typeof WeakMap === 'function' ? new WeakMap() : null };
    const refs = [];
    const crossOriginFrames = [];
    const sensCeNodes = [];
    const labelMap = new Map();
    const deferredLabelRefs = [];
    let truncatedRefs = false;

    const recordLabelFor = (labelEl, root) => {
      const f = labelEl.htmlFor || (labelEl.getAttribute && labelEl.getAttribute('for'));
      if (!f) return;
      let m = labelMap.get(root);
      if (!m) { m = Object.create(null); labelMap.set(root, m); }
      if (!m[f]) m[f] = labelEl;
    };

    walkElements(document, (el, meta, root) => {
      const tagUpper = el.tagName;
      if (tagUpper === 'LABEL') {
        recordLabelFor(el, root);
      }
      if (!interactiveOnly && (el.isContentEditable || (el.hasAttribute && el.hasAttribute('contenteditable'))) &&
          isContentEditableEl(el) && isSensitiveInput(el)) {
        sensCeNodes.push(el);
      }
      if (truncatedRefs) return true; // keep walking for crossOriginFrames & sensCeNodes without touching layout!
      if (!isInteractiveEl(el)) return true;
      const tag = tagUpper.toLowerCase();
      const isFile = tag === 'input' && el.type === 'file';
      if (!isFile && !isVisible(el)) return true;
      if (refs.length >= maxRefs) {
        truncatedRefs = true;
        return true;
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
      const role = (el.getAttribute && el.getAttribute('role'))
        || (tag === 'a' ? 'link' : tag === 'button' ? 'button' : tag === 'select' ? 'combobox' : tag === 'textarea' ? 'textbox' : (el.type || tag));
      const text = (tag === 'input' || tag === 'textarea' || tag === 'select')
        ? ''
        : getElText(el).slice(0, 90);
      const label = getLabelFor(el, root, labelMap).slice(0, 90);
      const entry = { ref: refId, role, tag };
      if (el.type && tag === 'input') entry.type = el.type;
      if (text) entry.text = text;
      if (label && label !== text) entry.label = label;
      if (el.id) {
        entry.id = el.id;
        // If a <label for="id"> appears AFTER this control in DOM order, patch label after walk finishes (0 extra queries!)
        if (!label && isLabelableTag(tagUpper)) deferredLabelRefs.push({ entry, el, root, text });
      }
      if (el.name) entry.name = el.name;
      if (tag === 'a' && el.href) entry.href = el.href;
      if (tag === 'input' && (el.type === 'checkbox' || el.type === 'radio')) {
        entry.checked = Boolean(el.checked);
      } else if (role === 'checkbox' || role === 'radio' || role === 'switch') {
        const ac = el.getAttribute && el.getAttribute('aria-checked');
        if (ac === 'true') entry.checked = true;
        else if (ac === 'false') entry.checked = false;
        else if (ac === 'mixed') entry.checked = 'mixed';
      } else if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        if (el.type === 'file') {
          const fl = toList(el.files || []);
          if (fl.length) entry.value = fl.map(f => f.name + ' (' + f.size + 'B)').join(', ');
        } else if (el.value) {
          entry.value = isSensitiveInput(el) ? '[REDACTED]' : String(el.value).slice(0, 100);
        }
      } else if (isContentEditableEl(el)) {
        const cv = (el.innerText || el.textContent || '').trim();
        if (cv) entry.value = isSensitiveInput(el) ? '[REDACTED]' : cv.slice(0, 100);
      }
      if (tag === 'select' && el.options) {
        const optsList = [];
        for (let oi = 0; oi < el.options.length && optsList.length < 25; oi++) {
          optsList.push((getOptionDisplayLabel(el.options[oi]) || el.options[oi].value || '').trim().slice(0, 60));
        }
        entry.options = optsList;
      }
      if (el.disabled || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) entry.disabled = true;
      if (el.required || (el.getAttribute && el.getAttribute('aria-required') === 'true')) entry.required = true;
      if (meta.inShadow) entry.inShadow = true;
      if (meta.inFrame) entry.inFrame = true;
      refs.push(entry);
      return true;
    }, 0, { inShadow: false, inFrame: false }, (iframeEl) => {
      if (crossOriginFrames.length >= 20 || !isVisible(iframeEl)) return;
      const r = iframeEl.getBoundingClientRect();
      const off = frameOffsetFor(iframeEl);
      crossOriginFrames.push({
        src: (iframeEl.getAttribute('src') || '').slice(0, 200),
        title: (iframeEl.title || '').slice(0, 80),
        name: (iframeEl.name || '').slice(0, 60),
        id: iframeEl.id || '',
        rect: { x: Math.round(r.left + off.ox), y: Math.round(r.top + off.oy), width: Math.round(r.width), height: Math.round(r.height) },
      });
    });

    // Resolve any forward-referenced <label for="id"> discovered later in DOM order (O(1) map lookup!)
    for (let i = 0; i < deferredLabelRefs.length; i++) {
      const d = deferredLabelRefs[i];
      const lbl = getLabelFor(d.el, d.root, labelMap).slice(0, 90);
      if (lbl && lbl !== d.text) d.entry.label = lbl;
      if (d.entry.value && d.entry.value !== '[REDACTED]' && lbl && SENSITIVE_FIELD_RE.test(lbl)) {
        d.entry.value = '[REDACTED]';
      }
    }

    window.__sctlRefSeq = refSeq;
    window.__sctlRefs = store;

    const fullText = interactiveOnly ? '' : extractRedactedBodyText(sensCeNodes);
    const slicedText = interactiveOnly ? '' : fullText.slice(0, maxText);
    const textTruncated = !interactiveOnly && fullText.length > maxText;
    const fullTextHash = interactiveOnly ? '' : fnv1a(fullText);
    const framesSig = JSON.stringify(crossOriginFrames);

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
    const sameOpts = Boolean(prevSnap && prevSnap.maxRefs === maxRefs && prevSnap.byRef && Array.isArray(prevSnap.refIds));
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
      title: document.title,
      gen: store.gen,
      maxRefs,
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
      const titleChanged = prevSnap.title !== document.title;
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
        if (!anyChange) {
          lines.push('# DIFF ' + document.title + ' | ' + location.href + ' [gen=' + store.gen + truncFlags + '] unchanged');
        } else {
          lines.push('# DIFF ' + document.title + ' | ' + location.href + ' [gen=' + store.gen + ' +' + addedRefs.length + ' ~' + changedRefs.length + ' -' + removedRefs.length + truncFlags + ']');
          for (let i = 0; i < addedRefs.length; i++) lines.push('+ ' + formatRefCompact(addedRefs[i]));
          for (let i = 0; i < changedRefs.length; i++) {
            const c = changedRefs[i];
            let ln = '~ ' + formatRefCompact(c);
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
        return JSON.stringify({
          ok: true,
          url: location.href,
          title: document.title,
          snapshotGen: store.gen,
          diff: true,
          changed: anyChange,
          compact: lines.join('\n'),
        });
      }

      const diffOut = {
        ok: true,
        url: location.href,
        title: document.title,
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
      return JSON.stringify(diffOut);
    }

    if (wantCompact) {
      const lines = ['# ' + document.title + ' | ' + location.href + ' [gen=' + store.gen + ' refs=' + refs.length + truncFlags + ']'];
      for (let i = 0; i < refs.length; i++) {
        lines.push(formatRefCompact(refs[i]));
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
      return JSON.stringify({
        ok: true,
        url: location.href,
        title: document.title,
        snapshotGen: store.gen,
        refCount: refs.length,
        compact: lines.join('\n'),
      });
    }

    const out = {
      ok: true,
      url: location.href,
      title: document.title,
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
    return JSON.stringify(out);
  };

  const read = (opts) => {
    const o = opts || {};
    const maxChars = Number(o.max || 12000);
    const includeLinks = Boolean(o.links);
    const includeForms = Boolean(o.forms);
    const includeButtons = Boolean(o.buttons);
    const out = {
      ok: true,
      url: location.href,
      title: document.title,
      readyState: document.readyState,
      textLength: 0,
      text: '',
      truncated: false,
    };
    let sensCeNodes = null;
    if (includeLinks || includeButtons || includeForms) {
      const links = includeLinks ? [] : null;
      const buttons = includeButtons ? [] : null;
      const forms = includeForms ? [] : null;
      const labelMap = includeForms ? new Map() : null;
      const deferredForms = [];
      sensCeNodes = [];
      walkElements(document, (el, meta, root) => {
        const tag = el.tagName;
        if (labelMap && tag === 'LABEL') {
          const f = el.htmlFor || (el.getAttribute && el.getAttribute('for'));
          if (f) {
            let m = labelMap.get(root);
            if (!m) { m = Object.create(null); labelMap.set(root, m); }
            if (!m[f]) m[f] = el;
          }
        }
        if ((el.isContentEditable || (el.hasAttribute && el.hasAttribute('contenteditable'))) &&
            isContentEditableEl(el) && isSensitiveInput(el)) {
          sensCeNodes.push(el);
        }
        if (links && links.length < 120 && tag === 'A' && el.hasAttribute('href')) {
          const t = (el.innerText || el.getAttribute('aria-label') || '').trim().slice(0, 80);
          if (t || el.href) links.push({ text: t, href: el.href });
        }
        if (buttons && buttons.length < 100) {
          const role = el.getAttribute && el.getAttribute('role');
          if (tag === 'BUTTON' || role === 'button' || role === 'tab' || (tag === 'INPUT' && (el.type === 'submit' || el.type === 'button'))) {
            if (isVisible(el)) {
              const t = (el.innerText || el.value || el.getAttribute('aria-label') || '').trim().slice(0, 80);
              if (t) {
                buttons.push({
                  tag,
                  type: el.type || '',
                  id: el.id || '',
                  text: t,
                  disabled: Boolean(el.disabled || el.getAttribute('aria-disabled') === 'true'),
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
            value: el.type === 'file' ? fileVal : (isSensitiveInput(el) ? (el.value ? '[REDACTED]' : '') : (el.value || '').slice(0, 120)),
          };
          if (!label && el.id) deferredForms.push({ entry: formEntry, el, root });
          forms.push(formEntry);
        }
        return true;
      }, 0, { inShadow: false, inFrame: false });
      for (let i = 0; i < deferredForms.length; i++) {
        const df = deferredForms[i];
        const lbl = getLabelFor(df.el, df.root, labelMap);
        if (lbl) {
          df.entry.label = lbl;
          if (df.entry.value && df.entry.value !== '[REDACTED]' && SENSITIVE_FIELD_RE.test(lbl)) {
            df.entry.value = '[REDACTED]';
          }
        }
      }
      if (links) out.links = links;
      if (buttons) out.buttons = buttons;
      if (forms) out.forms = forms;
    }
    const text = extractRedactedBodyText(sensCeNodes);
    out.textLength = text.length;
    out.text = text.slice(0, maxChars);
    out.truncated = text.length > maxChars;
    return JSON.stringify(out);
  };

  const click = (query, isCss, allowSubmit, fallbackQuery, fallbackIsCss, opts) => {
    const o = opts || {};
    const literalText = Boolean(o.literalText);
    const strict = Boolean(o.strict);
    const findTargets = (q, css) => {
      if (!q) return { matches: [] };
      if (isRefSpec(q)) {
        const r = resolveRef(q);
        if (!r.ok) return { refError: r.error, matches: [] };
        return { matches: [r.el] };
      }
      if (css) return { matches: queryAllDeep(q) };
      const re = compileMatcher(q, literalText);
      const qLower = String(q).trim().toLowerCase();
      const matchSelector = (sel, preferInnermost) => {
        const nl = queryAllDeep(sel);
        const exact = [];
        const partial = [];
        for (let i = 0; i < nl.length; i++) {
          const e = nl[i];
          if (!isVisible(e)) continue;
          const txt = getElText(e);
          if (!txt) continue;
          if (txt.toLowerCase() === qLower) exact.push(e);
          else if (re.test(txt)) partial.push(e);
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
        const ex = filterInnermost(exact);
        const pt = filterInnermost(partial);
        if (strict) {
          return ex.length > 0 && pt.length === 0 ? ex : ex.concat(pt);
        }
        return ex.length > 0 ? ex.concat(pt) : pt;
      };
      let hits = matchSelector(
        'button, a, [role="button"], [role="tab"], [role="menuitem"], [role="option"], [role="link"], [role="checkbox"], [role="radio"], [role="switch"], [role="treeitem"], summary, label, input[type="button"], input[type="submit"]',
        false
      );
      if (hits.length === 0) {
        hits = matchSelector(
          '[role="row"], [role="gridcell"], [role="listitem"], [tabindex]:not([tabindex="-1"]), [onclick], [jsaction]',
          true
        );
      }
      return { matches: hits };
    };
    let usedFallback = false;
    let res = findTargets(query, isCss);
    if (res.refError) return JSON.stringify({ ok: false, error: res.refError, query });
    if (res.matches.length === 0 && fallbackQuery) {
      const fb = findTargets(fallbackQuery, fallbackIsCss);
      if (fb.refError) return JSON.stringify({ ok: false, error: fb.refError, query: fallbackQuery });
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
      return JSON.stringify(nf);
    }
    if (strict && res.matches.length > 1) {
      const previews = [];
      for (let i = 0; i < res.matches.length && i < 10; i++) {
        previews.push({ tag: res.matches[i].tagName, id: res.matches[i].id || '', text: getElText(res.matches[i]).slice(0, 80) });
      }
      return JSON.stringify({ ok: false, ambiguous: true, error: 'AMBIGUOUS', query, count: res.matches.length, matches: previews });
    }
    const el = res.matches[0];
    const label = getElText(el).slice(0, 100);
    const guard = checkSubmitGuard(el, allowSubmit === true);
    if (guard) return JSON.stringify(guard);
    firePointerClick(el);
    return JSON.stringify({
      ok: true,
      clicked: label,
      tag: el.tagName,
      url: location.href,
      usedFallback,
      matchCount: res.matches.length,
    });
  };

  const fill = (values, files, checks, allowSubmit) => {
    const allow = allowSubmit === true;
    const vals = values || {};
    const fileMap = files || {};
    const chkList = checks || [];
    let allOk = true;
    let anyBlocked = false;
    const filled = {};
    for (const [key, val] of Object.entries(vals)) {
      const found = findControlDeep(key, false);
      if (!found.ok) { filled[key] = { ok: false, error: found.error || 'MISSING' }; allOk = false; continue; }
      const info = setNativeValue(found.el, val, allow);
      const entry = Object.assign({ ok: info.ok !== false }, info);
      if (!entry.ok) {
        allOk = false;
        if (entry.blocked) anyBlocked = true;
      }
      filled[key] = entry;
    }
    const attached = {};
    for (const [key, info] of Object.entries(fileMap)) {
      const found = findControlDeep(key, true);
      const el = found.ok ? found.el : null;
      if (!el || el.type !== 'file') { attached[key] = { ok: false, error: found.ok ? 'MISSING_FILE_INPUT' : (found.error || 'MISSING_FILE_INPUT') }; allOk = false; continue; }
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
      attached[key] = { ok: true, count: el.files.length, name: el.files[0]?.name || '', size: el.files[0]?.size || 0 };
    }
    const checked = {};
    for (let i = 0; i < chkList.length; i++) {
      const key = chkList[i];
      const found = findControlDeep(key, false);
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
      if (el.disabled || (el.getAttribute && el.getAttribute('aria-disabled') === 'true')) {
        const isNativeChk = el.tagName === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
        checked[key] = { ok: false, error: 'DISABLED', checked: isNativeChk ? Boolean(el.checked) : Boolean(el.getAttribute && el.getAttribute('aria-checked') === 'true') };
        allOk = false;
        continue;
      }
      // M5: Native <input type=checkbox|radio> checks ONLY el.checked (never fooled by stale aria-checked="true"!)
      const isNativeChk = el.tagName === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio');
      const currentlyChecked = isNativeChk ? Boolean(el.checked) : Boolean(el.getAttribute && el.getAttribute('aria-checked') === 'true');
      if (!currentlyChecked) firePointerClick(el);
      const finalChecked = isNativeChk ? Boolean(el.checked) : Boolean(el.getAttribute && el.getAttribute('aria-checked') === 'true');
      if (!finalChecked) {
        checked[key] = { ok: false, error: 'CHECK_FAILED', checked: false };
        allOk = false;
      } else {
        checked[key] = { ok: true, checked: true };
      }
    }
    const out = { ok: allOk, url: location.href, filled, attached, checked };
    if (anyBlocked) { out.blocked = true; out.reason = 'SUBMIT_GUARD'; }
    return JSON.stringify(out);
  };

  const collectOptionsFromContainer = (container) => {
    const out = [];
    if (!container || !isVisible(container)) return out;
    walkElements(container, (el) => {
      try {
        if (el.matches && el.matches('[role="option"], [role="menuitemradio"], [role="menuitem"]') && isVisible(el)) {
          out.push(el);
        }
      } catch (e) {}
      return true;
    }, 0, { inShadow: false, inFrame: false });
    return out;
  };

  const resolveScopedOptionCandidates = (combo) => {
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
            const sub = collectOptionsFromContainer(node);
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
          if (el !== combo && el.matches && el.matches('[role="listbox"], [role="menu"]') && isVisible(el)) {
            localBoxes.push(el);
          }
        } catch (e) {}
        return true;
      }, 0, { inShadow: false, inFrame: false });
      if (localBoxes.length === 1) {
        return { scoped: true, opts: collectOptionsFromContainer(localBoxes[0]) };
      }
    }
    // 3. Global fallback ONLY when unambiguous (at most 1 visible listbox/menu in the page)
    const allBoxes = queryAllDeep('[role="listbox"], [role="menu"]');
    const visBoxes = [];
    for (let i = 0; i < allBoxes.length; i++) {
      if (isVisible(allBoxes[i])) visBoxes.push(allBoxes[i]);
    }
    if (visBoxes.length > 1) {
      return { ambiguous: true, count: visBoxes.length, opts: [] };
    }
    if (visBoxes.length === 1) {
      return { scoped: false, opts: collectOptionsFromContainer(visBoxes[0]) };
    }
    const looseOpts = queryAllDeep('[role="option"], [role="menuitemradio"], [role="menuitem"]');
    const visLoose = [];
    for (let i = 0; i < looseOpts.length; i++) {
      if (isVisible(looseOpts[i])) visLoose.push(looseOpts[i]);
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
        return JSON.stringify({ ok: false, pending: false, error: 'STALE_COMBO', target: spec, wanted: targetVal });
      }
      combo = c;
    } else if (window.__sctlActiveCombo && window.__sctlActiveCombo.isConnected) {
      combo = window.__sctlActiveCombo;
    }
    const cand = resolveScopedOptionCandidates(combo);
    if (cand.ambiguous) {
      return JSON.stringify({ ok: false, pending: false, error: 'AMBIGUOUS_LISTBOX', target: spec, wanted: targetVal, visibleListboxes: cand.count });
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
      return JSON.stringify({ ok: false, pending: true, error: 'OPTION_NOT_FOUND', target: spec, wanted: targetVal, visibleOptions: visibleCount, comboToken: comboToken || undefined });
    }
    const guard = checkSubmitGuard(best, allowSubmit === true);
    if (guard) return JSON.stringify(guard);
    const chosenText = getElText(best).slice(0, 100);
    firePointerClick(best);
    if (comboToken && map) delete map[comboToken];
    return JSON.stringify({ ok: true, mode: 'aria-combobox', target: spec, chosen: chosenText, url: location.href });
  };

  const select = (spec, isCss, valueOrLabel, allowSubmit) => {
    const targetVal = String(valueOrLabel);
    const found = isCss ? (queryDeep(spec) ? { ok: true, el: queryDeep(spec) } : { ok: false, error: 'MISSING' }) : findControlDeep(spec, false);
    if (!found.ok) return JSON.stringify({ ok: false, error: found.error || 'MISSING', target: spec });
    const el = found.el;
    const guard = checkSubmitGuard(el, allowSubmit === true);
    if (guard) return JSON.stringify(guard);
    if (el.tagName === 'SELECT') {
      const res = setNativeValue(el, targetVal, allowSubmit === true);
      if (res.blocked) return JSON.stringify(res);
      if (!res.matched) {
        return JSON.stringify({ ok: false, error: 'OPTION_NOT_FOUND', target: spec, wanted: targetVal, current: res.value });
      }
      return JSON.stringify(Object.assign({ ok: true, target: spec, url: location.href }, res));
    }
    // M4: Per-invocation comboToken prevents concurrent select() calls from clobbering each other's listbox scope
    window.__sctlComboSeq = Number(window.__sctlComboSeq || 0) + 1;
    const comboToken = 'c' + window.__sctlComboSeq;
    if (!window.__sctlCombos) window.__sctlCombos = Object.create(null);
    window.__sctlCombos[comboToken] = el;
    window.__sctlActiveCombo = el;
    firePointerClick(el);
    return pickOption(spec, targetVal, allowSubmit, comboToken);
  };

  const press = (key, selector, modifiers, allowSubmit) => {
    const m = modifiers || {};
    const k = String(key);
    let el = null;
    if (selector) {
      if (isRefSpec(selector)) {
        const r = resolveRef(selector);
        if (!r.ok) return JSON.stringify({ ok: false, error: r.error, selector });
        el = r.el;
      } else {
        el = queryDeep(selector);
        if (!el) return JSON.stringify({ ok: false, error: 'NOT_FOUND', selector });
      }
      try { if (typeof el.focus === 'function') el.focus(); } catch (e) {}
    } else {
      el = document.activeElement || document.body;
    }
    if (!el) return JSON.stringify({ ok: false, error: 'NO_ACTIVE_ELEMENT' });
    if ((k === 'Enter' || k === ' ' || k === 'Space' || k === 'Spacebar') && allowSubmit !== true) {
      const guard = checkSubmitGuard(el, false);
      if (guard) return JSON.stringify(guard);
    }
    const doc = el.ownerDocument || document;
    const win = doc.defaultView || window;
    const codeMap = {
      Enter: ['Enter', 13], Escape: ['Escape', 27], Tab: ['Tab', 9],
      Backspace: ['Backspace', 8], Delete: ['Delete', 46],
      ArrowUp: ['ArrowUp', 38], ArrowDown: ['ArrowDown', 40],
      ArrowLeft: ['ArrowLeft', 37], ArrowRight: ['ArrowRight', 39],
      ' ': ['Space', 32], Space: ['Space', 32],
    };
    const mapped = codeMap[k] || [k.length === 1 ? ('Key' + k.toUpperCase()) : k, k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0];
    const actualKey = k === 'Space' ? ' ' : k;
    const evOpts = {
      key: actualKey, code: mapped[0], keyCode: mapped[1], which: mapped[1],
      bubbles: true, cancelable: true, composed: true,
      metaKey: Boolean(m.meta), ctrlKey: Boolean(m.ctrl), altKey: Boolean(m.alt), shiftKey: Boolean(m.shift),
      view: win,
    };
    el.dispatchEvent(new win.KeyboardEvent('keydown', evOpts));
    if (actualKey.length === 1 || actualKey === 'Enter') {
      el.dispatchEvent(new win.KeyboardEvent('keypress', evOpts));
    }
    el.dispatchEvent(new win.KeyboardEvent('keyup', evOpts));
    return JSON.stringify({ ok: true, key: actualKey, code: mapped[0], tag: el.tagName, id: el.id || '', url: location.href });
  };

  const scroll = (targetSpec, px) => {
    const target = String(targetSpec || 'down');
    const dist = Number(px || 600);
    if (target === 'top') window.scrollTo({ top: 0, behavior: 'instant' });
    else if (target === 'bottom') window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' });
    else if (target === 'down') window.scrollBy({ top: dist, behavior: 'instant' });
    else if (target === 'up') window.scrollBy({ top: -dist, behavior: 'instant' });
    else {
      let el = null;
      if (isRefSpec(target)) {
        const r = resolveRef(target);
        if (!r.ok) return JSON.stringify({ ok: false, error: r.error, target });
        el = r.el;
      } else {
        const sel = target.startsWith('css:') ? target.slice(4) : target;
        el = queryDeep(sel);
        if (!el) return JSON.stringify({ ok: false, error: 'NOT_FOUND', target });
      }
      el.scrollIntoView({ behavior: 'instant', block: 'center' });
    }
    const maxY = Math.max(0, (document.documentElement.scrollHeight || 0) - window.innerHeight);
    return JSON.stringify({ ok: true, target, scrollX: Math.round(window.scrollX), scrollY: Math.round(window.scrollY), maxScrollY: Math.round(maxY) });
  };

  const upload = (selector, info) => {
    const sel = selector || 'input[type="file"]';
    let el = null;
    if (isRefSpec(sel)) {
      const r = resolveRef(sel);
      if (!r.ok) return JSON.stringify({ ok: false, error: r.error, selector: sel });
      el = r.el;
    } else {
      el = queryDeep(sel);
    }
    if (!el || el.type !== 'file') return JSON.stringify({ ok: false, error: 'MISSING_FILE_INPUT', selector: sel });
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
    return JSON.stringify({
      ok: true, url: location.href, count: el.files.length,
      name: el.files[0]?.name || '', size: el.files[0]?.size || 0,
    });
  };

  const runDomBatch = (steps, allowSubmit) => {
    const receipt = [];
    for (let i = 0; i < steps.length; i++) {
      const s = steps[i];
      const op = s.op;
      const stepIdx = s._stepIdx !== undefined ? s._stepIdx : i;
      if (op === 'read') {
        const r = JSON.parse(read({ max: s.max || 12000, links: s.links, forms: s.forms, buttons: s.buttons }));
        receipt.push(Object.assign({ step: stepIdx, op, ok: true }, r));
      } else if (op === 'snapshot') {
        const r = JSON.parse(snapshot({
          maxText: s.maxText || 4000,
          maxRefs: s.maxRefs || 150,
          interactiveOnly: Boolean(s.interactiveOnly),
          diff: Boolean(s.diff),
          compact: Boolean(s.compact),
        }));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
      } else if (op === 'click') {
        const r = JSON.parse(click(
          s.ref || s.query || s.text || s.selector || '',
          Boolean(s.css || (s.selector && !s.ref)),
          Boolean(allowSubmit === true && s.allowSubmit === true),
          s.fallback || '',
          Boolean(s.fallbackCss),
          { literalText: Boolean(s.literalText), strict: Boolean(s.strict) }
        ));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        if (!r.ok) {
          return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: (r.blocked || r.ambiguous) ? 4 : 3, receipt });
        }
      } else if (op === 'fill') {
        const r = JSON.parse(fill(s.values || {}, s._filesData || {}, s.checks || [], Boolean(allowSubmit === true && s.allowSubmit === true)));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        if (!r.ok) {
          return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: r.blocked ? 4 : 3, receipt });
        }
      } else if (op === 'press') {
        const r = JSON.parse(press(s.key, s.ref || s.selector || '', s.modifiers || {}, Boolean(allowSubmit === true && s.allowSubmit === true)));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        if (!r.ok) {
          return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: r.blocked ? 4 : 3, receipt });
        }
      } else if (op === 'scroll') {
        const r = JSON.parse(scroll(s.ref || s.target || s.dir || 'down', s.px || 600));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        if (!r.ok) {
          return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: 3, receipt });
        }
      } else if (op === 'upload') {
        const r = JSON.parse(upload(s.ref || s.selector || 'input[type="file"]', s._fileData));
        receipt.push(Object.assign({ step: stepIdx, op }, r));
        if (!r.ok) {
          return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: 3, receipt });
        }
      } else {
        return JSON.stringify({ ok: false, failedStep: stepIdx, exitCode: 1, error: 'Unsupported coalesced op: ' + op, receipt });
      }
    }
    return JSON.stringify({ ok: true, coalesced: steps.length, receipt });
  };

  const resolveTargetForOs = (query, isCss, literalText, strict) => {
    if (!query) return { ok: false, error: 'NOT_FOUND', query };
    if (isRefSpec(query)) {
      const r = resolveRef(query);
      if (!r.ok) return { ok: false, error: r.error, query };
      return { ok: true, el: r.el, matchCount: 1 };
    }
    if (isCss) {
      const hits = queryAllDeep(query);
      if (hits.length === 0) return { ok: false, error: 'NOT_FOUND', query };
      if (strict && hits.length > 1) return { ok: false, ambiguous: true, error: 'AMBIGUOUS', query, count: hits.length };
      return { ok: true, el: hits[0], matchCount: hits.length };
    }
    const re = compileMatcher(query, literalText);
    const qLower = String(query).trim().toLowerCase();
    const nl = queryAllDeep('button, a, input, textarea, select, [role="button"], [role="tab"], [role="menuitem"], [role="option"], [role="link"], label, [draggable="true"]');
    const exact = [];
    const partial = [];
    for (let i = 0; i < nl.length; i++) {
      const e = nl[i];
      if (!isVisible(e)) continue;
      const txt = getElText(e);
      if (!txt) continue;
      if (txt.toLowerCase() === qLower) exact.push(e);
      else if (re.test(txt)) partial.push(e);
    }
    const matches = strict
      ? (exact.length > 0 && partial.length === 0 ? exact : exact.concat(partial))
      : (exact.length > 0 ? exact.concat(partial) : partial);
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
    const res = resolveTargetForOs(query, isCss, Boolean(o.literalText), Boolean(o.strict));
    if (!res.ok) return JSON.stringify(res);
    const el = res.el;
    const label = getElText(el).slice(0, 100);
    if (o.checkSubmit) {
      const guard = checkSubmitGuard(el, allowSubmit === true);
      if (guard) return JSON.stringify(guard);
    }
    if (o.focus) {
      try { if (typeof el.focus === 'function') el.focus(); } catch (e) {}
    }
    const vr = measureViewportRect(el, true);
    if (!vr.inViewport) {
      return JSON.stringify({ ok: false, error: 'OUT_OF_VIEWPORT', label, tag: el.tagName, vx: vr.vx, vy: vr.vy, innerW: vr.innerW, innerH: vr.innerH });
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
            return JSON.stringify({ ok: false, error: 'OBSCURED', label, tag: el.tagName, hitTag: pHit.tagName, hitId: pHit.id || '' });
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
          return JSON.stringify({ ok: false, error: 'OBSCURED', label, tag: el.tagName, hitTag: hit.tagName, hitId: hit.id || '' });
        }
        if (hit && o.checkSubmit) {
          const hitGuard = checkSubmitGuard(hit, allowSubmit === true);
          if (hitGuard) return JSON.stringify(hitGuard);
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
            if (innerGuard) return JSON.stringify(innerGuard);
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
    return JSON.stringify(Object.assign({ ok: true, label, tag: el.tagName, focused, matchCount: res.matchCount }, vr));
  };

  const locatePairForOs = (fromQuery, toQuery, isCss) => {
    const r1 = resolveTargetForOs(fromQuery, isCss, false, false);
    if (!r1.ok) return JSON.stringify({ ok: false, error: r1.error || 'NOT_FOUND', which: 'from', query: fromQuery });
    const r2 = resolveTargetForOs(toQuery, isCss, false, false);
    if (!r2.ok) return JSON.stringify({ ok: false, error: r2.error || 'NOT_FOUND', which: 'to', query: toQuery });
    // Scroll source into view first, then only scroll target if off-screen, then measure BOTH at final scroll
    try { r1.el.scrollIntoView({ behavior: 'instant', block: 'center', inline: 'center' }); } catch (e) {}
    const preTo = measureViewportRect(r2.el, false);
    if (!preTo.inViewport) {
      try { r2.el.scrollIntoView({ behavior: 'instant', block: 'nearest', inline: 'nearest' }); } catch (e) {}
    }
    const fromRect = measureViewportRect(r1.el, false);
    const toRect = measureViewportRect(r2.el, false);
    if (!fromRect.inViewport || !toRect.inViewport) {
      return JSON.stringify({ ok: false, error: 'OUT_OF_VIEWPORT', from: fromRect, to: toRect });
    }
    return JSON.stringify({ ok: true, from: fromRect, to: toRect });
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
        return out.slice(0, maxBytes);
      }
      const txt = await cloned.text();
      return txt.slice(0, maxBytes);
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
        return JSON.stringify({ ok: true, recording: true, alreadyActive: true, max: maxEntries, count: stCur.entries.length });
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
                if (!this.responseType || this.responseType === 'text') rec.bodyPreview = String(this.responseText || '').slice(0, 4096);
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
      return JSON.stringify({ ok: true, recording: true, max: maxEntries, captureBodies });
    }

    const st = window.__sctlNet;
    if (act === 'stop') {
      if (!st || !st.active) return JSON.stringify({ ok: true, recording: false, stopped: false });
      st.active = false;
      if (st.origFetch && window.fetch === st.wrappedFetch) window.fetch = st.origFetch;
      if (st.origXhrOpen && XMLHttpRequest.prototype.open === st.wrappedXhrOpen) XMLHttpRequest.prototype.open = st.origXhrOpen;
      if (st.origXhrSend && XMLHttpRequest.prototype.send === st.wrappedXhrSend) XMLHttpRequest.prototype.send = st.origXhrSend;
      return JSON.stringify({ ok: true, recording: false, stopped: true, count: st.entries.length });
    }
    if (act === 'clear') {
      if (st) { st.entries.length = 0; st.dropped = 0; }
      return JSON.stringify({ ok: true, cleared: true, recording: Boolean(st && st.active) });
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
      return JSON.stringify(res);
    }
    return JSON.stringify({ ok: false, error: 'Unknown net action: ' + act });
  };

  const scrollInfo = () => JSON.stringify({
    scrollY: Math.round(window.scrollY),
    maxScrollY: Math.max(0, Math.round((document.documentElement.scrollHeight || 0) - window.innerHeight)),
    innerH: Math.round(window.innerHeight),
    innerW: Math.round(window.innerWidth),
    scrollH: Math.round(document.documentElement.scrollHeight || window.innerHeight),
    dpr: window.devicePixelRatio || 1,
  });

  window.__sctl = { v: 7, build: WANTED_BUILD, snapshot, read, click, fill, select, pickOption, press, scroll, upload, runDomBatch, locateForOs, locatePairForOs, net, scrollInfo };
  return 'ok';
})();
