@testable import AppCat
import XCTest

final class URLUnwrapperTests: XCTestCase {
    private func unwrap(_ s: String) -> String {
        URLUnwrapper.unwrap(URL(string: s)!).absoluteString
    }

    // MARK: - Plain URLs are pass-through

    func testPlainURLUnchanged() {
        XCTAssertEqual(unwrap("https://github.com/orgA/repo"), "https://github.com/orgA/repo")
    }

    func testNoQueryParamsUnchanged() {
        XCTAssertEqual(unwrap("https://example.com/path"), "https://example.com/path")
    }

    // MARK: - Slack

    func testSlackRedirector() {
        let wrapped = "https://slack-redir.net/link?url=https%3A%2F%2Fgithub.com%2Forg%2Frepo&v=3"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/org/repo")
    }

    // MARK: - Slack OIDC desktop redirect (JWT login_hint)

    private func makeSlackOIDCJWT(targetURI: String) -> String {
        let header = ["alg": "RS256", "typ": "JWT"]
        let payload: [String: Any] = [
            "iss": "https://slack.com",
            "sub": "user@example.com",
            "aud": "1234567890.0987654321",
            "exp": 1_777_460_323,
            "iat": 1_777_460_316,
            "https://slack.com/target_uri": targetURI,
        ]
        return [header, payload]
            .map { try! JSONSerialization.data(withJSONObject: $0) }
            .map { $0.base64EncodedString() }
            .map { $0.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
            .joined(separator: ".")
            + ".fake-signature"
    }

    func testSlackOIDCJWTRedirect() {
        let target = "https://travisperkins.atlassian.net/wiki/spaces/QA/pages/123/Test"
        let jwt = makeSlackOIDCJWT(targetURI: target)
        let wrapped = "https://slack.com/openid/connect/login_initiate_redirect?login_hint=\(jwt)"
        XCTAssertEqual(unwrap(wrapped), target)
    }

    func testSlackOIDCNonRedirectPathUnchanged() {
        // No JWT in query → no unwrap, regardless of path
        let plain = "https://slack.com/messages/general"
        XCTAssertEqual(unwrap(plain), plain)
    }

    func testJWTHeuristicSurvivesHostOrPathChange() {
        // If Slack changes the host/path, we still unwrap as long as the JWT carries the claim
        let target = "https://github.com/foo"
        let jwt = makeSlackOIDCJWT(targetURI: target)
        XCTAssertEqual(unwrap("https://app.slack.com/some/new/path?login_hint=\(jwt)"), target)
        XCTAssertEqual(unwrap("https://workspace.slack.com/openid/v2/redirect?token=\(jwt)"), target)
    }

    func testGenericRedirectURIClaim() {
        // OIDC standard `redirect_uri` claim should also work
        let header = ["alg": "RS256", "typ": "JWT"]
        let payload: [String: Any] = ["redirect_uri": "https://example.org/dest"]
        let jwt = [header, payload]
            .map { try! JSONSerialization.data(withJSONObject: $0) }
            .map { $0.base64EncodedString().replacingOccurrences(of: "=", with: "") }
            .joined(separator: ".") + ".sig"
        XCTAssertEqual(unwrap("https://anything.example.com/x?login_hint=\(jwt)"), "https://example.org/dest")
    }

    func testJWTWithIssClaimDoesNotFalsePositive() {
        // A JWT with an `iss` claim (issuer URL) should NOT be treated as a redirect
        let header = ["alg": "RS256", "typ": "JWT"]
        let payload: [String: Any] = ["iss": "https://login.example.com", "sub": "user"]
        let jwt = [header, payload]
            .map { try! JSONSerialization.data(withJSONObject: $0) }
            .map { $0.base64EncodedString().replacingOccurrences(of: "=", with: "") }
            .joined(separator: ".") + ".sig"
        let plain = "https://example.com/auth?id_token=\(jwt)"
        XCTAssertEqual(unwrap(plain), plain)
    }

    func testSlackOIDCMissingTargetClaimReturnsOriginal() {
        let header = ["alg": "RS256", "typ": "JWT"]
        let payload: [String: Any] = ["iss": "https://slack.com", "sub": "no-target"]
        let jwt = [header, payload]
            .map { try! JSONSerialization.data(withJSONObject: $0) }
            .map { $0.base64EncodedString().replacingOccurrences(of: "=", with: "") }
            .joined(separator: ".") + ".sig"
        let wrapped = "https://slack.com/openid/connect/login_initiate_redirect?login_hint=\(jwt)"
        XCTAssertEqual(unwrap(wrapped), wrapped)
    }

    func testSlackOIDCMalformedJWTReturnsOriginal() {
        let wrapped = "https://slack.com/openid/connect/login_initiate_redirect?login_hint=not-a-jwt"
        XCTAssertEqual(unwrap(wrapped), wrapped)
    }

    // MARK: - Outlook Safe Links

    func testOutlookSafeLinks() {
        let wrapped = "https://nam11.safelinks.protection.outlook.com/?url=https%3A%2F%2Fgithub.com%2Fteam%2Fissue%2F123&data=05%7C..."
        XCTAssertEqual(unwrap(wrapped), "https://github.com/team/issue/123")
    }

    func testTeamsCDNSafeLinks() {
        let wrapped = "https://teams.public.onecdn.static.microsoft/evergreen-assets/safelinks/2/atp-safelinks.html"
            + "?url=https%3A%2F%2Fdev.azure.com%2Forg%2Fproj%2F_build%2Fresults%3FbuildId%3D512339%26view%3Dresults"
            + "&locale=en-us&dest=https%3A%2F%2Fteams.microsoft.com%2Fv2%2F"
        XCTAssertEqual(unwrap(wrapped), "https://dev.azure.com/org/proj/_build/results?buildId=512339&view=results")
    }

    func testTeamsCDNNonSafeLinksPathUnchanged() {
        let plain = "https://teams.public.onecdn.static.microsoft/evergreen-assets/other.html?url=https%3A%2F%2Fgithub.com"
        XCTAssertEqual(unwrap(plain), plain)
    }

    // MARK: - Instagram

    func testInstagramRedirector() {
        let wrapped = "https://l.instagram.com/?u=https%3A%2F%2Fgithub.com%2Ffoo&e=ABCDE"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/foo")
    }

    // MARK: - Facebook

    func testFacebookRedirector() {
        let wrapped = "https://l.facebook.com/l.php?u=https%3A%2F%2Fgithub.com%2Fbar&h=AT00000"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/bar")
    }

    // MARK: - Google search

    func testGoogleSearchRedirector() {
        let wrapped = "https://www.google.com/url?sa=t&url=https%3A%2F%2Fgithub.com%2Fbaz&usg=ABCDEF"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/baz")
    }

    func testGoogleNonRedirectPathUnchanged() {
        // /search should not be unwrapped
        let plain = "https://www.google.com/search?q=hello"
        XCTAssertEqual(unwrap(plain), plain)
    }

    // MARK: - YouTube

    func testYouTubeRedirector() {
        let wrapped = "https://www.youtube.com/redirect?q=https%3A%2F%2Fgithub.com%2Fqux&v=ABCD"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/qux")
    }

    func testYouTubeWatchPathUnchanged() {
        let plain = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        XCTAssertEqual(unwrap(plain), plain)
    }

    // MARK: - LinkedIn

    func testLinkedInRedirector() {
        let wrapped = "https://www.linkedin.com/redir/redirect?url=https%3A%2F%2Fgithub.com%2Flink"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/link")
    }

    // MARK: - Reddit

    func testRedditOutbound() {
        let wrapped = "https://out.reddit.com/?url=https%3A%2F%2Fgithub.com%2Frrr"
        XCTAssertEqual(unwrap(wrapped), "https://github.com/rrr")
    }

    // MARK: - Idempotence + recursion

    func testUnwrapIsIdempotent() {
        let plain = "https://github.com/foo"
        XCTAssertEqual(unwrap(plain), unwrap(unwrap(plain)))
    }

    func testNestedRedirectorsUnwrappedRecursively() throws {
        // Slack → Outlook Safe Links → final
        let inner = "https://nam11.safelinks.protection.outlook.com/?url=https%3A%2F%2Fgithub.com%2Ffinal"
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?+/:"))
        let encodedInner = try XCTUnwrap(inner.addingPercentEncoding(withAllowedCharacters: allowed))
        let outer = "https://slack-redir.net/link?url=\(encodedInner)"
        XCTAssertEqual(unwrap(outer), "https://github.com/final")
    }

    // MARK: - Malformed inputs

    func testMissingQueryParamReturnsOriginal() {
        let wrapped = "https://l.instagram.com/?nope=1"
        XCTAssertEqual(unwrap(wrapped), wrapped)
    }

    func testEmptyQueryParamReturnsOriginal() {
        let wrapped = "https://l.instagram.com/?u="
        XCTAssertEqual(unwrap(wrapped), wrapped)
    }

    func testInvalidTargetReturnsOriginal() {
        let wrapped = "https://l.instagram.com/?u=not-a-url"
        XCTAssertEqual(unwrap(wrapped), wrapped)
    }

    // MARK: - Sign-in pages

    func testAtlassianLoginUnwrapsNestedContinue() {
        let wrapped = "https://id.atlassian.com/login?application=jira&continue=https%3A%2F%2Fid.atlassian.com%2Fjoin%2Fuser-access%3Fresource%3Dx%26continue%3Dhttps%253A%252F%252Facme.atlassian.net%252Fbrowse%252FTO-1&orgId=1"
        XCTAssertEqual(unwrap(wrapped), "https://acme.atlassian.net/browse/TO-1")
    }

    func testMicrosoftLoginUnwrapsRedirectURI() {
        let wrapped = "https://login.microsoftonline.com/organizations/oauth2/v2.0/authorize?client_id=abc&redirect_uri=https%3A%2F%2Fwww.example.com%2Foauth%2Fcallback&scope=x"
        XCTAssertEqual(unwrap(wrapped), "https://www.example.com/oauth/callback")
    }

    func testSignInDestinationKeepsItsOwnEscapes() {
        let wrapped = "https://login.microsoftonline.com/organizations/oauth2/authorize?redirect_uri=https%3A%2F%2Fservice.example%2Fcb%3Fnext%3Da%2526b%253Dc"
        XCTAssertEqual(unwrap(wrapped), "https://service.example/cb?next=a%26b%3Dc")
    }

    func testMicrosoftLoginWithLocalRedirectUnchanged() {
        for redirect in ["http%3A%2F%2Flocalhost%3A56790", "http%3A%2F%2F127.0.0.1%3A8400", "http%3A%2F%2F127.0.0.2%3A8400", "msauth%3A%2F%2Fauth",
                         "https%3A%2F%2Flogin.microsoftonline.com%2Fcommon%2Foauth2%2Fnativeclient"] {
            let login = "https://login.microsoftonline.com/66b0f75e/oauth2/v2.0/authorize?client_id=abc&redirect_uri=\(redirect)"
            XCTAssertEqual(unwrap(login), login)
        }
    }

    func testMicrosoftSAMLLoginUnwrapsConsumerURL() throws {
        try assertSAML(#"<samlp:AuthnRequest AssertionConsumerServiceURL="https://sso.example.com/auth/1/sso" Destination="https://login.microsoftonline.com/t/saml2"/>"#,
                       unwrapsTo: "https://sso.example.com/auth/1/sso")
        try assertSAML("<samlp:AuthnRequest AssertionConsumerServiceURL = 'https://sso.example.com/sso?a=1&amp;b=2'/>",
                       unwrapsTo: "https://sso.example.com/sso?a=1&b=2")
    }

    private func assertSAML(_ xml: String, unwrapsTo expected: String) throws {
        let packed = try (Data(xml.utf8) as NSData).compressed(using: .zlib) as Data
        var comps = URLComponents(string: "https://login.microsoftonline.com/t/saml2")!
        comps.queryItems = [URLQueryItem(name: "SAMLRequest", value: packed.base64EncodedString())]
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        XCTAssertEqual(URLUnwrapper.unwrap(comps.url!).absoluteString, expected)
    }

    func testMicrosoftLoginWithoutDestinationUnchanged() {
        let login = "https://login.microsoftonline.com/common/oauth2/authorize?client_id=abc&SAMLRequest=notbase64"
        XCTAssertEqual(unwrap(login), login)
    }

    func testOversizedSAMLRequestIsNotInflated() throws {
        let xml = #"<a AssertionConsumerServiceURL="https://sso.example.com/sso"/>"# + String(repeating: " ", count: 50_000_000)
        let packed = try (Data(xml.utf8) as NSData).compressed(using: .zlib) as Data
        XCTAssertGreaterThan(packed.base64EncodedString().count, 8192)
        var comps = URLComponents(string: "https://login.microsoftonline.com/t/saml2")!
        comps.queryItems = [URLQueryItem(name: "SAMLRequest", value: packed.base64EncodedString())]
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let login = comps.url!
        XCTAssertEqual(URLUnwrapper.unwrap(login), login)
    }
}
