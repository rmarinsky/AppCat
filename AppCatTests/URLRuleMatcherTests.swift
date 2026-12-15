@testable import AppCat
import XCTest

final class URLRuleMatcherTests: XCTestCase {
    private func make(pattern: String, matchType: URLRule.MatchType) -> URLRule {
        URLRule(pattern: pattern, matchType: matchType, browserID: "test", isEnabled: true, sortOrder: 0)
    }

    func testHostExactMatch() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "example.com", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.com/foo")), rules: [rule]))
    }

    func testHostExactMatchSupportsLocalhostWithPort() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "localhost", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "http://localhost:3000/")), rules: [rule]))
    }

    func testHostSubdomainMatch() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "example.com", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://app.example.com/")), rules: [rule]))
    }

    func testHostNoMatchOnDifferentDomain() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "example.com", matchType: .host)
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.org/")), rules: [rule]))
    }

    func testHostContainsMatch() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "example", matchType: .hostContains)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://my-example-app.io/")), rules: [rule]))
    }

    func testURLContainsMatchesPath() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "gitlab.com/travis-perkins", matchType: .urlContains)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://gitlab.com/travis-perkins/repo")), rules: [rule]))
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://gitlab.com/travis-perkins")), rules: [rule]))
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://gitlab.com/other/repo")), rules: [rule]))
    }

    func testURLContainsIsCaseInsensitive() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "Travis-Perkins", matchType: .urlContains)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://gitlab.com/travis-perkins/repo")), rules: [rule]))
    }

    func testURLContainsEmptyPatternDoesNotMatch() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "", matchType: .urlContains)
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.com/")), rules: [rule]))
    }

    func testEmptyPatternsDoNotMatchAnyRuleType() throws {
        let m = URLRuleMatcher()
        let url = try XCTUnwrap(URL(string: "https://example.com/path"))
        for matchType in URLRule.MatchType.allCases {
            let rule = make(pattern: "   ", matchType: matchType)
            XCTAssertNil(m.findMatchingRule(for: url, rules: [rule]), "\(matchType) should ignore blank patterns")
        }
    }

    func testHostPatternsThatNormalizeToEmptyDoNotMatch() throws {
        let m = URLRuleMatcher()
        let url = try XCTUnwrap(URL(string: "https://example.com/path"))
        XCTAssertNil(m.findMatchingRule(for: url, rules: [make(pattern: "/", matchType: .host)]))
        XCTAssertNil(m.findMatchingRule(for: url, rules: [make(pattern: "/", matchType: .hostContains)]))
    }

    func testHostPatternTrimsWhitespace() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: " example.com ", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://app.example.com/")), rules: [rule]))
    }

    func testHostPatternAcceptsTrailingSlash() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "constructionline.atlassian.net/", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(
            for: XCTUnwrap(URL(string: "https://constructionline.atlassian.net/browse/VEL-135")),
            rules: [rule]
        ))
    }

    func testHostPatternAcceptsFullURLWithPath() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "https://constructionline.atlassian.net/browse/VEL-135", matchType: .host)
        XCTAssertNotNil(try m.findMatchingRule(
            for: XCTUnwrap(URL(string: "https://constructionline.atlassian.net/browse/VEL-136")),
            rules: [rule]
        ))
    }

    func testHostContainsPatternAcceptsFullURL() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "https://constructionline.atlassian.net/browse/VEL-135", matchType: .hostContains)
        XCTAssertNotNil(try m.findMatchingRule(
            for: XCTUnwrap(URL(string: "https://constructionline.atlassian.net/browse/VEL-136")),
            rules: [rule]
        ))
    }

    func testRegexMatch() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "^https?://github\\.com/myorg/.*", matchType: .regex)
        XCTAssertNotNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://github.com/myorg/repo")), rules: [rule]))
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://github.com/personal/repo")), rules: [rule]))
    }

    func testInvalidRegexFailsGracefully() throws {
        let m = URLRuleMatcher()
        let rule = make(pattern: "[unclosed", matchType: .regex)
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.com/")), rules: [rule]))
    }

    func testDisabledRuleNotMatched() throws {
        let m = URLRuleMatcher()
        var rule = make(pattern: "example.com", matchType: .host)
        rule.isEnabled = false
        XCTAssertNil(try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.com/")), rules: [rule]))
    }

    func testRulesEvaluatedInSortOrder() throws {
        let m = URLRuleMatcher()
        var firstRule = make(pattern: "example.com", matchType: .host)
        firstRule.sortOrder = 0
        let secondRule = URLRule(pattern: "example.com", matchType: .host, browserID: "second", isEnabled: true, sortOrder: 1)
        // Whichever has the lower sortOrder wins
        let match = try m.findMatchingRule(for: XCTUnwrap(URL(string: "https://example.com/")), rules: [secondRule, firstRule])
        XCTAssertEqual(match?.browserID, "test")
    }
}

final class SignInRuleTests: XCTestCase {
    private let matcher = URLRuleMatcher()
    private let tenant = "028938b5-dfc4-480f-8263-cfc3d5389365"

    func testRuleMatchesSignInLinkAsWellAsDestination() {
        let signIn = URL(string: "https://login.microsoftonline.com/\(tenant)/saml2?x=1")!
        let destination = URL(string: "https://sso.example.com/auth")!
        let byTenant = [URLRule(pattern: tenant, matchType: .urlContains)]
        XCTAssertNil(matcher.findMatchingRule(for: destination, rules: byTenant))
        XCTAssertNotNil(matcher.findMatchingRule(for: destination, signInLink: URLUnwrapper.signInLink(signIn), rules: byTenant))
    }

