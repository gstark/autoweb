import Foundation
import JavaScriptCore
import Testing
import AutowebCore

// MARK: - Helpers

private func runProbe(_ bodyElementsJS: String) throws -> DOMLoginSignals {
    let context = try #require(JSContext())
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }

    let harness = """
    const window = globalThis;
    const makeText = (text) => ({ nodeType: 3, textContent: text });
    const collectAll = (root, out = []) => {
      for (const c of root.childNodes || []) {
        if (c.nodeType === 1) { out.push(c); collectAll(c, out); }
      }
      return out;
    };
    const matchesSimple = (el, sel) => {
      sel = sel.trim();
      if (sel === '*') return true;
      if (sel.startsWith('#')) return el.getAttribute('id') === sel.slice(1);
      if (sel.startsWith('.')) return (el.getAttribute('class') || '').split(/\\s+/).includes(sel.slice(1));
      return el.tagName.toLowerCase() === sel.toLowerCase();
    };
    const makeEl = (tag, attrs = {}, children = [], extra = {}) => {
      const el = {
        nodeType: 1,
        tagName: tag.toUpperCase(),
        localName: tag.toLowerCase(),
        attrs,
        childNodes: children,
        children: children.filter(c => c.nodeType === 1),
        hidden: Boolean(extra.hidden),
        get innerText() {
          return this.childNodes.map(c => c.nodeType === 3 ? c.textContent : c.innerText).join(' ');
        },
        get textContent() { return this.innerText; },
        getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
        hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); },
        getClientRects() { return this._hidden ? [] : [{ left: 10, top: 20, width: 120, height: 32 }]; },
        getBoundingClientRect() {
          if (this._rect) return this._rect;
          if (this._hidden) return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
          return { left: 10, top: 20, right: 130, bottom: 52, width: 120, height: 32 };
        },
        querySelectorAll(sel) { return collectAll(this).filter(n => matchesSimple(n, sel)); },
        querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
        ownerDocument: null,
        parentElement: null,
        ...extra,
      };
      for (const c of children) if (c.nodeType === 1) c.parentElement = el;
      return el;
    };
    const body = makeEl('body', {}, \(bodyElementsJS));
    const document = {
      body,
      documentElement: body,
      defaultView: {
        getComputedStyle: (el) => ({
          display: el._display || 'block',
          visibility: el._visibility || 'visible',
          opacity: el._opacity || '1',
        }),
      },
      querySelectorAll(sel) { return collectAll(body).filter(n => matchesSimple(n, sel)); },
      querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
    };
    const attachDoc = (node) => {
      if (node.nodeType === 1) {
        node.ownerDocument = document;
        for (const c of node.childNodes || []) attachDoc(c);
        if (node.shadowRoot) {
          node.shadowRoot.querySelectorAll = (sel) => collectAll(node.shadowRoot).filter(n => matchesSimple(n, sel));
          for (const c of node.shadowRoot.childNodes || []) attachDoc(c);
        }
      }
    };
    attachDoc(body);
    """

    context.evaluateScript(harness)
    #expect(exception == nil, "harness error: \(exception ?? "")")

    let raw = try #require(context.evaluateScript(LoginDetector.probeScript)?.toString())
    #expect(exception == nil, "probeScript JS error: \(exception ?? "")")

    return try JSONDecoder().decode(DOMLoginSignals.self, from: Data(raw.utf8))
}

// MARK: - Verdict formatting & Codable tests

@Test func verdictFormattingAndCodable() throws {
    #expect(LoginVerdict.none.isRequired == false)
    #expect(LoginVerdict.none.pageLine == nil)
    #expect(LoginVerdict.none.noteLine == nil)

    let login = LoginVerdict(kind: .login, reason: "HTTP 401")
    #expect(login.isRequired)
    #expect(login.pageLine == "- Login: required (HTTP 401)")
    #expect(login.noteLine?.hasPrefix("- Note: ") == true)
    #expect(login.noteLine?.contains("autoweb ask") == true)
    #expect(login.noteLine?.contains("HTTP 401") == true)

    let mfa = LoginVerdict(kind: .mfa, reason: "OTP / verification code input")
    #expect(mfa.pageLine == "- Login: mfa (OTP / verification code input)")
    #expect(mfa.noteLine?.hasPrefix("- Note: ") == true)

    let sso = LoginVerdict(kind: .sso, reason: "redirected to IdP accounts.google.com")
    #expect(sso.pageLine == "- Login: sso (redirected to IdP accounts.google.com)")
    #expect(sso.noteLine?.hasPrefix("- Note: ") == true)

    let encoded = try JSONEncoder().encode(login)
    let decoded = try JSONDecoder().decode(LoginVerdict.self, from: encoded)
    #expect(decoded == login)
}

