import Foundation

/// Classification of whether a loaded page requires authentication.
public enum LoginKind: String, Codable, Sendable, Equatable {
    case none
    case login
    case mfa
    case sso
}

/// Result of evaluating URL, HTTP status, and DOM signals for login-required detection.
public struct LoginVerdict: Codable, Sendable, Equatable {
    public var kind: LoginKind
    public var reason: String

    public init(kind: LoginKind, reason: String = "") {
        self.kind = kind
        self.reason = kind == .none ? "" : reason
    }

    public static let none = LoginVerdict(kind: .none, reason: "")

    public var isRequired: Bool { kind != .none }

    /// The start of `pageLine` and of `noteLine`, to find them in a Page section.
    public static let pagePrefix = "- Login: "
    public static let notePrefix = "- Note: this page appears to require "

    /// Line formatted for the `### Page` context section, or `nil` when no login is required.
    public var pageLine: String? {
        let detail = reason.isEmpty ? "" : " (\(reason))"
        switch kind {
        case .none:
            return nil
        case .login:
            return "\(Self.pagePrefix)required\(detail)"
        case .mfa:
            return "\(Self.pagePrefix)mfa\(detail)"
        case .sso:
            return "\(Self.pagePrefix)sso\(detail)"
        }
    }

    /// Actionable `- Note:` line for agents (also surfaced by `Output.rawNotes`), or `nil` when no login is required.
    /// The ask bar is where the person finds the 1Password button, so the note sends the agent there and away from
    /// waiting by polling.
    public var noteLine: String? {
        let detail = reason.isEmpty ? "" : " (\(reason))"
        let what: String
        let ask: String
        switch kind {
        case .none:
            return nil
        case .login:
            what = "sign-in"
            ask = "Sign in to <site> with any method, then click Done"
        case .mfa:
            what = "multi-factor authentication"
            ask = "Complete the verification for <site>, then click Done"
        case .sso:
            what = "SSO sign-in"
            ask = "Sign in to <site> with any method, then click Done"
        }
        return "\(Self.notePrefix)\(what)\(detail); hand it to the person with `autoweb ask \"\(ask)\"`"
            + " (add --url <after-login path>), not by polling with eval or wait"
    }
}

/// Lightweight DOM signals collected in-page by `LoginDetector.probeScript`.
public struct DOMLoginSignals: Codable, Sendable, Equatable {
    public var hasVisiblePasswordInput: Bool
    public var hasCurrentPasswordAutocomplete: Bool
    public var hasNewPasswordAutocomplete: Bool
    public var hasOTPInput: Bool
    public var hasWebAuthnInput: Bool
    public var hasTwoStepEmailForm: Bool
    public var hasSSOWall: Bool
    public var hasLoginModal: Bool
    public var isSignupOrPasswordChange: Bool
    public var hasSubstantialContent: Bool

    public init(
        hasVisiblePasswordInput: Bool = false,
        hasCurrentPasswordAutocomplete: Bool = false,
        hasNewPasswordAutocomplete: Bool = false,
        hasOTPInput: Bool = false,
        hasWebAuthnInput: Bool = false,
        hasTwoStepEmailForm: Bool = false,
        hasSSOWall: Bool = false,
        hasLoginModal: Bool = false,
        isSignupOrPasswordChange: Bool = false,
        hasSubstantialContent: Bool = false
    ) {
        self.hasVisiblePasswordInput = hasVisiblePasswordInput
        self.hasCurrentPasswordAutocomplete = hasCurrentPasswordAutocomplete
        self.hasNewPasswordAutocomplete = hasNewPasswordAutocomplete
        self.hasOTPInput = hasOTPInput
        self.hasWebAuthnInput = hasWebAuthnInput
        self.hasTwoStepEmailForm = hasTwoStepEmailForm
        self.hasSSOWall = hasSSOWall
        self.hasLoginModal = hasLoginModal
        self.isSignupOrPasswordChange = isSignupOrPasswordChange
        self.hasSubstantialContent = hasSubstantialContent
    }
}