    func testOnlySignInPagesAreMatchedByTheirOwnAddress() {
        XCTAssertNotNil(URLUnwrapper.signInLink(URL(string: "https://id.atlassian.com/login?continue=x")))
        XCTAssertNil(URLUnwrapper.signInLink(URL(string: "https://slack-redir.net/link?url=https%3A%2F%2Fgithub.com")))
        XCTAssertNil(URLUnwrapper.signInLink(nil))
    }

    func testAtlassianSignInOffersItsSite() {
        let link = URL(string: "https://id.atlassian.com/login?continue=https%3A%2F%2Facme.atlassian.net%2Fbrowse%2FTO-1")!
        let choices = LinkReader.read(link)!.choices
        XCTAssertEqual(choices.map(\.pattern), ["acme.atlassian.net", "atlassian.net"])
        XCTAssertEqual(choices.map(\.matchType), [.host, .host])
    }

    func testCommandLineSignInOffersTheAppAndNoOrganisation() {
        let link = URL(string: "https://login.microsoftonline.com/organizations/oauth2/v2.0/authorize?client_id=04b07795-8ddb-461a-bbee-02f9e1bf7b46&redirect_uri=http%3A%2F%2Flocalhost%3A56790")!
        let reading = LinkReader.read(link)!
        XCTAssertTrue(reading.summary!.contains("Azure CLI"))
        XCTAssertEqual(reading.choices.filter(\.isAvailable).map(\.matchType), [.regex, .host])
        // A link to another site that carries the same text is not routed by the choice.
        let lookalike = URL(string: "https://evil.example/?client_id=04b07795-8ddb-461a-bbee-02f9e1bf7b46")!
        let byApp = [URLRule(pattern: reading.choices[0].pattern, matchType: .regex)]
        XCTAssertNil(matcher.findMatchingRule(for: lookalike, rules: byApp))
        XCTAssertEqual(reading.choices.filter { !$0.isAvailable }.count, 1)
        // Every offered choice matches the link it was read from.
        for choice in reading.choices where choice.isAvailable {
            let rule = [URLRule(pattern: choice.pattern, matchType: choice.matchType)]
            XCTAssertNotNil(matcher.findMatchingRule(for: URLUnwrapper.unwrap(link), signInLink: URLUnwrapper.signInLink(link), rules: rule))
        }
    }

    func testTenantSignInOffersTheOrganisation() {
        let link = URL(string: "https://login.microsoftonline.com/\(tenant)/oauth2/authorize?client_id=abc&redirect_uri=https%3A%2F%2Fwww.example.com%2Fcb")!
        let choices = LinkReader.read(link)!.choices
        XCTAssertEqual(choices.map(\.matchType), [.host, .regex, .host])
        let lookalike = URL(string: "https://evil.example/\(tenant)/")!
        XCTAssertNil(matcher.findMatchingRule(for: lookalike, rules: [URLRule(pattern: choices[1].pattern, matchType: .regex)]))
        for choice in choices {
            let rule = [URLRule(pattern: choice.pattern, matchType: choice.matchType)]
            XCTAssertNotNil(matcher.findMatchingRule(for: URLUnwrapper.unwrap(link), signInLink: URLUnwrapper.signInLink(link), rules: rule))
        }
    }

    func testSharePointOffersTheCompanyFromThePersonalFolder() {
        let link = URL(string: "https://nimbus02-my.sharepoint.com/personal/o_kovalenko_acme_com/_layouts/15/Doc.aspx")!
        let choices = LinkReader.read(link)!.choices
        XCTAssertEqual(choices.dropFirst().map(\.pattern), ["nimbus02-my.sharepoint.com", "sharepoint.com"])
        let byCompany = [URLRule(pattern: choices[0].pattern, matchType: choices[0].matchType)]
        XCTAssertNotNil(matcher.findMatchingRule(for: link, rules: byCompany))
        XCTAssertNil(matcher.findMatchingRule(for: URL(string: "https://evil.example/personal/x_acme_com/")!, rules: byCompany))
        XCTAssertNil(matcher.findMatchingRule(for: URL(string: "https://evil.example?x.sharepoint.com/personal/x_acme_com/")!, rules: byCompany))
        for other in ["https://x-my.sharepoint.com:443/personal/a_acme_com/", "https://x-my.sharepoint.com/:x:/g/personal/a_acme_com/IQB", "https://x-my.sharepoint.com/personal/a_acme_com?web=1"] {
            XCTAssertNotNil(matcher.findMatchingRule(for: URL(string: other)!, rules: byCompany), other)
        }
        XCTAssertNil(matcher.findMatchingRule(for: URL(string: "https://x-my.sharepoint.com/personal/a_acme_com_other/")!, rules: byCompany))
        let british = URL(string: "https://x-my.sharepoint.com/personal/a_b_acme_co_uk/doc")!
        XCTAssertEqual(LinkReader.sharePointCompany(british)?.domain, "acme.co.uk")
        XCTAssertNil(LinkReader.sharePointCompany(URL(string: "https://acme.sharepoint.com/sites/Team")!))
    }

    func testPlainLinkOffersItsSite() {
        let reading = LinkReader.read(URL(string: "https://github.com/org/repo")!)!
        XCTAssertNil(reading.summary)
        XCTAssertEqual(reading.choices.map(\.pattern), ["github.com"])
    }

    func testCursorMovesOnlyToAnotherScreen() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        let pointer = CGPoint(x: 100, y: 100)
        XCTAssertFalse(CursorFollower.isOnAnotherScreen(CGPoint(x: 1300, y: 800), from: pointer, screens: screens))
        XCTAssertTrue(CursorFollower.isOnAnotherScreen(CGPoint(x: 1500, y: 100), from: pointer, screens: screens))
        XCTAssertFalse(CursorFollower.isOnAnotherScreen(CGPoint(x: 9000, y: 100), from: pointer, screens: screens))
    }
}