// MARK: - Auth & IdP redirect tests

@Test func detectsAuthPathRedirect() {
    let verdict = LoginDetector.evaluate(
        requestedURL: "https://app.example.com/dashboard",
        finalURL: "https://app.example.com/login?next=%2Fdashboard",
        httpStatus: 200,
        dom: DOMLoginSignals()
    )
    #expect(verdict.kind == .login)
    #expect(verdict.reason.contains("/login"))
}

@Test func detectsKnownIdPHosts() {
    let idpURLs = [
        "https://accounts.google.com/v3/signin/identifier?continue=https://mail.google.com",
        "https://acme.okta.com/app/example/sso/saml",
        "https://acme.auth0.com/u/login?state=abc123",
        "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?client_id=1",
        "https://login.live.com/oauth20_authorize.srf",
        "https://appleid.apple.com/auth/authorize?client_id=1",
        "https://acme.onelogin.com/login",
        "https://api-1234abcd.duosecurity.com/frame/v4/auth/prompt",
    ]
    for url in idpURLs {
        let verdict = LoginDetector.evaluate(
            requestedURL: "https://app.example.com/home",
            finalURL: url,
            httpStatus: 200,
            dom: DOMLoginSignals()
        )
        #expect(verdict.kind == .sso, "expected .sso for \(url), got \(verdict)")
        #expect(!verdict.reason.isEmpty)
    }
}

@Test func detectsGitHubLoginAndOAuth() {
    let login = LoginDetector.evaluate(
        requestedURL: "https://github.com/settings/profile",
        finalURL: "https://github.com/login?return_to=%2Fsettings%2Fprofile",
        httpStatus: 200,
        dom: DOMLoginSignals()
    )
    #expect(login.kind == .login)

    let oauth = LoginDetector.evaluate(
        requestedURL: "https://app.example.com",
        finalURL: "https://github.com/login/oauth/authorize?client_id=abc",
        httpStatus: 200,
        dom: DOMLoginSignals()
    )
    #expect(oauth.kind == .sso)

    let repo = LoginDetector.evaluate(
        requestedURL: "https://github.com/apple/swift",
        finalURL: "https://github.com/apple/swift",
        httpStatus: 200,
        dom: DOMLoginSignals(hasSubstantialContent: true)
    )
    #expect(repo == .none)
}

@Test func detectsOAuthSAMLAndReturnParamRedirects() {
    let ssoPath = LoginDetector.evaluate(
        requestedURL: "https://app.example.com/projects",
        finalURL: "https://app.example.com/oauth/authorize?redirect_uri=https://app.example.com/cb",
        httpStatus: 200,
        dom: DOMLoginSignals()
    )
    #expect(ssoPath.kind == .sso)

    let returnParam = LoginDetector.evaluate(
        requestedURL: "https://app.example.com/reports",
        finalURL: "https://app.example.com/gate?return_to=%2Freports",
        httpStatus: 200,
        dom: DOMLoginSignals()
    )
    #expect(returnParam.kind == .login)
    #expect(returnParam.reason.contains("return_to"))
}

// MARK: - HTTP status tests

@Test func detectsHTTP401And403() {
    let v401 = LoginDetector.evaluate(
        requestedURL: "https://api.example.com/me",
        finalURL: "https://api.example.com/me",
        httpStatus: 401,
        dom: DOMLoginSignals()
    )
    #expect(v401 == LoginVerdict(kind: .login, reason: "HTTP 401"))

    let v403 = LoginDetector.evaluate(
        requestedURL: "https://api.example.com/admin",
        finalURL: "https://api.example.com/admin",
        httpStatus: 403,
        dom: DOMLoginSignals()
    )
    #expect(v403 == LoginVerdict(kind: .login, reason: "HTTP 403"))
}

// MARK: - DOM signal evaluation tests

