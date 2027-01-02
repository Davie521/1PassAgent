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

      const collect = (selector, root = document) => {
        const all = root.querySelectorAll('*');
        const hits = Array.from(selector === '*' ? all : root.querySelectorAll(selector));
        for (const el of all) {
          if (el.shadowRoot) hits.push(...collect(selector, el.shadowRoot));
        }
        return hits;
      };
      const inputs = collect('input');
      \#(checks)
      // Some pages keep an input read-only until it gets focus, so that is decided while filling.
      const usable = inputs.filter((el) => shown(el) && !el.disabled);
      const passwords = usable.filter((el) => el.type === 'password' && !otp(el));
      const texts = usable.filter((el) => ['text', 'email', 'tel'].includes(el.type) && !otp(el));
      const about = (el) => [el.autocomplete, el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' ');
      // Field selection uses loose hints. The same canonical identity keys
      // below apply to status text, control names, attributes and labels.
      const accountName = /user|login|logon|account|identifier|identity|mail|phone|mobile|(?:^|[^a-z])(?:uid|acct|handle|principal|tel)(?:$|[^a-z])|账号|帐号|账户|帐户|用户|登录名|邮箱|邮件|电话|手机/i;
      const identityKey = key => /^(?:(?:current|selected|active|signedin|loggedin|chosen|preselected|displayed|saved|authenticated|profile|login|auth|target|your|my|当前|已登录|已选(?:择)?|选中|正在使用的|目标|登录|登入|默认|所选|我的|您的)(?:登录|登入)?)?(?:who|username|userid|user|usermail|useremail|loginname|loginid|loginhint|logonname|account|accountname|accountid|accountemail|identifier|identity|email|emailaddress|mail|phone|phonenumber|mobile|mobilenumber|principal|uid|acct|tel|handle|登录名|登入名|登录id|[账帐][号户](?:名|id|名称|邮箱)?|用户(?:名|id|名称|邮箱)?|邮箱(?:地址)?|电子邮[件箱](?:地址)?|手机(?:号码?)?|电话(?:号码?)?)(?:value|label|text|display|name|marker)?$/i
        .test(String(key || '').normalize('NFKC').replace(/[\s_.:：\[\]-]/g, '')
          .replace(/^(?:your|my|the)(?=selected|chosen|active|current|saved|signedin|login|user|account|email|profile)/i, '')
          .replace(/^[您你我]的?/, '').replace(/(当前|登录|登入|已选|已选择|选中|使用|所选|目标|默认)的/g, '$1'));
      // URL parameters and data attributes carry values, while a CSS class
      // such as "login" may describe the whole page. Share one value-key grammar.
      const identityParameter = key => {
        const partMatches = part => identityKey(part) ||
          /^(?:(?:current|selected|active|saved|chosen|preferred|target|sso)?(?:login|logon|signin)(?:id|name|hint|value)?|upn|userprincipalname|preferredusername|preferredemail)$/i
            .test(part.replace(/[\s_-]/g, ''));
        const clean = String(key).normalize('NFKC').trim();
        return partMatches(clean) || clean.split(/[.\[\]:/\\]+/).filter(Boolean).some(partMatches);
      };
      const named = (el) => accountName.test(about(el));
      const fills = (el, word) => (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/).includes(word);
      const descriptor = text => identityKey(text) ||
        /^(?:(?:choose|select|pick|confirm|switch)\s+(?:(?:an?|the|your)\s+)?(?:account|user|profile|login)|(?:请)?(?:选择|切换|确认)(?:登录)?(?:[账帐][户号]|用户|身份))[:：]?$/i.test(text.trim()) ||
        /^(?:username|e-?mail|phone|用户名|邮箱|手机号)(?:\s*(?:or|\/|或)\s*(?:username|e-?mail|phone|用户名|邮箱|手机号))+$/i.test(text);
      const declaration = text => {
        const name = (text || '').replace(/[\s\u200b-\u200f\ufeff]+/g, ' ').trim();
        if (!name || descriptor(name)) return '';
        // Check explicit separators before whitespace in multi-word labels.
        const pair = name.match(/^(.{1,64}?)\s*(?:[:：=]|为|是|\bis\b)\s*(.+)$/i);
        if (pair && (descriptor(pair[1]) || accountName.test(pair[1]))) return pair[2].trim();
        const selected = name.match(/^(?:您|你|我)?(?:当前|现在|本次|正在|已选(?:择)?|已登录|选中|默认|所选)(?:使用|登录|登入|选择|选中|的|正在|已)*(?:[账帐][户号]|用户|登录名|邮箱|手机号)(?:名称|名|ID)?\s*(?:为|是|[:：=])\s*(.+)$/i);
        if (selected) return selected[1].trim();
        const session = name.match(/\b(?:authenticated|authenticating|authenticate|connected|connecting|connect|identified|identify|verified|verifying|recognized|recognised|browsing|acting|proceed(?:ing)?|accessing|working|session)\s+(?:as|for|with)(?:\s*[:：=]\s*|\s+)(.+)$/i);
        if (session) return session[1].trim();
        // The action may be preceded by a subject or a localized salutation.
        // Strip punctuation only after a fixed prompt suffix, never from
        // an account value (usernames may themselves end in punctuation).
        const prompt = name.replace(/(密码|登录|登入)(?:[，,、。 ]*(?:以便|以|来|后)(?:继续|登录|验证|完成|进入).*)$/, '$1')
          .replace(/((?:密码|登录|继续|登入|password))[\s:：。.!！?？,，*…]+$/i, '$1');
        const action = name.match(/\b(?:(?:signed|sign|logged|log|signing|logging)\s*(?:you\s+)?(?:in|on)\s*(?:as|with|for|to)|continu(?:e|ing)\s+(?:as|with)|using\s+(?:the\s+)?account|switch(?:ing)?\s+to|password\s+(?:for|of)|welcome\s+back,?)(?:\s*[:：=]\s*|\s+)(.+)$/i) ||
          prompt.match(/^(?:请)?(?:为|给)\s*(.+?)\s*(?:输入|填写|提供)(?:登录)?密码$/) ||
          name.match(/^(?:您|你|我)?(?:当前|现在|即将|正在|已|正|将要|将)(?:登录|登入|登陆)(?:到|为|的账号是|的账户是)?[\s:：]+(.+)$/) ||
          prompt.match(/(?:^|您|你|正在|将|请|已|现在)(?:以|使用|用|通过|选择)\s*(.+?)\s*(?:的身份)?(?:登录|继续|登入)$/) ||
          prompt.match(/^(?:(?:请)?(?:输入|填写|提供)\s*)?(.+?)\s*的(?:登录)?密码$/) ||
          prompt.match(/^(?:please\s+)?(?:enter\s+)?(.+?)['’]s\s+(?:login\s+)?password$/i);
        if (action && /^(?:您|你|我|当前|账户|账号|用户|本人)$/.test(action[1].trim())) return '';
        if (action) return action[1].trim();
        const prefix = name.slice(0, 64);
        for (let i = prefix.lastIndexOf(' '); i > 0; i = prefix.lastIndexOf(' ', i - 1)) {
          if (descriptor(prefix.slice(0, i))) return name.slice(i + 1).trim();
        }
        return '';
      };
      const referencedNames = (el, ref) => {
        const ids = (el.getAttribute(ref) || '').trim().split(/\s+/).filter(Boolean);
        const fragments = [], accessible = [];
        for (const id of ids) {
          const node = el.getRootNode().getElementById(id);
          if (!node) continue;
          const text = (node.textContent || '').trim();
          const label = node.getAttribute('aria-label') || node.getAttribute('alt') || text;
          fragments.push(text);
          accessible.push(label);
        }
        // Accessible names concatenate IDREFs in attribute order, including
        // referenced nodes hidden from normal visual inspection. Keep both
        // the aggregate and each component for independent vetoes.
        return new Set([...fragments, ...accessible, fragments.join(' '), accessible.join(' ')]);
      };
      const accessibleNames = el => {
        const names = ['aria-label', 'aria-description', 'aria-placeholder', 'aria-valuetext', 'title', 'alt', 'placeholder']
          .map(key => el.getAttribute(key));
        for (const ref of ['aria-labelledby','aria-describedby','aria-details']) {
          names.push(...referencedNames(el, ref));
        }
        return names.filter(Boolean);
      };
      const identifiesAccount = el => accessibleNames(el).some(name => descriptor(name) || declaration(name));
      // A rendered line break may separate the label, action or identity
      // into different DOM nodes. Check both complete and individual lines.
      const declarations = value => {
        const lines = String(value || '').split(/[\r\n\u2028\u2029]+/).map(s => s.trim()).filter(Boolean);
        const results = new Set();
        for (let i = 0; i < lines.length; ++i) {
          const single = declaration(lines[i]);
          if (single) results.add(single);
          else if (i + 1 < lines.length) {
            const joined = declaration(lines[i] + ' ' + lines[i + 1]);
            if (joined) results.add(joined);
          }
        }
        if (lines.length > 1 && !results.size) {
          const folded = declaration(lines.join(' '));
          if (folded) results.add(folded);
        }
        return results;
      };
      // An address in a login prompt can contradict the account even when
      // the surrounding text uses an unfamiliar phrasing. Never rely on it
      // alone as positive proof, or read the password field's value here.
      const addressesIn = text => String(text || '').match(/[\w.!#$%&'*+/=?^_|~-]+@[\w-]+(?:\.[\w-]+)*/g) || [];
      // Optional word breaks and inline markup may split a visible email.
      // Join only incomplete fragments on the same line. Preserve boundaries
      // between independent labels, controls, block elements and full emails.
      const inlineAddresses = el => {
        const result = [];
        let line = '';
        const flush = () => { result.push(...addressesIn(line)); line = ''; };
        for (const child of el.childNodes) {
          if (child.nodeType === Node.COMMENT_NODE || child.localName === 'wbr') continue;
          let part;
          if (child.nodeType === Node.TEXT_NODE) part = child.textContent;
          else if (child.nodeType === Node.ELEMENT_NODE &&
                   child.matches('span,strong,b,i,em,u,s,code,small,bdi,bdo,font,mark,abbr,a') &&
                   !child.querySelector('input,button,select,textarea,br') && shown(child) &&
                   getComputedStyle(child).display.startsWith('inline')) {
            part = child.innerText ?? child.textContent;
          } else { flush(); continue; }
          part = (part || '').replace(/[\u00ad\u200b\u2060\ufeff]/g, '');
          if (addressesIn(line).length && !/^[.-]/.test(part)) flush();
          if (line && addressesIn(part).length) flush();
          line += part;
        }
        flush();
        return result;
      };
      const switchAction = /(?:switch|change|choose|select|use)\s+(?:an? |another |different |other |the )?(?:account|user|profile)|(?:切换|选择|更换|改用|使用其他)(?:其他|另一|另一个|登录)?(?:[账帐][号户]|用户|身份)/ig;
      const neutralPasswordPrompt = text => /^(?:(?:请)?(?:输入|填写|提供)?(?:您|你|我)?的?(?:当前|登录|用户|账号|账户)?密码(?:以继续|后继续)?|(?:please\s+)?(?:enter\s+)?(?:your\s+)?(?:(?:current|login|account)\s+)?password(?:\s+for|\s+to continue)?|(?:显示|隐藏|忘记|找回|重置|更改)密码|(?:show|hide|forgot|reset|change)\s+(?:your\s+)?password|登录|login|sign in|必填|required|[*•●·]+)[\s.:：。!！?？*…]*$/i.test(text.trim());

      // Accessible names can contradict the submitted value even when a
      // control has no native label. They can veto a selection, but a label
      // alone must never authorize a password. Re-read references on focus.
      const dataAgrees = (el, expected) => {
        // A widget can expose its submitted selection through data attributes
        // regardless of its tag or whether its ARIA role is explicit.
        for (const attr of el.attributes) {
          if (!attr.name.startsWith('data-')) continue;
          const key = attr.name.slice(5);
          if (identityParameter(key) || /^(?:(?:selected|current|active)[_-]?)?value$/i.test(key)) {
            if (attr.value.trim() && attr.value.trim() !== expected) return false;
          }
        }
        return true;
      };
      const labelsAgree = (el, expected) => {
        if (!dataAgrees(el, expected)) return false;
        const hints = [];
        // Native labels and IDREF targets need not be descendants of the
        // field. Walk their metadata regardless of label visibility.
        const linked = new Set();
        const collectHints = node => {
          for (const key of ['aria-label','aria-valuetext','title','alt']) hints.push(node.getAttribute(key));
          if (node !== el) linked.add(node);
        };
        collectHints(el);
        for (const label of Array.from(el.labels || [])) {
          hints.push(label.textContent);
          collectHints(label);
        }
        for (const ref of ['aria-labelledby','aria-describedby','aria-details']) {
          hints.push(...referencedNames(el, ref));
          const ids = (el.getAttribute(ref) || '').trim().split(/\s+/).filter(Boolean);
          for (const id of ids) {
            const label = el.getRootNode().getElementById(id);
            if (!label) return false;
            hints.push(label.textContent);
            collectHints(label);
          }
        }
        for (const node of linked) {
          if (!dataAgrees(node, expected)) return false;
          for (const child of node.querySelectorAll('*')) {
            if (child.matches('option:not(:checked),[aria-selected=false],[aria-checked=false],[aria-pressed=false]')) continue;
            if (!dataAgrees(child, expected)) return false;
          }
        }
        return hints.every(raw => {
          const hint = (raw || '').trim();
          return !hint || hint === expected || descriptor(hint) || (expected && declaration(hint) === expected);
        });
      };

      // A selection is only a usable identity when both what the user sees
      // and the value the browser would submit identify the same account.
      // Apply this to explicit markers and inferred fields at every check.
      const ambiguousChoice = el => {
        if (el.localName === 'select') {
          if (el.selectedOptions.length !== 1 || !el.value.trim()) return true;
          const option = el.selectedOptions[0];
          return option.label.trim() !== el.value || (option.text.trim() && option.text.trim() !== el.value) ||
            !labelsAgree(option, el.value);
        }
        if (el.localName === 'input' && ['radio','checkbox'].includes(el.type)) {
          if (!el.checked || !el.hasAttribute('value') || !el.value.trim()) return true;
          return !labelsAgree(el, el.value);
        }
        if (el.localName === 'button' && identityKey(el.name) && !el.value.trim()) return true;
        return false;
      };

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
          // A caller-selected account control is authoritative even when hidden.
          // Hidden matches must not by themselves establish a signed-in session.
          const labels = collect(c.accountSelector).filter(el => shown(el) || passwords.length);
          if (!labels.length) return 'absent';
          return labels.every(el => {
            if (ambiguousChoice(el) || !labelsAgree(el, c.expectedUsername || c.accountText)) return false;
            const value = el.matches('input,select,textarea') ? el.value : el.innerText;
            return c.expectedUsername ? (value || '').trim() === c.expectedUsername : says(tidy(value));
          }) ? 'match' : 'mismatch';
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
      const embedded = c.embedded || c.aliyunFrame;
      // Keep the selected identity in the document. A password-only fill must
      // agree with any account already selected by the login form.
      let selectedUserMatches = () => true;
      if (!problems.length && found.password && c.form === 'login') {
        const owner = found.password.form;
        // A hidden field or account picker can supply the submitted identity.
        // Visibility determines what we may fill, never which identities to verify.
        const explicit = el => c.accountSelector && el.matches(c.accountSelector);
        const metadata = /^(?:(?:login|logon)[_.-]?(?:mode|type|url|token)|(?:(?:login|logon)[_.-]?)?(?:_?csrf(?:[_-]?token)?|_?xsrf(?:[_-]?token)?|authenticity_token|nonce|redirect(?:[_-]?(?:url|uri))?|return[_-]?url))$/i;
        const isIdentity = el => {
          if (el === found.password) return false;
          if (el === found.username || el === found.email || explicit(el)) return true;
          if (['radio','checkbox'].includes(el.type) && !el.checked) return false;
          if (['tel','email'].includes(el.type) || fills(el, 'username') || fills(el, 'email') || fills(el, 'tel')) return true;
          // A submitter can supply a username in the submitted data. Its
          // generic button caption alone is not a login name.
          if (el.localName === 'button' || ['submit','reset','image','button','file'].includes(el.type)) {
            return identifiesAccount(el) || !!(el.name && el.value) ||
              (accountName.test(el.name) && !/^(login|logon)$/i.test(el.name));
          }
          if (Array.from(el.labels || []).some(label => accountName.test(label.textContent))) return true;
          const labels = (el.getAttribute('aria-labelledby') || '').split(/\s+/);
          if (labels.some(id => id && accountName.test(el.getRootNode().getElementById(id)?.textContent || ''))) return true;
          // The absence of a familiar name is not evidence that a prefilled
          // value is unrelated to the account. Exclude only known form metadata.
          if (el.type === 'hidden' && metadata.test(el.name) &&
              (!el.id || metadata.test(el.id)) && !el.hasAttribute('aria-label') &&
              !el.hasAttribute('placeholder') && !el.hasAttribute('aria-labelledby')) return false;
          if (named(el)) return true;
          if (el.localName === 'select' && isLocalePicker(el)) return false;
          if (el.type === 'search' && /^(q|query|search)$/i.test(el.name) && !el.readOnly) return false;
          if (el.type === 'checkbox' && /^(remember[-_]?me|remember|stay[-_]?signed[-_]?in)$/i.test(el.name)) return false;
          if (el.localName === 'input' && challengeField(el)) return false;
          return !el.form || el.form === owner;
        };
        // Account indicators may be separate from the form or inside an
        // open shadow root. Collect all signals in one pass, including a
        // submitter's actual value, data attributes and rendered caption.
        const activeSelector = '[aria-selected="true" i],[aria-checked="true" i],[aria-pressed="true" i],[aria-current="true" i],[data-selected="true" i],[data-checked="true" i],[data-pressed="true" i]';
        const roleOf = el => (el.getAttribute('role') || '').trim().toLowerCase() ||
          (el.localName === 'fieldset' ? 'group' : el.matches('button,input[type=submit],input[type=button]') ? 'button' : '');
        const groupRoles = new Set(['listbox','radiogroup','combobox','tree','menu','tablist','group','grid']);
        const optionRoles = new Set(['option','radio','menuitemradio','menuitemcheckbox','treeitem','tab','row','gridcell','checkbox','switch','button']);
        const related = (el, attr) => (el.getAttribute(attr) || '').trim().split(/\s+/)
          .filter(Boolean).map(id => el.getRootNode().getElementById(id));
        const accountGroup = el => named(el) || identifiesAccount(el) || identityKey(el.getAttribute('name')) ||
          (el.localName === 'fieldset' && accountName.test(el.querySelector('legend')?.textContent || '')) ||
          identityKey(el.getAttribute('data-testid')) || Array.from(el.classList).some(identityKey) ||
          related(el,'aria-labelledby').some(label => label && accountName.test(label.textContent));
        // Authentik pairs locale codes with translated captions. Exclude only
        // its detached picker from the fallback for unknown prefilled fields.
        const isLocalePicker = el => {
          if (el.form || el.multiple || el.getRootNode().host?.localName !== 'ak-locale-select' ||
              (el.name && el.name !== 'locale') || (el.id && el.id !== 'locale-selector')) return false;
          const option = el.selectedOptions[0];
          return option && /^[a-z]{2,3}(?:[-_][a-z0-9]{2,8})*$/i.test(option.value) &&
            [el, option, ...el.labels].every(node => !accountGroup(node) && dataAgrees(node, ''));
        };
        // Never treat the label of a list as the selected identity. Resolve
        // its current option, including externally managed ARIA popups.
        const customChoices = all => {
          const picks = new Set();
          for (const el of all) {
            const role = roleOf(el);
            if (el.matches('select,option,input[type=radio],input[type=checkbox]')) {
              if (el.matches('option,input') && el.matches(activeSelector) && !el.matches(':checked')) return null;
              continue;
            }
            const active = el.hasAttribute('aria-activedescendant');
            // The selected state is meaningful even without an explicit
            // role (native toggle buttons and JS-managed account pickers).
            if (el.matches(activeSelector)) picks.add(el);
            if (!active && (!groupRoles.has(role) || !accountGroup(el))) continue;
            if (el.localName === 'fieldset' && !active &&
                !el.querySelector('[aria-pressed],[aria-selected],[aria-checked],[data-selected],[data-checked],[data-pressed]')) continue;
            const selected = new Set(el.querySelectorAll(activeSelector));
            for (const container of [...related(el,'aria-controls'), ...related(el,'aria-owns')]) {
              if (!container) return null;
              if (container.matches(activeSelector)) selected.add(container);
              for (const pick of container.querySelectorAll(activeSelector)) selected.add(pick);
            }
            if (active) {
              const items = related(el,'aria-activedescendant');
              // Focus alone is not selection. A focused item must itself
              // be selected and agree with all other selection signals.
              if (items.length !== 1 || !items[0]?.matches(activeSelector)) return null;
              selected.add(items[0]);
            }
            if (selected.size !== 1) return null;
            for (const pick of selected) {
              if (pick.matches('[aria-selected=false],[aria-checked=false],[aria-pressed=false]')) return null;
              picks.add(pick);
            }
          }
          return picks;
        };
        const accountSnapshot = () => {
          const controls = [], markers = [], labeled = [];
          // Every source of account evidence must be checked against its own
          // backing data. A caption can be the only signal on an unnamed
          // submitter, including when inline elements split the caption.
          const sources = new Set();
          // A conflict can veto delivery without establishing a selected
          // account. In particular a footer email or a hidden value alone
          // is not affirmative evidence for a password-only request.
          let confirmed = account === 'match';
          const add = value => { if (typeof value === 'string' && value.trim()) markers.push(value.trim()); };
          const addText = value => add(declaration(value) || value);
          const all = collect('*');
          // Only veto inconsistent identity parameters. The address never
          // establishes the selected account. Keep all query data in-page.
          const inspectAddress = raw => {
            const url = new URL(raw || location.href, document.baseURI);
            if (url.username || url.password) return false;
            const fragment = url.hash.slice(1);
            const params = new URLSearchParams(fragment.slice(fragment.indexOf('?') + 1));
            for (const entries of [url.searchParams, params]) {
              for (const [key, value] of entries) {
                if (!identityParameter(key)) continue;
                if (!value || value.trim() !== value) return false;
                add(value);
              }
            }
            return true;
          };
          try {
            if (!inspectAddress(location.href)) return null;
            if (owner && !inspectAddress(owner.getAttribute('action'))) return null;
            for (const button of all) {
              if (owner && button.form === owner && button.hasAttribute('formaction') &&
                  !inspectAddress(button.getAttribute('formaction'))) return null;
            }
          } catch { return null; }
          const picks = customChoices(all);
          if (!picks) return null;
          for (const el of all) {
            // A password field is never an identity value. Its authored
            // hints can still contradict the selected account. Inspect those
            // on every pass, including on controls excluded from selection.
            if (el.matches('input,select,textarea,button,[aria-label],[aria-description],[aria-placeholder],[aria-labelledby],[aria-describedby],[aria-details],[title],[alt],[placeholder]')) {
              const hints = accessibleNames(el);
              for (const label of Array.from(el.labels || [])) {
                hints.push(label.textContent, ...accessibleNames(label));
              }
              if (el.labels?.length > 1) hints.push(Array.from(el.labels, node => node.textContent).join(' '));
              for (const hint of hints) {
                if (!hint || !hint.trim()) continue;
                const stated = declarations(hint);
                for (const value of stated) add(value);
                if (el === found.password || accountName.test(hint) || /密码|password/i.test(hint)) {
                  const addresses = addressesIn(hint);
                  for (const address of addresses) add(address);
                  if (el === found.password && !stated.size && !addresses.length &&
                      !neutralPasswordPrompt(hint) && !descriptor(hint) &&
                      /密码|password|当前|选中|已选|current|selected|account|(?:[账帐][户号]|用户名)/i.test(hint)) {
                    add(hint);
                  }
                }
              }
            }
            if (picks.has(el)) {
              sources.add(el);
              const initial = markers.length;
              for (const key of ['value','data-value','aria-valuetext','aria-label']) add(el.getAttribute(key));
              add(el.innerText ?? el.textContent);
              for (const label of related(el, 'aria-labelledby')) add(label?.textContent);
              if (markers.length === initial) return null;
              if (shown(el)) confirmed = true;
            }
            const control = el.matches('input,select,textarea,button');
            const identity = control && isIdentity(el);
            if (identity) controls.push(el);
            if (control && ['radio','checkbox'].includes(el.type) && !el.checked) continue;
            const button = el.localName === 'button' || (el.localName === 'input' &&
              ['submit','button','image'].includes(el.type));
            const role = roleOf(el);
            const group = groupRoles.has(role);
            if (group && (accountGroup(el) || el.hasAttribute('aria-activedescendant'))) {
              sources.add(el);
              add(el.value);
              add(el.getAttribute('value'));
              add(el.getAttribute('aria-valuetext'));
              if (role === 'combobox' && !control && shown(el)) addText(el.innerText ?? el.textContent);
            }
            let marked = button && (identity || explicit(el));
            const inactive = optionRoles.has(role) && !picks.has(el) &&
              el.matches('[aria-selected=false],[aria-checked=false],[aria-pressed=false]');
            if (inactive && !identity && !explicit(el)) continue;
            if ((!control || button) && !group && identifiesAccount(el)) marked = true;
            // Inspect rendered lines, not just the first child. A leading
            // strong/span, a bare text node or a caption expressed as an
            // input value must not hide the actual account declaration.
            if (!group && (!control || button) && !el.matches('script,style,template,html,option,select')) {
              const isInput = el.localName === 'input';
              const text = String(isInput ? el.value : (el.innerText ?? el.textContent ?? '')).trim();
              if (text && shown(el)) {
                for (const declared of declarations(text)) {
                  sources.add(el);
                  add(declared);
                  if (!el.closest('footer,[role=contentinfo]')) confirmed = true;
                }
                // An address may be a bare sibling text node (e.g. next
                // to a switch-account button). Inspect it independent of
                // tag, punctuation or language, without counting unselected
                // options or granting access merely from the address.
                // Each element checks its own text. Reading the flattened
                // parent as a single address can join unrelated sibling labels.
                const fragments = el.childElementCount ? Array.from(el.childNodes)
                  .filter(n => n.nodeType === Node.TEXT_NODE).map(n => n.textContent) : [text];
                if (text.includes('@') && (el.childElementCount || /[\u00ad\u200b\u2060\ufeff]/.test(text))) {
                  for (const address of inlineAddresses(el)) {
                    sources.add(el);
                    add(address);
                  }
                }
                for (const fragment of fragments) {
                  for (const address of addressesIn(fragment)) {
                    add(address);
                    sources.add(el);
                  }
                  // Unrecognized password instructions can veto a conflicting
                  // selection even in plain text without a role or heading.
                  for (const line of fragment.split(/[\r\n]+/)) {
                    if (/(?:密码|password)/i.test(line) && !neutralPasswordPrompt(line) &&
                        !declarations(line).size && !declarations(text).size) {
                      sources.add(el);
                      add(line);
                    }
                  }
                }
                const switched = text.replace(switchAction, '').trim();
                if (switched !== text) {
                  // The switch and the current account often share a line
                  // directly inside a form, with no wrapper or account ID.
                  for (const line of text.split(/[\r\n]+/)) {
                    const remaining = line.replace(switchAction, '').trim();
                    if (remaining && remaining !== line.trim()) {
                      addText(remaining.replace(/^[\s:：|·–—-]+|[\s:：|·–—-]+$/g, ''));
                      sources.add(el);
                    }
                  }
                  if (!switched && el.matches('button,input,a,[role=button],[role=link]')) {
                    for (const side of ['previousSibling','nextSibling']) {
                      let node = el[side];
                      while (node && (node.nodeType === Node.COMMENT_NODE ||
                             (node.nodeType === Node.TEXT_NODE && !node.textContent.trim()))) node = node[side];
                      if (!node) continue;
                      const raw = node.nodeType === Node.TEXT_NODE ? node.textContent :
                        (node.nodeType === Node.ELEMENT_NODE && shown(node) && !node.matches('input,select,button,textarea,form') ? node.innerText : '');
                      const adjacent = (raw || '').trim().replace(/^[\s:：|·–—-]+|[\s:：|·–—-]+$/g, '');
                      if (adjacent && !descriptor(adjacent) && !neutralPasswordPrompt(adjacent)) {
                        addText(adjacent);
                        if (node.nodeType === Node.ELEMENT_NODE) sources.add(node);
                      }
                    }
                  }
                }
                const heading = el.matches('h1,h2,h3,h4,h5,h6,legend,[role=heading]');
                const accountLine = accountName.test(text) || /sign(?:ed|ing)? in|logged in|登录|登入|登陆|已选|身份|密码|password/i.test(text);
                if (role === 'status' || role === 'alert' || el.hasAttribute('aria-live') || button ||
                    role === 'button' || heading || (accountLine && switched === text && !el.matches('body,form') && !el.querySelector('input,select,textarea,button'))) {
                  // An unparseable status describing an account must not
                  // be silently ignored in favor of a stale control.
                  const caption = text.replace(/\s*[→›»]$/, '').replace(/\s+/g, ' ').trim();
                  const ordinaryAction = /^(?:sign[\s-]?in|log[\s-]?in|sign on|login|continue|next|submit|ok|登录|登入|登陆|安全登录|立即登录|确定|确认|下一步|继续|提交)$/i.test(caption);
                  if (!ordinaryAction && switched === text && !neutralPasswordPrompt(text) && (accountLine || role === 'status') &&
                      !descriptor(text) && declarations(text).size === 0) {
                    sources.add(el);
                    add(text);
                  }
                }
              }
            }
            for (const attr of el.attributes) {
              if (attr.name.startsWith('data-') && identityParameter(attr.name.slice(5))) {
                marked = true;
                add(attr.value);
              }
            }
            if (!marked && (!control || button)) {
              marked = [el.id, el.getAttribute('name'), el.getAttribute('data-testid'), ...el.classList].some(identityKey);
            }
            if (marked || identity || explicit(el)) sources.add(el);
            if (!marked) continue;
            if (control && !identity && !button && el !== found.password) controls.push(el);
            if (el.matches('input,textarea,select,form')) continue;
            if (shown(el)) {
              const visible = el.innerText ?? el.textContent;
              addText(visible);
              if (visible?.trim() && !el.closest('footer,[role=contentinfo]')) confirmed = true;
            }
          }
          // A nested element may carry the actual account value while
          // only its parent supplies the descriptive text. Never infer
          // identity from a child attribute, but reject a conflicting one.
          for (const el of all) {
            if (el.matches('input,textarea,select,option,form') ||
                el.closest('[aria-selected=false],[aria-checked=false],[aria-pressed=false]')) continue;
            if (!el.matches('[data-value],[data-current-value],[data-selected-value],[data-active-value],[value],[aria-label],[aria-labelledby],[title]')) continue;
            for (let parent = el.parentElement; parent; parent = parent.parentElement) {
              if (!sources.has(parent)) continue;
              if (parent.matches('html,body,form') || groupRoles.has(parent.getAttribute('role'))) break;
              if (shown(el)) sources.add(el);
              break;
            }
          }
          for (const el of sources) {
            labeled.push(el);
            if (el.matches('button,input[type=button],input[type=submit],input[type=image]')) {
              addText(el.value);
            } else if (!el.matches('input,textarea,select,form')) {
              add(el.getAttribute('value'));
            }
            add(el.getAttribute('data-value'));
          }
          confirmed ||= controls.some(el => el.value && shown(el) &&
            (el.readOnly || el.localName === 'select' || ['tel','email','radio'].includes(el.type) ||
             named(el) || explicit(el) || identifiesAccount(el)));
          return { controls, markers, labeled, confirmed };
        };
        const initial = accountSnapshot();
        if (!initial) return reply({state:'account-mismatch'});
        const { controls: selected, markers, labeled } = initial;
        const preset = selected.filter(el => el.value);
        const passwordOnly = !found.username && !found.email && !c.submitLogin && !c.priorUsername;
        if (selected.some(ambiguousChoice) ||
            (c.accountSelector && !found.username && !found.email && account !== 'match')) {
          return reply({state: 'account-mismatch'});
        }
        if (passwordOnly) {
          if (!c.expectedUsername) return reply({state: 'account-required'});
          if (!initial.confirmed) return reply({state: 'account-unverified'});
        }
        if (c.expectedUsername && (labeled.some(el => !labelsAgree(el, c.expectedUsername)) ||
            preset.some(el => el.value !== c.expectedUsername) ||
            markers.some(value => value !== c.expectedUsername))) {
          return reply({state: 'account-mismatch'});
        }
        selectedUserMatches = (expected, filled) => {
          const snapshot = accountSnapshot();
          if (!snapshot || (passwordOnly && !snapshot.confirmed)) return false;
          const { controls, markers: displayed, labeled: current } = snapshot;
          if (current.length !== labeled.length || current.some((el,i) =>
              el !== labeled[i] || !labelsAgree(el, expected))) return false;
          if (displayed.length !== markers.length || displayed.some(value => value !== expected)) return false;
          if (controls.length !== selected.length || controls.some((el, i) => el !== selected[i] || ambiguousChoice(el))) return false;
          return controls.every(el => el.value ? el.value === expected :
            !preset.includes(el) && !(filled && (el === found.username || el === found.email)));
        };
      }
      const widgetMatches = () => {
        if (!embedded) return true;
        const owner = found.password?.form;
        if (!found.username || !found.password || found.username.form !== owner ||
            chosen.some(el => el.readOnly || el.closest('[inert]')) ||
            document.querySelector('base[target],[formtarget],[formaction],[formmethod]')) return false;
        if (!c.aliyunFrame) {
          if (!owner) return true;
          const scriptOnly = !owner.hasAttribute('action') && !owner.hasAttribute('method');
          return (owner.method === 'post' || scriptOnly) && ['', '_self'].includes(owner.target) &&
            chosen.every(el => owner.contains(el));
        }
        return owner && owner.id === 'login-form' &&
          found.username.id === 'fm-login-id' && found.username.type === 'text' &&
          found.password.id === 'fm-login-password' && found.password.type === 'password' &&
          !owner.hasAttribute('action') && !owner.hasAttribute('target') && !owner.hasAttribute('method') &&
          chosen.every(el => owner.contains(el));
      };
      const challenge = inputs.some((el) => challengeField(el) && shown(el));
      if (embedded && (!widgetMatches() || chosen.some(el => el.value) || challenge ||
          passwords.length !== 1 || texts.length !== 1)) return reply({ state: 'unsafe-form' });

      let sendsTo = null;
      if (chosen.length) {
        const dest = action(chosen[0]);
        if (chosen.some((el) => el.form !== chosen[0].form || action(el) !== dest)) sendsTo = 'invalid';
        else if (dest !== c.site) sendsTo = dest;
      }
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
        const valid = () => widgetMatches() && (!plan || plan.valid()) && accountStillMatches() && chosen.every((el) =>
          el.form === owner && action(el) === target && shown(el) && !el.matches(':disabled'));
        const key = location.href;
        Object.defineProperty(window, c.mark, { value: Object.freeze({ fields: Object.freeze(found), valid, key, plan, selectedUserMatches }), configurable: true });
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
      const expectedUser = c.expectedUsername || c.values.username || c.values.email;
      const userMatches = () => !plan?.username ||
        (plan.username === marked.username && !plan.username.value && !plan.username.readOnly) ||
        plan.username.value === expectedUser;
      let userFilled = false;
      const valid = () => mark.key === location.href && mark.valid() && userMatches() &&
        mark.selectedUserMatches(expectedUser, userFilled) &&
        names.every((slot) => marked[slot].isConnected && !marked[slot].disabled);
      if (!fresh()) return stop('expired');
      for (const slot of names) {
        const el = marked[slot];
        if (!el || !el.isConnected || el.disabled || !el.getClientRects().length) return stop('field-changed', slot);
        if (!fits(slot)) return stop('field-type', slot);
        if (el.maxLength > 0 && c.values[slot].length > el.maxLength) return stop('too-long', slot);
      }
      if (!valid()) return stop('field-changed');
      const embedded = c.embedded || c.aliyunFrame;
      if (embedded) {
        if (marked.username.value || marked.password.value) return stop('field-changed');
        // Block a native GET fallback for widgets handling login in JavaScript.
        marked.password.form?.addEventListener('submit', event => {
          if (event.currentTarget.method !== 'post') event.preventDefault();
        }, true);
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
          if (!valid() || ((slot === 'otp' || embedded) && marked[slot].value)) return undo('field-changed', slot);
          if (marked[slot].readOnly) return undo('field-changed', slot);
          written.push(slot);
          put(marked[slot], c.values[slot]);
          if (attempted) return names.every(key => marked[key].value === c.values[key]) ? submitted() : stop('uncertain');
          if (slot === 'username' || slot === 'email') {
            if (marked[slot].value !== c.values[slot]) return undo('rejected', slot);
            userFilled = true;
          }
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
