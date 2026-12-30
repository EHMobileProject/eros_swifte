import EHModels
import EHNetwork
import EHParsing
import Foundation
import WebKit

/// Why the background WebView did not post the forum login form, or did not get the forum's answer to it.
///
/// Split by what came back, so the login screen can tell the user why (a 0.1.0 notarization review on an iPad was
/// rejected under 2.1(a) with nothing but "Could not reach the server.", which no one could trace afterwards): when the
/// forum answered but the background WebView could not use the answer (`handsOverToWebLogin`), the visible web login
/// takes over, where the user sees the page itself; only when nothing came back is the login a failure.
nonisolated enum WebPasswordLoginError: Error, Equatable {
    /// The forum wants a check that needs a person: the login page still showed a Cloudflare challenge when its time
    /// ran out, or the form was answered with any challenge (letting that one run would post the form again, or lose
    /// it).
    case needsWebLogin
    /// A page answered with a status other than 200 and 429 that is no challenge (Cloudflare's block page is a 403
    /// without `cf-mitigated: challenge`; a forum that is down answers 5xx).
    case refused(status: Int)
    /// No page the login can use came within the time: a page's time ran out without a challenge ever showing (the
    /// forum was slow, or did not answer at all), or it kept navigating (more than `BackgroundPage.maxNavigations`
    /// main-frame navigations). The load itself did not fail, so the forum may well answer the visible page.
    case noAnswer
    /// Nothing came back: a load error (offline, DNS, TLS, the web content process ended), the content rules not
    /// compiled within the time, a load the throttle refused while no pause is in force, or a UI testing launch
    /// without a test scheme (`offline`).
    case unreachable

    /// Whether the visible web login takes over (when it can be used): the forum answered, so the page itself may
    /// show the user what the background WebView could not use. Not for `.unreachable`: the page would not load
    /// either.
    var handsOverToWebLogin: Bool {
        switch self {
        case .needsWebLogin, .refused, .noAnswer: true
        case .unreachable: false
        }
    }
}

/// The password login (account A3b): a `BackgroundPage` on the session store opens the forum's login page, then posts
/// the login form (`EHRequests.passwordLogin`), and the store's site cookies are what the login gets.
///
/// The forum answers a URLSession POST of its form with a Cloudflare 403 (A4); user decision 2026-11-07: the form goes
/// through a WebView no one sees, and when the forum wants a check that needs a person, the visible web login takes
/// over. Nothing is injected into a page (the form is posted by `load`, not filled in by script), and no jar is
/// pushed: `AppEnvironment.prepareLogin()` cleared both sites' cookies from the store, so no earlier identity goes
/// along. The password is in the POST body only: never in a URL, a log, a property or a description; neither this
/// class nor `BackgroundPage` keeps the request.
@MainActor final class WebPasswordLogin {
    private let bridge: WebSessionBridge
    private let throttle: any RequestThrottle
    private let timeout: Duration
    private let loginPageURL: URL
    private let formURL: URL
    private let schemeHandler: (handler: any WKURLSchemeHandler, scheme: String)?
    private let offline: Bool
    private let breaker: SiteBreaker?

    /// `timeout` is each page's (the login page, then the form), and the content rules' compiling. `offline` (UI
    /// testing without a test scheme): `run` fails at once without a WebView or a request. `breaker`: the site notice
    /// the form's answer is goes to it (the forum's ban is the IP's, so both sites pause), and a load the throttle
    /// refused during a pause is thrown as the pause; nil: neither.
    ///
    /// 30 s by default: Cloudflare's non-interactive challenge on the login page took about 8 s on a fast device and
    /// network (A3b, docs/acceptance/parity.md §1.8-2), and the forum profile read, whose challenge did not finish
    /// within its first 20 s, got 60 s (§1.8-5); a review device on another network is slower. No longer: a page that
    /// runs out of time now hands over to the web login (`.needsWebLogin`, `.noAnswer`), so waiting longer only keeps
    /// the user looking at a spinner.
    init(
        bridge: WebSessionBridge, throttle: any RequestThrottle, timeout: Duration = .seconds(30),
        loginPageURL: URL = EHEndpoints.forumLoginReferer, formURL: URL = EHEndpoints.forumLogin,
        schemeHandler: (handler: any WKURLSchemeHandler, scheme: String)? = nil, offline: Bool = false,
        breaker: SiteBreaker? = nil
    ) {
        self.bridge = bridge
        self.throttle = throttle
        self.timeout = timeout
        self.loginPageURL = loginPageURL
        self.formURL = formURL
        self.schemeHandler = schemeHandler
        self.offline = offline
        self.breaker = breaker
    }