@Test func evaluatesDOMSignalsAccurately() {
    let password = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/",
        httpStatus: 200,
        dom: DOMLoginSignals(hasVisiblePasswordInput: true)
    )
    #expect(password.kind == .login)

    let twoStep = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/",
        httpStatus: 200,
        dom: DOMLoginSignals(hasTwoStepEmailForm: true)
    )
    #expect(twoStep.kind == .login)

    let otp = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/verify",
        httpStatus: 200,
        dom: DOMLoginSignals(hasOTPInput: true)
    )
    #expect(otp.kind == .mfa)

    let webauthn = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/verify",
        httpStatus: 200,
        dom: DOMLoginSignals(hasWebAuthnInput: true)
    )
    #expect(webauthn.kind == .mfa)

    let ssoWall = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/access",
        httpStatus: 200,
        dom: DOMLoginSignals(hasSSOWall: true)
    )
    #expect(ssoWall.kind == .sso)

    let modal = LoginDetector.evaluate(
        requestedURL: nil,
        finalURL: "https://example.com/post/42",
        httpStatus: 200,
        dom: DOMLoginSignals(hasLoginModal: true, hasSubstantialContent: true)
    )
    #expect(modal.kind == .login)
}

// MARK: - Negative / false-positive guard tests

@Test func avoidsFalsePositivesOnContentSignupAndPasswordChange() {
    // Normal article page with substantial content
    let article = LoginDetector.evaluate(
        requestedURL: "https://example.com/blog/login-security",
        finalURL: "https://example.com/blog/login-security",
        httpStatus: 200,
        dom: DOMLoginSignals(hasSubstantialContent: true)
    )
    #expect(article == .none)

    // Docs page about auth
    let docs = LoginDetector.evaluate(
        requestedURL: "https://example.com/docs/auth",
        finalURL: "https://example.com/docs/auth",
        httpStatus: 200,
        dom: DOMLoginSignals(hasSubstantialContent: true)
    )
    #expect(docs == .none)

    // Signup page with autocomplete="new-password"
    let signup = LoginDetector.evaluate(
        requestedURL: "https://example.com/signup",
        finalURL: "https://example.com/signup",
        httpStatus: 200,
        dom: DOMLoginSignals(hasVisiblePasswordInput: true, hasNewPasswordAutocomplete: true)
    )
    #expect(signup == .none)

    // Password-change settings page (current + new password)
    let passwordChange = LoginDetector.evaluate(
        requestedURL: "https://example.com/settings/security",
        finalURL: "https://example.com/settings/security",
        httpStatus: 200,
        dom: DOMLoginSignals(
            hasVisiblePasswordInput: true,
            hasCurrentPasswordAutocomplete: true,
            hasNewPasswordAutocomplete: true,
            isSignupOrPasswordChange: true
        )
    )
    #expect(passwordChange == .none)
}

// MARK: - JavaScriptCore probeScript syntax & DOM behavior tests

@Test func probeScriptValidatesSyntaxAndEmptyDocumentInJSC() throws {
    let context = try #require(JSContext())
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }

    // Without document defined, the IIFE must still parse and return valid empty JSON.
    let raw = try #require(context.evaluateScript(LoginDetector.probeScript)?.toString())
    #expect(exception == nil, "syntax/eval error: \(exception ?? "")")
    let signals = try JSONDecoder().decode(DOMLoginSignals.self, from: Data(raw.utf8))
    #expect(signals == DOMLoginSignals())
}

@Test func probeScriptDetectsPasswordAndShadowDOMForms() throws {
    let signals = try runProbe("""
    [
      makeEl('form', {}, [
        makeEl('input', { type: 'email', autocomplete: 'username' }),
        makeEl('input', { type: 'password', autocomplete: 'current-password' }),
        makeEl('button', { type: 'submit' }, [makeText('Sign in')]),
      ])
    ]
    """)
    #expect(signals.hasVisiblePasswordInput)
    #expect(signals.hasCurrentPasswordAutocomplete)
    #expect(!signals.isSignupOrPasswordChange)

    let shadowSignals = try runProbe("""
    [
      makeEl('auth-widget', {}, [], {
        shadowRoot: {
          childNodes: [
            makeEl('input', { type: 'password', autocomplete: 'current-password' })
          ]
        }
      })
    ]
    """)
    #expect(shadowSignals.hasVisiblePasswordInput)
    #expect(shadowSignals.hasCurrentPasswordAutocomplete)
}

@Test func probeScriptIgnoresHiddenAndOffscreenPasswordInputs() throws {
    let signals = try runProbe("""
    [
      makeEl('input', { type: 'password' }, [], { _hidden: true }),
      makeEl('input', { type: 'password' }, [], { _display: 'none' }),
      makeEl('input', { type: 'password' }, [], { _visibility: 'hidden' }),
      makeEl('input', { type: 'password' }, [], { _opacity: '0' }),
      makeEl('input', { type: 'password' }, [], { _rect: { left: -9999, top: 0, right: -9899, bottom: 30, width: 100, height: 30 } }),
      makeEl('input', { type: 'password' }, [], { _rect: { left: 0, top: 0, right: 1, bottom: 1, width: 1, height: 1 } }),
    ]
    """)
    #expect(!signals.hasVisiblePasswordInput)
    let verdict = LoginDetector.evaluate(
        requestedURL: "https://example.com/",
        finalURL: "https://example.com/",
        httpStatus: 200,
        dom: signals
    )
    #expect(verdict == .none)
}

