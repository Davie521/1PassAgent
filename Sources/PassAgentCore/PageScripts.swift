import Foundation

/// The two scripts that run in the login page. They report states and input names, never page text or
/// values, because OpenCLI keeps results for a while.
enum PageScripts {
    private static func call(_ script: String, _ configuration: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: configuration)
        return "(\(script))(\(String(decoding: data, as: UTF8.self)))"
    }

    private static let checks = #"""
      const shown = (el) => {
        const box = el.getBoundingClientRect();
        if (box.width < 2 || box.height < 2 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
        for (let at = el; at; at = at.parentElement || (at.getRootNode() || {}).host) {
          const style = getComputedStyle(at);
          if (style.display === 'none' || Number(style.opacity) < 0.05) return false;
        }
        return getComputedStyle(el).visibility === 'visible';
      };
      const challengeField = (el) =>
        (el.autocomplete.split(/\s+/).includes('one-time-code') ||
         /^(?:otp|totp|otp[-_]?code|totp[-_]?code|one[-_]?time[-_]?code)$/i.test(el.name) ||
         /^(?:otp|totp|otp[-_]?code|totp[-_]?code|one[-_]?time[-_]?code)$/i.test(el.id));
      const otp = (el) => ['text', 'tel', 'password'].includes(el.type) && challengeField(el);
      const action = (el) => {
        const form = el.form;
        if (!form) return location.origin;
        try {
          const raw = form.getAttribute('action');
          const dest = raw ? new URL(raw, document.baseURI) : new URL(location.href);
          if (!/^https?:$/.test(dest.protocol) || dest.username || dest.password) return 'invalid';
          for (const button of form.getRootNode().querySelectorAll('[formaction]')) {
            if (button.form !== form) continue;
            const alternate = button.getAttribute('formaction');
            if ((alternate ? new URL(alternate, document.baseURI) : new URL(location.href)).origin !== dest.origin) return 'invalid';
          }
          return dest.origin;
        } catch { return 'invalid'; }
      };
    """#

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
      \#(checks)
      // Some pages keep an input read-only until it gets focus, so that is decided while filling.
      const usable = inputs.filter((el) => shown(el) && !el.disabled);
      const passwords = usable.filter((el) => el.type === 'password' && !otp(el));
      const texts = usable.filter((el) => ['text', 'email', 'tel'].includes(el.type) && !otp(el));
      const about = (el) => [el.autocomplete, el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' ');
      const named = (el) => /user|login|account|e-?mail|phone|mobile|账号|帐号|账户|用户|邮箱|手机/i.test(about(el));
      const fills = (el, word) => (el.autocomplete || '').split(/\s+/).includes(word);

      // The expected name must stand alone, so "zhang@x.com" is not found inside "wangzhang@x.com".
      let account = 'unchecked', accountStillMatches = () => true;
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
        const identify = () => {
          const labels = [...document.querySelectorAll(c.accountSelector)].filter(shown);
          if (!labels.length) return 'absent';
          return labels.every((el) => says(tidy(el.innerText || el.value))) ? 'match' : 'mismatch';
        };
        try { account = identify(); }
        catch { return reply({ state: 'bad-selector', slot: 'account' }); }
        accountStillMatches = () => identify() === account;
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
        if (c.slots.includes('otp')) {
          const codes = usable.filter((el) => otp(el) && !el.readOnly && !el.value &&
            !el.matches(':disabled') && (el.maxLength < 0 || el.maxLength >= 6));
          choose('otp', codes, codes);
        }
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
      if (chosen.length) {
        const dest = action(chosen[0]);
        if (chosen.some((el) => el.form !== chosen[0].form || action(el) !== dest)) sendsTo = 'invalid';
        else if (dest !== c.site) sendsTo = dest;
      }
      const challenge = inputs.some((el) => challengeField(el) && shown(el));
      // Only a dedicated login may submit. Keep the original form, button and full
      // destination in this document, and recheck them after synchronous page handlers.
      const submission = () => {
        const form = chosen[0]?.form;
        if (!form || window !== window.top || location.protocol !== 'https:' ||
            form.getRootNode() !== document || !HTMLFormElement.prototype.requestSubmit) return null;
        const target = (detached = false) => {
          if ((!form.isConnected && !detached) || form.getAttribute('method')?.toLowerCase() !== 'post' ||
              !['', '_self'].includes((form.getAttribute('target') || '').toLowerCase()) ||
              document.querySelector('base[target]') || form.hasAttribute('novalidate')) return null;
          const raw = form.getAttribute('action');
          const dest = raw ? new URL(raw, document.baseURI) : new URL(location.href);
          if (dest.origin !== c.site || dest.username || dest.password) return null;
          const controls = [...(detached ? form : document).querySelectorAll('button,input,select,textarea')].filter(el => el.form === form);
          const submits = controls.filter(el => ['submit','image'].includes(el.type));
          const button = submits[0];
          if (submits.length !== 1 || button.type !== 'submit' || !form.contains(button) ||
              (!detached && !shown(button)) || button.matches(':disabled,[aria-disabled="true"]') || button.closest('[inert]') ||
              ['formaction','formmethod','formtarget','formenctype','formnovalidate'].some(k => button.hasAttribute(k))) return null;
          if (chosen.some(el => !form.contains(el) || (el.readOnly && el !== found.username) || el.closest('[inert]'))) return null;
          const users = controls.filter(el => el.localName === 'input' && !challengeField(el) &&
            (el.type === 'email' || (['text','tel','hidden'].includes(el.type) && named(el))));
          const username = found.username || users[0];
          if (users.some(el => el !== username) || (username && username !== found.username && !username.value)) return null;
          if (controls.some(el => !chosen.includes(el) && el !== button && el !== username && !el.disabled &&
              !['hidden','button','checkbox'].includes(el.type))) return null;
          const label = (button.localName === 'button' ? button.innerText : button.value)
            .trim().replace(/\s+/g,' ').replace(/\s*[→›»]$/, '');
          const allowed = found.otp ? /^(验证|验证并登录|确认登录|verify|verify and sign in|verify code|sign in)$/i :
            found.password ? /^(登录|登陆|安全登录|登录并继续|log in|login|sign in|sign-in)$/i :
            /^(下一步|继续|next|continue)$/i;
          if (!allowed.test(label)) return null;
          const context = [location.pathname, dest.pathname, form.id, form.getAttribute('name'),
            button.name, button.value, button.getAttribute('aria-label'), form.innerText,
            ...[...document.querySelectorAll('h1,h2')].filter(shown).map(el => el.innerText)].join(' ');
          if (/注册|开户|改密|重置|找回密码|修改密码|支付|交易|转账|付款|提现|注销|恢复码|备用码|register|sign[-_ ]?up|recover|reset|checkout|payment|transfer|withdraw|change[-_ ]?password/i.test(context)) return null;
          if (found.otp) {
            const cue = [context, found.otp.name, found.otp.id, found.otp.placeholder, found.otp.getAttribute('aria-label')].join(' ');
            if (!/验证器|身份验证应用|认证器|令牌应用|authenticator|totp/i.test(cue) ||
                /短信|邮件|邮箱验证码|备份码|手机验证码|sms|text message|email code|backup code/i.test(cue)) return null;
          }
          return { button, href: dest.href, label, username, key: button.name, value: button.value };
        };
        const original = target();
        if (!original) return null;
        const valid = (detached = false) => {
          const current = target(detached);
          return current && original.button === current.button && original.href === current.href &&
            original.label === current.label && original.username === current.username &&
            original.key === current.key && original.value === current.value;
        };
        return Object.freeze({ form, button: original.button, username: original.username, valid });
      };
      let plan = null;
      if (c.submitLogin && !problems.length && !sendsTo) {
        try { plan = submission(); } catch { return reply({ state: 'unsafe-form' }); }
      }
      if (!problems.length && !sendsTo && c.markForFill && (!c.submitLogin || plan)) {
        const owner = chosen[0]?.form;
        const target = sendsTo || c.site;
        const valid = () => (!plan || plan.valid()) && accountStillMatches() && chosen.every((el) =>
          el.form === owner && action(el) === target && shown(el) && !el.matches(':disabled'));
        const key = location.href;
        Object.defineProperty(window, c.mark, { value: Object.freeze({ fields: Object.freeze(found), valid, key, plan }), configurable: true });
      }
      return reply({
        state: 'page', account, problems, sendsTo, slots: Object.keys(found), ready: !!plan,
        challenge: challenge && passwords.length === 0,
        hasForm: passwords.length > 0 || challenge || chosen.length > 0,
      });
    }
    """#, configuration) }

    /// Focus and input handlers can change the page synchronously, so recheck at each step.
    /// Only a previously inspected, explicitly authorized login may request a submission.
    static func fill(_ configuration: [String: Any]) throws -> String { try call(#"""
    (c) => {
      'use strict';
      const stop = (why, slot) => JSON.stringify({ state: 'stopped', why, slot });
      if (location.origin !== c.site) return stop('other-site');
      \#(checks)
      const mark = window[c.mark];
      if (!mark || mark.key !== location.href) return stop('page-changed');
      delete window[c.mark];
      const marked = mark.fields, plan = mark.plan;
      if (!!plan !== !!c.submitLogin) return stop('page-changed');
      const names = Object.keys(c.values);
      const fresh = () => !names.includes('otp') || (Date.now() >= c.from && Date.now() < c.until);
      const fits = (slot) => slot === 'otp' ? otp(marked[slot]) :
        !otp(marked[slot]) && (slot.endsWith('password') ? marked[slot].type === 'password' :
        ['text', 'email', 'tel'].includes(marked[slot].type));
      const userMatches = () => !plan?.username ||
        (plan.username === marked.username && !plan.username.value && !plan.username.readOnly) ||
        plan.username.value === (c.values.username || c.expectedUsername);
      const valid = () => mark.key === location.href && mark.valid() && userMatches() &&
        names.every((slot) => marked[slot].isConnected && !marked[slot].disabled);
      if (!fresh()) return stop('expired');
      for (const slot of names) {
        const el = marked[slot];
        if (!el || !el.isConnected || el.disabled || !el.getClientRects().length) return stop('field-changed', slot);
        if (!fits(slot)) return stop('field-type', slot);
        if (el.maxLength > 0 && c.values[slot].length > el.maxLength) return stop('too-long', slot);
      }
      if (!valid()) return stop('field-changed');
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
      let attempted = false, rejected = false;
      const observe = () => { attempted = true; };
      // Check before and after the page's form handlers. If the form was changed,
      // cancel its native default action instead of trusting the original probe.
      const enforce = (event) => {
        let safe = false;
        try {
          // A SPA may cancel the native submit and remove its form synchronously.
          // Only then may layout checks be skipped on bubble. Revalidate the original
          // controls, action, method, button and values even on the detached form.
          const replaced = event.eventPhase === Event.BUBBLING_PHASE && event.defaultPrevented &&
            !plan.form.isConnected && mark.key === location.href;
          safe = event.target === plan.form && (!event.submitter || event.submitter === plan.button) &&
            fresh() && (replaced ? plan.valid(true) && userMatches() : valid()) &&
            names.every(slot => fits(slot) && marked[slot].value === c.values[slot]);
        } finally {
          if (!safe) { rejected = true; event.preventDefault(); }
        }
      };
      const first = (event) => {
        if (attempted) { rejected = true; event.preventDefault(); }
        observe();
        enforce(event);
      };
      const submitted = () => rejected ? stop('uncertain') : JSON.stringify({ state: 'submitted' });
      const put = (el, value) => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, value);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        if (!attempted) el.dispatchEvent(new Event('change', { bubbles: true }));
      };
      // Clear only what was written here, never something the page had filled in.
      const written = [];
      const undo = (why, slot) => {
        if (attempted) return stop('uncertain', slot);
        for (const name of written) {
          // Do not trigger more input handlers on a failed automatic login.
          if (plan) Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(marked[name], '');
          else put(marked[name], '');
        }
        return stop(why, slot);
      };
      // A page can submit synchronously upon receiving the last digit. Never click as
      // a fallback. Only the caller's subsequent account check can establish success.
      if (plan) {
        window.addEventListener('submit', first, true);
        window.addEventListener('submit', enforce);
        window.addEventListener('formdata', observe, true);
      }
      try {
        for (const slot of names) {
          // A matching login name may already be in a read-only field. Never overwrite it.
          if (plan && slot === 'username' && marked[slot].value === c.values[slot]) continue;
          focus(marked[slot]);
          if (attempted) return stop('uncertain');
          if (!fits(slot)) return undo('field-type', slot);
          if (!fresh()) return undo('expired', slot);
          if (!valid() || (slot === 'otp' && marked[slot].value)) return undo('field-changed', slot);
          if (marked[slot].readOnly) return undo('field-changed', slot);
          written.push(slot);
          put(marked[slot], c.values[slot]);
          if (attempted) return names.every(key => marked[key].value === c.values[key]) ? submitted() : stop('uncertain');
          if (!valid()) return undo('field-changed', slot);
          if (!names.every(fits)) return undo('field-type', slot);
        }
        for (const slot of names) if (marked[slot].value !== c.values[slot]) return undo('rejected', slot);
        if (!plan) return JSON.stringify({ state: 'filled', slots: names });
        if (!fresh()) return undo('expired');
        if (!valid() || !names.every(fits)) return undo('field-changed');
        if (attempted) return stop('uncertain');
        HTMLFormElement.prototype.requestSubmit.call(plan.form, plan.button);
        return attempted ? submitted() : stop('uncertain');
      } finally {
        if (plan) {
          window.removeEventListener('submit', first, true);
          window.removeEventListener('submit', enforce);
          window.removeEventListener('formdata', observe, true);
        }
      }
    }
    """#, configuration) }
}