extension DOMLoginSignals {
    /// These signals joined with those of an iframe. A code or passkey prompt always counts. A sign-up or
    /// password-change frame (a newsletter or "create an account" embed) adds nothing else, so it cannot hide the
    /// page's own login form or add one. Whether the page has much content of its own stays the main frame's.
    public func merging(iframe inner: DOMLoginSignals) -> DOMLoginSignals {
        var merged = self
        merged.hasOTPInput = hasOTPInput || inner.hasOTPInput
        merged.hasWebAuthnInput = hasWebAuthnInput || inner.hasWebAuthnInput
        guard !inner.isSignupOrPasswordChange, !inner.hasNewPasswordAutocomplete else { return merged }
        merged.hasVisiblePasswordInput = hasVisiblePasswordInput || inner.hasVisiblePasswordInput
        merged.hasCurrentPasswordAutocomplete = hasCurrentPasswordAutocomplete || inner.hasCurrentPasswordAutocomplete
        merged.hasTwoStepEmailForm = hasTwoStepEmailForm || inner.hasTwoStepEmailForm
        merged.hasSSOWall = hasSSOWall || inner.hasSSOWall
        merged.hasLoginModal = hasLoginModal || inner.hasLoginModal
        return merged
    }
}

/// Evaluates navigation URLs, HTTP status codes, and DOM signals to detect login/MFA/SSO walls with low false positives.
public enum LoginDetector {
    private static let exactIdPHosts: Set<String> = [
        "accounts.google.com",
        "login.microsoftonline.com",
        "login.live.com",
        "appleid.apple.com",
    ]

    private static let suffixIdPHosts: [String] = [
        "okta.com",
        "oktapreview.com",
        "auth0.com",
        "onelogin.com",
        "duosecurity.com",
    ]

    /// One sign-in path. `path` itself always matches. `prefix`: `path/...` matches too. `suffix`: `.../path` matches
    /// too, outside a content section, though without a redirect only with a return parameter. `isSSO`: the path, or
    /// one under it, is an SSO or OAuth step.
    private struct AuthPathRule {
        let path: String
        var prefix = false
        var suffix = false
        var isSSO = false

        func matchesDirectly(_ candidate: String) -> Bool {
            candidate == path || (prefix && candidate.hasPrefix(path + "/"))
        }
    }

    private static let authPathRules: [AuthPathRule] = [
        AuthPathRule(path: "/login", prefix: true, suffix: true),
        AuthPathRule(path: "/signin", prefix: true, suffix: true),
        AuthPathRule(path: "/sign-in", prefix: true, suffix: true),
        AuthPathRule(path: "/sign_in", prefix: true, suffix: true),
        AuthPathRule(path: "/log-in"),
        AuthPathRule(path: "/log_in"),
        AuthPathRule(path: "/auth", prefix: true),
        AuthPathRule(path: "/oauth/authorize", prefix: true, suffix: true, isSSO: true),
        AuthPathRule(path: "/oauth2/authorize", prefix: true, suffix: true, isSSO: true),
        AuthPathRule(path: "/saml", prefix: true, isSSO: true),
        AuthPathRule(path: "/sso", prefix: true, isSSO: true),
        AuthPathRule(path: "/session/new", suffix: true),
        AuthPathRule(path: "/u/login", prefix: true),
    ]

    /// A sign-in path in a URL: `direct` when a rule's path or a path under it matched, not only its suffix.
    private struct AuthPathMatch {
        let path: String
        let direct: Bool
        let isSSO: Bool
    }

    private static let contentPrefixes: Set<String> = [
        "docs", "doc", "blog", "blogs", "help", "wiki", "articles", "article",
        "news", "guide", "guides", "learn", "reference", "tutorial", "tutorials",
        "posts", "post", "support", "kb",
    ]

    private static let returnURLParamNames: Set<String> = [
        "redirect_uri",
        "return_to",
        "next",
        "continue",
        "callback",
        "state",
    ]

