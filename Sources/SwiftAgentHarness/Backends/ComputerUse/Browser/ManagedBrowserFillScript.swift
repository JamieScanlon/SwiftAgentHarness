import Foundation

/// Page scripts for fills, run in the harness's isolated world so the page's own scripts can't see them.
enum ManagedBrowserFillScript {
    struct Field: Decodable {
        var id: String
        var purpose: String?
        var inputType: String?
        var isSecure: Bool
        var label: String?
    }

    struct Outcome: Decodable {
        var outcome: String
        /// The fields whose value the page didn't keep.
        var failed: [String]?
    }

    struct Exposure: Decodable {
        /// Fields still holding a masked value.
        var masks: Int
        /// `[x, y, width, height]` in the viewport, for those the page isn't rendering obscured.
        var rects: [[Double]]
    }

    static let origin = "JSON.stringify(location.origin)"

    /// `(purpose, value) => string`: equal results mean the page kept the value, however it formatted it.
    static let normalize = #"""
    ((purpose, value) => {
      const v = String(value);
      if (!purpose) return v;
      const digits = v.replace(/\D/g, '');
      if (['cc-number', 'cc-csc', 'one-time-code'].includes(purpose) || purpose.startsWith('tel')) return digits || v.trim();
      if (purpose === 'cc-exp') {
        const iso = v.match(/^\s*(\d{4})-(\d{1,2})\s*$/);
        const plain = iso ? null : v.match(/^\s*(\d{1,2})\D*(\d{4}|\d{2})\s*$/);
        if (!iso && !plain) return v.trim();
        const month = iso ? iso[2] : plain[1], year = iso ? iso[1] : plain[2];
        return month.padStart(2, '0') + '/' + year.slice(-2);
      }
      if (purpose === 'cc-exp-month') return digits ? digits.padStart(2, '0') : v.trim();
      if (purpose === 'cc-exp-year') return digits ? digits.slice(-2) : v.trim();
      return v.replace(/\s+/g, ' ').trim();
    })
    """#

    private static let state = #"""
    (window.__sahFill || (window.__sahFill = (() => {
      const normalize = \#(normalize);
      const st = { next: 1, map: new Map(), expected: new Map(), masks: [], normalize };
      const textual = ['text', 'tel', 'email', 'search', 'url', 'number', 'password'];
      const key = el => [el.tagName, el.getAttribute('autocomplete'), el.getAttribute('name'), el.id].join('|');
      const holding = (m, el) => el.value !== '' && normalize(m.purpose, el.value) === m.value;
      const obscured = el => {
        if (el.tagName !== 'TEXTAREA' && !(el.tagName === 'INPUT' && textual.includes(el.type))) return false;
        const style = getComputedStyle(el).webkitTextSecurity;
        return el.type === 'password' || (!!style && style !== 'none');
      };
      const watch = (m, el) => {
        if (m.stop) m.stop();
        m.el = el;
        const input = () => { if (!holding(m, el)) st.release(m); };
        const observer = new MutationObserver(() => { if (!obscured(el)) m.uncovered = true; });
        observer.observe(el, { attributes: true, attributeFilter: ['style', 'class', 'type'] });
        el.addEventListener('input', input);
        m.stop = () => { observer.disconnect(); el.removeEventListener('input', input); };
      };
      st.release = m => {
        m.stop();
        m.el.style.removeProperty('-webkit-text-security');
        st.masks = st.masks.filter(other => other !== m);
      };
      st.cover = (el, purpose, value) => {
        st.masks.filter(m => m.el === el).forEach(st.release);
        el.style.setProperty('-webkit-text-security', 'disc', 'important');
        return { el, purpose, value: normalize(purpose, value), key: key(el), uncovered: false };
      };
      st.keep = m => { watch(m, m.el); st.masks.push(m); };
      st.holds = el => st.masks.some(m => (m.el === el || (!m.el.isConnected && key(el) === m.key)) && holding(m, el));
      st.exposures = () => {
        const rects = [];
        for (const m of [...st.masks]) {
          if (!m.el.isConnected) {
            // The page re-rendered the field: follow the element that took its place.
            const next = Array.from(document.querySelectorAll('input, textarea, select')).find(el => key(el) === m.key && holding(m, el));
            if (!next) continue;
            watch(m, next);
          } else if (!holding(m, m.el)) {
            st.release(m);
            continue;
          }
          if (m.uncovered || !obscured(m.el)) {
            const r = m.el.getBoundingClientRect();
            rects.push([r.x, r.y, r.width, r.height]);
          }
        }
        return { masks: st.masks.length, rects };
      };
      return st;
    })()))
    """#

    static let fields = #"""
    JSON.stringify((() => {
      const st = \#(state);
      st.map.clear();
      const skip = ['hidden', 'submit', 'button', 'checkbox', 'radio', 'file', 'image', 'reset', 'range', 'color'];
      const out = [];
      for (const el of document.querySelectorAll('input, textarea, select')) {
        const r = el.getBoundingClientRect();
        const cs = getComputedStyle(el);
        if (r.width < 1 || r.height < 1 || cs.visibility === 'hidden' || cs.display === 'none' || el.disabled || el.readOnly) continue;
        const type = (el.getAttribute('type') || (el.tagName === 'INPUT' ? 'text' : el.tagName.toLowerCase())).toLowerCase();
        if (skip.includes(type)) continue;
        const id = 'f' + (st.next++);
        st.map.set(id, el);
        const tokens = (el.getAttribute('autocomplete') || '').toLowerCase().trim().split(/\s+/).filter(Boolean);
        const labels = el.labels ? Array.from(el.labels).map(l => l.innerText).join(' ') : '';
        const label = (labels || el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('name') || el.id || '').trim().slice(0, 120);
        out.push({ id, purpose: tokens.length ? tokens[tokens.length - 1] : null, inputType: type, isSecure: type === 'password', label: label || null });
      }
      return out;
    })())
    """#

    /// Re-asserts the origin, then writes each value through the native setter and fires input and change events. A
    /// masked field is obscured before its value is written.
    static func write(_ writes: [FillWrite], origin: String) -> String {
        let payload = writes.map { write -> [String: Any] in
            ["id": write.fieldID, "value": write.value.utf8String ?? "", "mask": write.mask, "purpose": write.purpose ?? ""]
        }
        return #"""
        JSON.stringify((() => {
          const st = window.__sahFill;
          if (!st) return { outcome: 'fieldMissing' };
          if (location.origin !== \#(json([origin]))[0]) return { outcome: 'originChanged' };
          const writes = \#(json(payload));
          for (const w of writes) {
            const el = st.map.get(w.id);
            if (!el || !el.isConnected) return { outcome: 'fieldMissing' };
          }
          st.expected.clear();
          for (const w of writes) {
            const el = st.map.get(w.id);
            el.focus();
            const mask = w.mask ? st.cover(el, w.purpose, w.value) : null;
            const month = el.type === 'month' && st.normalize('cc-exp', w.value).match(/^(\d{2})\/(\d{2})$/);
            const value = month ? '20' + month[2] + '-' + month[1] : w.value;
            const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : (el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype);
            Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, value);
            if (mask) st.keep(mask);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            st.expected.set(w.id, w);
          }
          return { outcome: 'written' };
        })())
        """#
    }

    /// The page still holds every value, on the same origin.
    static func confirm(origin: String) -> String {
        #"""
        JSON.stringify((() => {
          const st = window.__sahFill;
          if (!st || location.origin !== \#(json([origin]))[0]) return { outcome: 'originChanged' };
          const failed = [];
          for (const [id, w] of st.expected) {
            const el = st.map.get(id);
            if (!el || !el.isConnected || st.normalize(w.purpose, el.value) !== st.normalize(w.purpose, w.value)) failed.push(id);
          }
          if (failed.length) return { outcome: 'reverted', failed };
          st.expected.clear();
          return { outcome: 'kept' };
        })())
        """#
    }

    /// Focuses a field and selects its contents, for typing over them.
    static func focus(_ fieldID: String, origin: String) -> String {
        #"""
        JSON.stringify((() => {
          const st = window.__sahFill;
          if (!st || location.origin !== \#(json([origin]))[0]) return { outcome: 'originChanged' };
          const el = st.map.get(\#(json([fieldID]))[0]);
          if (!el || !el.isConnected) return { outcome: 'fieldMissing' };
          el.focus();
          if (el.select) el.select();
          return { outcome: document.activeElement === el ? 'focused' : 'focusMoved' };
        })())
        """#
    }

    /// The field that was typed into still has focus.
    static func stillFocused(_ fieldID: String, origin: String) -> String {
        #"""
        JSON.stringify((() => {
          const st = window.__sahFill;
          if (!st || location.origin !== \#(json([origin]))[0]) return { outcome: 'originChanged' };
          const typedInto = st.map.get(\#(json([fieldID]))[0]);
          if (!typedInto || !typedInto.isConnected) return { outcome: 'fieldMissing' };
          return { outcome: document.activeElement === typedInto ? 'focused' : 'focusMoved' };
        })())
        """#
    }

    static let exposures = "JSON.stringify(window.__sahFill ? window.__sahFill.exposures() : { masks: 0, rects: [] })"

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }
}