@Test func probeScriptDetectsTwoStepOTPSSOModalAndGuards() throws {
    // Two-step email form
    let twoStep = try runProbe("""
    [
      makeEl('h1', {}, [makeText('Sign in')]),
      makeEl('form', {}, [
        makeEl('input', { type: 'email', name: 'email', placeholder: 'Work email' }),
        makeEl('button', { type: 'submit' }, [makeText('Next')]),
      ])
    ]
    """)
    #expect(twoStep.hasTwoStepEmailForm)
    #expect(!twoStep.hasVisiblePasswordInput)

    // OTP / MFA form
    let otp = try runProbe("""
    [
      makeEl('form', {}, [
        makeEl('input', { type: 'text', autocomplete: 'one-time-code', inputmode: 'numeric', maxlength: '6' }),
        makeEl('button', { type: 'submit' }, [makeText('Verify')]),
      ])
    ]
    """)
    #expect(otp.hasOTPInput)

    // SSO wall
    let sso = try runProbe("""
    [
      makeEl('main', {}, [
        makeEl('h1', {}, [makeText('Welcome back')]),
        makeEl('button', {}, [makeText('Continue with Google')]),
        makeEl('button', {}, [makeText('Continue with Okta')]),
      ])
    ]
    """)
    #expect(sso.hasSSOWall)

    // Blocking login modal over content
    let longText = String(repeating: "Article paragraph content with many words to read. ", count: 20)
    let modal = try runProbe("""
    [
      makeEl('article', {}, [makeText(\(PageScripts.jsString(longText)))]),
      makeEl('div', { role: 'dialog', 'aria-modal': 'true' }, [
        makeEl('h2', {}, [makeText('Please sign in to continue')]),
        makeEl('button', {}, [makeText('Sign in')]),
      ])
    ]
    """)
    #expect(modal.hasSubstantialContent)
    #expect(modal.hasLoginModal)

    // Content article with navbar "Sign in" link -> no login signals
    let article = try runProbe("""
    [
      makeEl('header', {}, [
        makeEl('nav', {}, [
          makeEl('a', { href: '/login' }, [makeText('Sign in')]),
          makeEl('button', {}, [makeText('Continue with Google')]),
        ])
      ]),
      makeEl('article', {}, [makeText(\(PageScripts.jsString(longText)))])
    ]
    """)
    #expect(article.hasSubstantialContent)
    #expect(!article.hasVisiblePasswordInput)
    #expect(!article.hasSSOWall)
    #expect(!article.hasLoginModal)
    #expect(!article.hasTwoStepEmailForm)
    #expect(LoginDetector.evaluate(requestedURL: nil, finalURL: "https://example.com/news/1", httpStatus: 200, dom: article) == .none)

    // Signup page
    let signup = try runProbe("""
    [
      makeEl('h1', {}, [makeText('Create an account')]),
      makeEl('form', {}, [
        makeEl('input', { type: 'email', autocomplete: 'email' }),
        makeEl('input', { type: 'password', autocomplete: 'new-password' }),
        makeEl('button', { type: 'submit' }, [makeText('Sign up')]),
      ])
    ]
    """)
    #expect(signup.hasNewPasswordAutocomplete)
    #expect(signup.isSignupOrPasswordChange)
    #expect(LoginDetector.evaluate(requestedURL: nil, finalURL: "https://example.com/signup", httpStatus: 200, dom: signup) == .none)

    // Password-change settings form
    let pwChange = try runProbe("""
    [
      makeEl('h1', {}, [makeText('Change password')]),
      makeEl('form', {}, [
        makeEl('input', { type: 'password', autocomplete: 'current-password', name: 'old_password' }),
        makeEl('input', { type: 'password', autocomplete: 'new-password', name: 'new_password' }),
        makeEl('button', { type: 'submit' }, [makeText('Update password')]),
      ])
    ]
    """)
    #expect(pwChange.isSignupOrPasswordChange)
    #expect(LoginDetector.evaluate(requestedURL: nil, finalURL: "https://example.com/settings/password", httpStatus: 200, dom: pwChange) == .none)
}