    /// Evaluates HTTP status, URL / redirect signals, and DOM signals to produce a `LoginVerdict`.
    public static func evaluate(
        requestedURL: String?,
        finalURL: String,
        httpStatus: Int?,
        dom: DOMLoginSignals
    ) -> LoginVerdict {
        if let status = httpStatus, status == 401 || status == 403 {
            return LoginVerdict(kind: .login, reason: "HTTP \(status)")
        }

        // 1. Explicit MFA / WebAuthn prompts. A sign-up flow can ask for a code too, and that code is a wall.
        if dom.hasOTPInput {
            return LoginVerdict(kind: .mfa, reason: "OTP / verification code input")
        }
        if dom.hasWebAuthnInput {
            return LoginVerdict(kind: .mfa, reason: "WebAuthn / passkey prompt")
        }

        // A sign-up or password-change page has password and email forms that are not a sign-in wall. A known
        // identity provider, an SSO wall or GitHub's login still are.
        let isSignupOrChange = dom.isSignupOrPasswordChange || dom.hasNewPasswordAutocomplete

        let finalParsed = parseURL(finalURL)
        let requestedParsed = requestedURL.flatMap(parseURL)
        let redirected = isRedirected(from: requestedParsed, to: finalParsed)

        let idpHost = finalParsed.flatMap(matchedIdPHost)
        let isGitHubLogin = finalParsed.map(isGitHubLoginURL) ?? false
        let authPath = finalParsed.flatMap(matchedAuthPath)
        let returnParam = finalParsed.flatMap(matchedReturnParam)

        // 2. Visible password login form
        if !isSignupOrChange, dom.hasVisiblePasswordInput || dom.hasCurrentPasswordAutocomplete {
            if redirected, let target = idpHost ?? (isGitHubLogin ? "github.com/login" : nil) ?? authPath?.path {
                return LoginVerdict(kind: .login, reason: "redirected to \(target) with password form")
            }
            if dom.hasVisiblePasswordInput {
                return LoginVerdict(kind: .login, reason: "visible password input")
            }
            return LoginVerdict(kind: .login, reason: "current-password input")
        }

        // 3. Two-step email/username login form
        if !isSignupOrChange, dom.hasTwoStepEmailForm {
            if redirected, let target = idpHost ?? authPath?.path {
                return LoginVerdict(kind: .login, reason: "redirected to \(target) with sign-in form")
            }
            return LoginVerdict(kind: .login, reason: "two-step email sign-in form")
        }

        // 4. SSO wall or known IdP host without a password field
        if dom.hasSSOWall {
            if let host = idpHost {
                return LoginVerdict(kind: .sso, reason: redirected ? "redirected to IdP \(host)" : "SSO wall on \(host)")
            }
            return LoginVerdict(kind: .sso, reason: "SSO sign-in wall")
        }
        if let host = idpHost {
            return LoginVerdict(kind: .sso, reason: redirected ? "redirected to IdP \(host)" : "IdP host \(host)")
        }

        // 5. Blocking login modal
        if !isSignupOrChange, dom.hasLoginModal {
            return LoginVerdict(kind: .login, reason: "blocking login modal")
        }

        // 6. GitHub login / OAuth URL
        if isGitHubLogin, let path = finalParsed?.normalizedPath {
            if path.hasPrefix("/login/oauth") {
                return LoginVerdict(kind: .sso, reason: redirected ? "redirected to github.com OAuth" : "github.com OAuth")
            }
            return LoginVerdict(kind: .login, reason: redirected ? "redirected to github.com/login" : "github.com/login")
        }
        guard !isSignupOrChange else { return .none }

        // 7. Auth path / return-URL redirect signals
        if redirected {
            if let match = authPath {
                return LoginVerdict(kind: match.isSSO ? .sso : .login, reason: "redirected to \(match.path)")
            }
            if let param = returnParam,
               !dom.hasSubstantialContent,
               pathOrHostChanged(from: requestedParsed, to: finalParsed) {
                return LoginVerdict(kind: .login, reason: "redirected with \(param) parameter")
            }
        } else if !dom.hasSubstantialContent, let match = authPath {
            if match.isSSO {
                return LoginVerdict(kind: .sso, reason: "auth path \(match.path)")
            }
            if returnParam != nil || match.direct {
                return LoginVerdict(kind: .login, reason: "auth path \(match.path)")
            }
        }

        return .none
    }

    // MARK: - URL helpers

    private struct ParsedURL {
        let scheme: String
        let host: String
        let normalizedPath: String
        let queryItems: [URLQueryItem]
        let rawQuery: String
    }