    /// The WebView store's site cookies after the form was posted, and the page it ended on.
    ///
    /// First the login page (a challenge may finish by itself; one still showing at the timeout → `.needsWebLogin`),
    /// then the form, where a challenge is refused (`.needsWebLogin`: letting it run would post the form again or lose
    /// it). A load the throttle refused while both sites are paused (`SiteBreaker.current()`; `BreakerThrottle` refuses
    /// the forum then) is `EHNetworkError.paused`, so the user is told until when. A 429 from either page is recorded
    /// with the breaker (at the forum's address: both sites pause for a minute, user decision 2026-11-08) and thrown as
    /// `EHNetworkError.issue(.tooManyRequests)`. Any other status of either page is `.refused(status:)` (a block page
    /// included); its time running out without a challenge, or too many navigations, `.noAnswer`; a load error, a
    /// load the throttle refused without a pause, or the rules not compiling within `timeout`, `.unreachable`. Every
    /// outcome of `BackgroundPage.load` is decided here by name, so a new one cannot fall into `.unreachable`
    /// unnoticed. Reading the store's cookies has the bridge's time (`WebStoreTimeout`). The WebView is closed
    /// whatever happens; a cancelled caller gets `CancellationError` at once, whatever WebKit is doing. Whether the
    /// forum took the password is up to the cookies (`AccountService`).
    ///
    /// When the form's answer leaves no signed-in identity in the store, the page is checked for a site notice before
    /// the cookies go on: a bare-text page (`BackgroundPage.bareText()`) that `ResponseClassifier` takes for one, an IP
    /// ban, is recorded with the breaker (at the forum's address: the ban is the IP's, so both sites pause) and thrown
    /// as `EHNetworkError.issue`, so a banned user is told so instead of being sent to check the password (and to try
    /// again). A page with markup is never taken for a notice.
    func run(username: String, password: String) async throws -> (cookies: [ParsedCookie], page: URL) {
        guard !offline else { throw WebPasswordLoginError.unreachable }
        try Task.checkCancellation()
        guard let rules = try await compileRules() else { throw WebPasswordLoginError.unreachable }
        try Task.checkCancellation()
        let page = BackgroundPage(
            dataStore: bridge.dataStore, rules: rules, throttle: throttle, schemeHandler: schemeHandler
        )
        defer { page.close() }

        let loginPage = await page.load(URLRequest(url: loginPageURL), allowsChallenge: true, timeout: timeout)
        try Task.checkCancellation()
        switch loginPage {
        case .loaded: break
        // `.challenged` cannot come from a load that allows a challenge; named so the switch has no default.
        case .challengeTimedOut, .challenged: throw WebPasswordLoginError.needsWebLogin
        case .throttled: throw await refusal()
        case .httpStatus(429): throw await tooManyRequests()
        case .httpStatus(let status): throw WebPasswordLoginError.refused(status: status)
        case .timedOut, .tooManyNavigations: throw WebPasswordLoginError.noAnswer
        case .failed: throw WebPasswordLoginError.unreachable
        }

        var form = EHRequests.passwordLogin(username: username, password: password).webViewRequest()
        form.url = formURL
        let posted = await page.load(form, allowsChallenge: false, timeout: timeout)
        try Task.checkCancellation()
        switch posted {
        case .loaded: break
        case .challenged, .challengeTimedOut: throw WebPasswordLoginError.needsWebLogin
        case .throttled: throw await refusal()
        case .httpStatus(429): throw await tooManyRequests()
        case .httpStatus(let status): throw WebPasswordLoginError.refused(status: status)
        case .timedOut, .tooManyNavigations: throw WebPasswordLoginError.noAnswer
        case .failed: throw WebPasswordLoginError.unreachable
        }
        let cookies = try await bridge.siteCookies()
        if !Self.holdsIdentity(cookies), let text = await page.bareText() {
            try Task.checkCancellation()
            let host = (page.url ?? formURL).host()
            if let issue = ResponseClassifier.issue(status: 200, body: Data(text.utf8), expectsJSON: false, host: host) {
                _ = await breaker?.record(issue, at: EHEndpoints.forumsBaseURL)
                throw EHNetworkError.issue(issue)
            }
        }
        // Cancelled while the cookies or the page's text were read (`bareText()` gives nil at once then, so the check
        // above may not have run): the caller gets `CancellationError`, as documented, not the cookies.
        try Task.checkCancellation()
        return (cookies, page.url ?? formURL)
    }

    /// The content rules, compiled within `timeout`; nil when WebKit refuses them or does not answer in time. A
    /// cancelled caller gets `CancellationError` at once.
    private func compileRules() async throws -> WKContentRuleList? {
        do {
            return try await WebKitDeadline.run(timeout) { await BackgroundPage.compileRules() }
        } catch is WebKitDeadline.TimedOut {
            return nil
        }
    }

    /// A 429 from the forum: recorded with the breaker at the forum's address (both sites pause), and thrown.
    private func tooManyRequests() async -> any Error {
        _ = await breaker?.record(.tooManyRequests, at: EHEndpoints.forumsBaseURL)
        return EHNetworkError.issue(.tooManyRequests)
    }

    /// What a load the throttle refused is thrown as: the pause in force (`BackgroundPage` reports any throttle error
    /// as `.throttled`, so the breaker is asked), or `.unreachable` when there is none (the request never went out, so
    /// the forum did not answer: no handing over).
    private func refusal() async -> any Error {
        if let pause = await breaker?.current() { return EHNetworkError.paused(pause) }
        return WebPasswordLoginError.unreachable
    }

    /// Whether `cookies` hold a signed-in identity: an `ipb_member_id` that is a number other than 0, and an
    /// `ipb_pass_hash`, neither a deletion (the forum sets `ipb_member_id=0` for a guest).
    private static func holdsIdentity(_ cookies: [ParsedCookie]) -> Bool {
        let live = cookies.filter { !$0.isDeletion }
        let member = live.last { $0.name == CookieNames.memberID }?.value ?? ""
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let isMember = !member.isEmpty && member.utf8.allSatisfy(digits.contains) && member.contains { $0 != "0" }
        return isMember && live.contains { $0.name == CookieNames.passHash }
    }
}
