import Foundation

/// The two scripts that run in the login page. They report states and input names, never page text or
/// values, because OpenCLI keeps results for a while.
enum PageScripts {
    private static func call(_ script: String, _ configuration: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: configuration)
        return "(\(script))(\(String(decoding: data, as: UTF8.self)))"
    }

    /// Looks at the page, picks the inputs and marks them. The mark disappears with the page.
    static func probe(_ configuration: [String: Any]) throws -> String { try call(#"""
    (c) => {
      'use strict';
      const reply = (value) => JSON.stringify(value);
      if (location.origin !== c.site) return reply({ state: 'other-site', origin: location.origin });

      const inputs = [];
      const walk = (root) => {
        for (const el of root.querySelectorAll('*')) {
          if (el.localName === 'input') inputs.push(el);
          if (el.shadowRoot) walk(el.shadowRoot);
        }
      };
      walk(document);
      const shown = (el) => {
        const box = el.getBoundingClientRect();
        if (box.width < 2 || box.height < 2 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
        for (let at = el; at; at = at.parentElement || (at.getRootNode() || {}).host) {
          const style = getComputedStyle(at);
          if (style.display === 'none' || Number(style.opacity) < 0.05) return false;
        }
        return getComputedStyle(el).visibility === 'visible';
      };
      // Some pages keep an input read-only until it gets focus, so that is decided while filling.
      const usable = inputs.filter((el) => shown(el) && !el.disabled);
      const passwords = usable.filter((el) => el.type === 'password');
      const texts = usable.filter((el) => ['text', 'email', 'tel'].includes(el.type));
      const about = (el) => [el.autocomplete, el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' ');
      const named = (el) => /user|login|account|e-?mail|phone|mobile|账号|帐号|账户|用户|邮箱|手机/i.test(about(el));
      const fills = (el, word) => (el.autocomplete || '').split(/\s+/).includes(word);

      // The expected name must stand alone, so "zhang@x.com" is not found inside "wangzhang@x.com".
      let account = 'unchecked';
      if (c.accountSelector) {
        const tidy = (text) => (text || '').replace(/\s+/g, ' ').trim().toLowerCase();
        const want = tidy(c.accountText);
        const joins = (char) => char !== undefined && /[\p{L}\p{N}.@_+-]/u.test(char);
        const says = (text) => {
          if (!want) return false;
          for (let at = text.indexOf(want); at >= 0; at = text.indexOf(want, at + 1)) {
            if (!joins(text[at - 1]) && !joins(text[at + want.length])) return true;
          }
          return false;
        };
        let labels;
        try { labels = [...document.querySelectorAll(c.accountSelector)].filter(shown); }
        catch { return reply({ state: 'bad-selector', slot: 'account' }); }
        account = !labels.length ? 'absent' : labels.some((el) => says(tidy(el.innerText || el.value))) ? 'match' : 'mismatch';
      }

      const found = {}, problems = [];
      const choose = (slot, pool, guesses) => {
        const selector = c.selectors[slot];
        let list = guesses;
        if (selector) {
          let all;
          try { all = [...document.querySelectorAll(selector)]; }
          catch { problems.push({ slot, why: 'bad-selector' }); return; }
          list = all.filter((el) => pool.includes(el));
          if (!list.length && all.length) {
            problems.push({ slot, why: all.some((el) => usable.includes(el)) ? 'wrong-type' : 'hidden' });
            return;
          }
        }
        if (list.length === 1) found[slot] = list[0];
        else problems.push({ slot, why: list.length ? 'ambiguous' : 'missing' });
      };
      const single = (list) => list.length > 1 ? list.filter(named) : list;
      const form = passwords.length ? passwords[0].form : null;
      const nearby = form ? texts.filter((el) => el.form === form) : texts;

      if (c.slots.includes('username')) choose('username', texts, passwords.length ? single(nearby) : texts.filter(named));
      if (c.slots.includes('email')) {
        choose('email', texts, texts.filter((el) => el.type === 'email' || /e-?mail|邮箱/i.test(about(el))));
      }
      if (c.form === 'login') {
        if (c.slots.includes('password')) choose('password', passwords, passwords.filter((el) => !fills(el, 'new-password')));
      } else {
        const fresh = passwords.filter((el) => fills(el, 'new-password'));
        const current = passwords.filter((el) => fills(el, 'current-password'));
        let plan = [];
        if (c.form === 'signup') {
          const list = fresh.length ? fresh : passwords;
          if (list.length === 1 || list.length === 2) plan = [undefined, ...list];
        } else if (fresh.length && fresh.length < 3 && current.length < 2) {
          plan = [current[0], ...fresh];
        } else if (!fresh.length && passwords.length === 3) {
          plan = passwords;
        }
        const guess = (el) => el ? [el] : [];
        const wants = (slot, el) => c.selectors[slot] || el;
        if (c.form === 'change' && wants('password', plan[0])) choose('password', passwords, guess(plan[0]));
        choose('new-password', passwords, guess(plan[1]));
        if (wants('confirm-password', plan[2])) choose('confirm-password', passwords, guess(plan[2]));
      }
      const chosen = Object.values(found);
      if (new Set(chosen).size !== chosen.length) problems.push({ slot: 'password', why: 'ambiguous' });

      let sendsTo = null;
      const owner = chosen.map((el) => el.form).find(Boolean);
      if (owner && owner.getAttribute('action')) {
        try { sendsTo = new URL(owner.getAttribute('action'), location.href).origin; } catch { sendsTo = 'invalid'; }
      }
      if (!problems.length) Object.defineProperty(window, c.mark, { value: Object.freeze(found), configurable: true });
      return reply({
        state: 'page', account, problems, sendsTo, slots: Object.keys(found),
        path: location.pathname + location.search, hasForm: passwords.length > 0 || Object.keys(found).length > 0,
      });
    }
    """#, configuration) }

    /// Checks everything again and fills in one go. The page cannot change between the check and the fill.
    /// It never submits.
    static func fill(_ configuration: [String: Any]) throws -> String { try call(#"""
    (c) => {
      'use strict';
      const stop = (why, slot) => JSON.stringify({ state: 'stopped', why, slot });
      if (location.origin !== c.site) return stop('other-site');
      if (location.pathname + location.search !== c.path) return stop('page-changed');
      const marked = window[c.mark];
      if (!marked) return stop('page-changed');
      const names = Object.keys(c.values);
      const secret = (slot) => slot.endsWith('password');
      const fits = (slot) => (marked[slot].type === 'password') === secret(slot);
      for (const slot of names) {
        const el = marked[slot];
        if (!el || !el.isConnected || el.disabled || !el.getClientRects().length) return stop('field-changed', slot);
        if (!fits(slot)) return stop('field-type', slot);
        if (el.maxLength > 0 && c.values[slot].length > el.maxLength) return stop('too-long', slot);
      }
      // A background tab delivers no focus events, yet pages use them to unlock or reveal an input.
      const focus = (el) => {
        let heard = false;
        const note = () => { heard = true; };
        el.addEventListener('focus', note, true);
        el.focus();
        el.removeEventListener('focus', note, true);
        if (heard) return;
        el.dispatchEvent(new FocusEvent('focus'));
        el.dispatchEvent(new FocusEvent('focusin', { bubbles: true }));
      };
      const put = (el, value) => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, value);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      // Clear only what was written here, never something the page had filled in.
      const written = [];
      const undo = (why, slot) => {
        for (const name of written) put(marked[name], '');
        return stop(why, slot);
      };
      for (const slot of names) {
        // Focus can switch a password to plain text, so look again before and after writing.
        focus(marked[slot]);
        if (!fits(slot)) return undo('field-type', slot);
        if (marked[slot].readOnly) return undo('field-changed', slot);
        written.push(slot);
        put(marked[slot], c.values[slot]);
        if (!names.every(fits)) return undo('field-type', slot);
      }
      for (const slot of names) if (marked[slot].value !== c.values[slot]) return undo('rejected', slot);
      delete window[c.mark];
      return JSON.stringify({ state: 'filled', slots: names });
    }
    """#, configuration) }
}