    private static func parseURL(_ raw: String) -> ParsedURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else { return nil }
        let scheme = (components.scheme ?? "").lowercased()
        let host = (components.host ?? "").lowercased()
        guard !host.isEmpty || !components.path.isEmpty else { return nil }
        var path = components.path.lowercased()
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        if path.isEmpty { path = "/" }
        return ParsedURL(
            scheme: scheme,
            host: host,
            normalizedPath: path,
            queryItems: components.queryItems ?? [],
            rawQuery: components.percentEncodedQuery ?? ""
        )
    }

    private static func isRedirected(from requested: ParsedURL?, to final: ParsedURL?) -> Bool {
        guard let requested, let final else { return false }
        return requested.host != final.host
            || requested.normalizedPath != final.normalizedPath
            || requested.rawQuery != final.rawQuery
    }

    private static func pathOrHostChanged(from requested: ParsedURL?, to final: ParsedURL?) -> Bool {
        guard let requested, let final else { return false }
        return requested.host != final.host || requested.normalizedPath != final.normalizedPath
    }

    private static func matchedIdPHost(_ url: ParsedURL) -> String? {
        let host = url.host
        guard !host.isEmpty else { return nil }
        if exactIdPHosts.contains(host) {
            return host
        }
        for suffix in suffixIdPHosts {
            if host == suffix || host.hasSuffix("." + suffix) {
                return host
            }
        }
        return nil
    }

    private static func isGitHubLoginURL(_ url: ParsedURL) -> Bool {
        guard url.host == "github.com" else { return false }
        return url.normalizedPath == "/login"
            || url.normalizedPath.hasPrefix("/login/")
            || url.normalizedPath == "/sessions/two-factor"
            || url.normalizedPath.hasPrefix("/sessions/two-factor/")
    }

    private static func matchedAuthPath(_ url: ParsedURL) -> AuthPathMatch? {
        let path = url.normalizedPath
        let isSSO = authPathRules.contains { $0.isSSO && $0.matchesDirectly(path) }
        if authPathRules.contains(where: { $0.matchesDirectly(path) }) {
            return AuthPathMatch(path: path, direct: true, isSSO: isSSO)
        }
        if let first = path.split(separator: "/").first, contentPrefixes.contains(String(first)) {
            return nil
        }
        if authPathRules.contains(where: { $0.suffix && path.hasSuffix($0.path) }) {
            return AuthPathMatch(path: path, direct: false, isSSO: isSSO)
        }
        return nil
    }

    private static func matchedReturnParam(_ url: ParsedURL) -> String? {
        for item in url.queryItems {
            let name = item.name.lowercased()
            if returnURLParamNames.contains(name), let value = item.value, !value.isEmpty {
                return name
            }
        }
        return nil
    }

    // MARK: - DOM Probe Script

    /// Self-contained JavaScript IIFE that inspects the current document and open shadow roots
    /// and returns a JSON string decoding directly to `DOMLoginSignals`.
    public static let probeScript: String = """
    (() => {
      const empty = () => JSON.stringify({
        hasVisiblePasswordInput: false,
        hasCurrentPasswordAutocomplete: false,
        hasNewPasswordAutocomplete: false,
        hasOTPInput: false,
        hasWebAuthnInput: false,
        hasTwoStepEmailForm: false,
        hasSSOWall: false,
        hasLoginModal: false,
        isSignupOrPasswordChange: false,
        hasSubstantialContent: false,
      });
      if (typeof document === 'undefined' || !document) return empty();

      const win = document.defaultView || (typeof window !== 'undefined' ? window : null);
      const styleOf = (el) => {
        try {
          const view = (el.ownerDocument && el.ownerDocument.defaultView) || win;
          return view && typeof view.getComputedStyle === 'function' ? view.getComputedStyle(el) : null;
        } catch {
          return null;
        }
      };
      const attr = (el, name) => (el && typeof el.getAttribute === 'function' ? el.getAttribute(name) : '') || '';
      const textOf = (el) => ((el && (el.innerText || el.textContent)) || '').replace(/\\s+/g, ' ').trim();
      const tokens = (s) => (s || '').toLowerCase().split(/\\s+/).filter(Boolean);

      const isVisible = (el) => {
        if (!el) return false;
        if (el.hidden || attr(el, 'aria-hidden') === 'true') return false;
        const tag = (el.tagName || '').toUpperCase();
        if (tag === 'INPUT' && attr(el, 'type').toLowerCase() === 'hidden') return false;
        const style = styleOf(el);
        if (style) {
          if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') return false;
          if (style.opacity === '0' || parseFloat(style.opacity) === 0) return false;
        }
        if (typeof el.getClientRects === 'function' && el.getClientRects().length === 0) return false;
        if (typeof el.getBoundingClientRect === 'function') {
          const r = el.getBoundingClientRect();
          if (r.width <= 1 || r.height <= 1) return false;
          if (r.right <= 0 || r.bottom <= 0) return false;
        }
        return true;
      };

      const hasAncestorTag = (el, tags) => {
        for (let p = el && el.parentElement; p; p = p.parentElement) {
          if (tags.has((p.tagName || '').toUpperCase())) return true;
        }
        return false;
      };

      const enclosingForm = (el) => {
        for (let p = el && el.parentElement; p; p = p.parentElement) {
          if ((p.tagName || '').toUpperCase() === 'FORM') return p;
        }
        return null;
      };

      const collect = (root, out) => {
        if (!root || typeof root.querySelectorAll !== 'function') return;
        for (const el of root.querySelectorAll('*')) {
          out.push(el);
          if (el.shadowRoot) collect(el.shadowRoot, out);
        }
      };

      const elements = [];
      collect(document, elements);

      const bodyText = textOf(document.body || document.documentElement);
      const wordCount = bodyText ? bodyText.split(/\\s+/).length : 0;
      const hasSubstantialContent = bodyText.length >= 600 || wordCount >= 100;

      const navTags = new Set(['NAV', 'HEADER', 'FOOTER']);
      const signupTextRe = /\\b(sign\\s*up|register|create\\s*(?:an?\\s*)?account|join\\s*now|change\\s*(?:your\\s*)?password|update\\s*(?:your\\s*)?password|reset\\s*(?:your\\s*)?password|set\\s*(?:a\\s*)?new\\s*password|save\\s*password|password\\s*settings)\\b/i;
      const confirmPassRe = /(confirm|repeat|retype|re-enter|new[-_ ]?pass|old[-_ ]?pass)/i;
      const otpHintRe = /\\b(otp|totp|mfa|2fa|two[- ]?factor|verification[- ]?code|auth(?:entication)?[- ]?code|security[- ]?code|passcode|one[- ]?time)\\b/i;
      const emailHintRe = /\\b(e-?mail|username|user[-_ ]?id|login|account|identifier)\\b/i;
      const newsletterRe = /\\b(newsletter|subscribe|mailing\\s*list|weekly\\s*digest|search)\\b/i;
      const loginSubmitRe = /^\\s*(next|continue|sign\\s*in|log\\s*in|proceed|verify)\\b/i;
      // A heading or a button that names signing in, as opposed to a step that could belong to a sign-up too.
      const signInRe = /^\\s*(sign\\s*in|log\\s*in)\\b/i;
      const signInHeadingRe = /\\b(sign\\s*in|log\\s*in)\\b/i;
      const ssoButtonRe = /\\b(continue|sign\\s*in|log\\s*in)\\s+with\\s+(google|microsoft|apple|github|okta|sso|saml|azure|onelogin|slack|facebook|linkedin|enterprise)\\b|\\bsingle\\s*sign[- ]?on\\b|\\bsign\\s*in\\s+with\\s+sso\\b/i;
      const loginModalTextRe = /\\b(sign\\s*in|log\\s*in|session\\s*expired|authentication\\s*required|please\\s*sign\\s*in|please\\s*log\\s*in)\\b/i;

      let visiblePasswordCount = 0;
      let hasCurrentPasswordAutocomplete = false;
      let hasNewPasswordAutocomplete = false;
      let hasOTPInput = false;
      let hasWebAuthnInput = false;
      let hasConfirmPasswordField = false;
      let singleDigitInputs = 0;
      const visibleEmailInputs = [];
      const passwordForms = new Set();
      // Visible password inputs by enclosing form; those outside any form share one group.
      const passwordGroups = new Map();

      const buttonText = (el) => {
        const tag = (el.tagName || '').toUpperCase();
        if (tag === 'INPUT') return (attr(el, 'value') || attr(el, 'aria-label') || '').trim();
        return (textOf(el) || attr(el, 'aria-label') || '').trim();
      };

      const isActionableButton = (el) => {
        const tag = (el.tagName || '').toUpperCase();
        const role = attr(el, 'role').toLowerCase();
        if (tag === 'BUTTON') return true;
        if (tag === 'INPUT' && ['submit', 'button'].includes(attr(el, 'type').toLowerCase())) return true;
        if (role === 'button') return true;
        return false;
      };

      const isSSOControl = (el) => {
        const tag = (el.tagName || '').toUpperCase();
        if (!isActionableButton(el) && tag !== 'A') return false;
        if (!isVisible(el) || hasAncestorTag(el, navTags)) return false;
        return ssoButtonRe.test(buttonText(el));
      };

      let ssoControlCount = 0;

      for (const el of elements) {
        const tag = (el.tagName || '').toUpperCase();
        if (isSSOControl(el)) ssoControlCount++;

        if (tag !== 'INPUT') continue;
        if (!isVisible(el)) continue;

        const type = (attr(el, 'type') || 'text').toLowerCase();
        const ac = tokens(attr(el, 'autocomplete'));
        const meta = [attr(el, 'name'), attr(el, 'id'), attr(el, 'placeholder'), attr(el, 'aria-label')].join(' ');

        if (ac.includes('webauthn')) hasWebAuthnInput = true;
        if (ac.includes('one-time-code')) hasOTPInput = true;
        if (ac.includes('current-password')) hasCurrentPasswordAutocomplete = true;
        if (ac.includes('new-password')) hasNewPasswordAutocomplete = true;

        if (type === 'password') {
          visiblePasswordCount++;
          if (confirmPassRe.test(meta)) hasConfirmPasswordField = true;
          const form = enclosingForm(el);
          if (form) passwordForms.add(form);
          const group = form || document;
          if (!passwordGroups.has(group)) passwordGroups.set(group, []);
          passwordGroups.get(group).push(el);
        } else if (['text', 'tel', 'number'].includes(type)) {
          const maxLen = parseInt(attr(el, 'maxlength'), 10);
          const inputMode = attr(el, 'inputmode').toLowerCase();
          if (maxLen === 1) singleDigitInputs++;
          if (otpHintRe.test(meta) && ((maxLen >= 4 && maxLen <= 8) || inputMode === 'numeric' || type === 'tel' || type === 'number' || attr(el, 'pattern').includes('\\\\d') || /code|otp|totp|mfa|2fa/i.test(meta))) {
            hasOTPInput = true;
          }
        }

        if (type === 'email' || ac.includes('email') || ac.includes('username') || (type === 'text' && emailHintRe.test(meta))) {
          if (!hasAncestorTag(el, navTags)) {
            visibleEmailInputs.push(el);
          }
        }
      }

      if (singleDigitInputs >= 4 && singleDigitInputs <= 8) {
        hasOTPInput = true;
      }

      const hasVisiblePasswordInput = visiblePasswordCount > 0;

      // Detect signup / password-change forms to prevent false positives.
      let isSignupOrPasswordChange = hasNewPasswordAutocomplete || visiblePasswordCount >= 2 || hasConfirmPasswordField;

      if (!isSignupOrPasswordChange) {
        for (const form of passwordForms) {
          const formButtons = [...form.querySelectorAll('*')].filter((b) => isActionableButton(b) && isVisible(b));
          if (formButtons.some((b) => signupTextRe.test(buttonText(b)))) {
            isSignupOrPasswordChange = true;
            break;
          }
        }
      }

      const submitButtons = (scope) => [...scope.querySelectorAll('*')]
        .filter((b) => isActionableButton(b) && isVisible(b) && !hasAncestorTag(b, navTags));

      // A login password form: one password field that is not a new or confirm field, and no sign-up button.
      // Ungrouped fields have no form whose buttons could say.
      let hasLoginPasswordForm = false;
      for (const [group, inputs] of passwordGroups) {
        if (inputs.length !== 1) continue;
        const input = inputs[0];
        const meta = [attr(input, 'name'), attr(input, 'id'), attr(input, 'placeholder'), attr(input, 'aria-label')].join(' ');
        if (tokens(attr(input, 'autocomplete')).includes('new-password') || confirmPassRe.test(meta)) continue;
        if (group !== document && submitButtons(group).some((b) => signupTextRe.test(buttonText(b)))) continue;
        hasLoginPasswordForm = true;
      }

      // A sign-up heading marks the page only when nothing on it says sign-in: a login form, a current-password
      // field, a sign-in heading, or a sign-in button by the fields. A login page often has a "Create an account"
      // section too.
      if (!isSignupOrPasswordChange && !hasLoginPasswordForm && !hasCurrentPasswordAutocomplete
          && (hasVisiblePasswordInput || visibleEmailInputs.length > 0)) {
        const headings = elements.filter((el) => /^H[1-2]$/.test((el.tagName || '').toUpperCase()) && isVisible(el));
        const fieldScopes = new Set([...passwordForms, ...visibleEmailInputs.map((el) => enclosingForm(el) || document)]);
        const hasSignInButton = [...fieldScopes].some((scope) => submitButtons(scope).some((b) => signInRe.test(buttonText(b))));
        const hasSignInHeading = headings.some((h) => signInHeadingRe.test(textOf(h)));
        if (!hasSignInButton && !hasSignInHeading && headings.some((h) => signupTextRe.test(textOf(h)))) {
          isSignupOrPasswordChange = true;
        }
      }

      // Two-step email/username form (when no password input is shown yet).
      let hasTwoStepEmailForm = false;
      if (!hasVisiblePasswordInput && !isSignupOrPasswordChange && visibleEmailInputs.length > 0) {
        for (const input of visibleEmailInputs) {
          const form = enclosingForm(input);
          const scope = form || document.body || document.documentElement;
          const scopeText = textOf(scope);
          if (newsletterRe.test(scopeText)) continue;
          if (signupTextRe.test(scopeText)) continue;
          const candidates = form ? [...form.querySelectorAll('*')] : elements;
          const hasSubmit = candidates.some((el) => isActionableButton(el) && isVisible(el) && !hasAncestorTag(el, navTags) && loginSubmitRe.test(buttonText(el)));
          if (hasSubmit && (!hasSubstantialContent || form !== null)) {
            hasTwoStepEmailForm = true;
            break;
          }
        }
      }

      const hasSSOWall = ssoControlCount > 0 && (!hasSubstantialContent || ssoControlCount >= 2);

      // Blocking login modal / dialog.
      let hasLoginModal = false;
      if (!isSignupOrPasswordChange) {
        for (const el of elements) {
          const tag = (el.tagName || '').toUpperCase();
          const role = attr(el, 'role').toLowerCase();
          const isDialog = (tag === 'DIALOG' && el.hasAttribute?.('open')) || role === 'dialog' || role === 'alertdialog' || attr(el, 'aria-modal') === 'true';
          if (!isDialog || !isVisible(el)) continue;
          const modalText = textOf(el);
          if (signupTextRe.test(modalText) && !loginModalTextRe.test(modalText)) continue;
          const modalNodes = [];
          collect(el, modalNodes);
          const hasLoginControl = modalNodes.some((n) => {
            const t = (n.tagName || '').toUpperCase();
            if (t === 'INPUT' && isVisible(n) && (attr(n, 'type').toLowerCase() === 'password' || attr(n, 'type').toLowerCase() === 'email')) return true;
            if ((isActionableButton(n) || t === 'A') && isVisible(n) && (loginSubmitRe.test(buttonText(n)) || ssoButtonRe.test(buttonText(n)))) return true;
            return false;
          });
          if (loginModalTextRe.test(modalText) && hasLoginControl) {
            hasLoginModal = true;
            break;
          }
        }
      }

      return JSON.stringify({
        hasVisiblePasswordInput,
        hasCurrentPasswordAutocomplete,
        hasNewPasswordAutocomplete,
        hasOTPInput,
        hasWebAuthnInput,
        hasTwoStepEmailForm,
        hasSSOWall,
        hasLoginModal,
        isSignupOrPasswordChange,
        hasSubstantialContent,
      });
    })()
    """
}
