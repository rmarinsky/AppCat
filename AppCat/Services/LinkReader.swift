import Foundation

/// One way to match a link, offered in the rule editor in plain words.
struct RuleChoice: Equatable {
    let title: String
    let detail: String
    var pattern = ""
    var matchType = URLRule.MatchType.host
    /// False when the link lacks the part this choice needs; `detail` then says why.
    var isAvailable = true
}

struct LinkReading: Equatable {
    /// What the link is, when its address alone does not say (sign-in pages, wrappers).
    let summary: String?
    let choices: [RuleChoice]
}

/// Reads a link the way routing does and lists what a rule could match in it.
enum LinkReader {
    /// Microsoft apps that open a sign-in from the command line, by client ID.
    private static let microsoftApps = [
        "04b07795-8ddb-461a-bbee-02f9e1bf7b46": "Azure CLI",
        "1950a258-227b-4e31-a9cf-717495945fc2": "Azure PowerShell",
    ]

    /// Choices that match a part of the link are tied to its host, so a link to another
    /// site that merely contains the same text is not routed by them.
    private static let signInPrefix = "^https://login\\.microsoftonline\\.com(:\\d+)?/"

    private static func escaped(_ text: String) -> String {
        NSRegularExpression.escapedPattern(for: text)
    }

    static func read(_ raw: URL) -> LinkReading? {
        guard let rawHost = raw.host?.lowercased() else { return nil }
        let destination = URLUnwrapper.unwrap(raw)
        let host = destination.host?.lowercased() ?? rawHost

        if rawHost == URLUnwrapper.microsoftLoginHost {
            return microsoft(raw, destinationHost: destination == raw ? nil : host)
        }
        if rawHost == URLUnwrapper.atlassianLoginHost, destination != raw {
            return atlassian(host)
        }
        if host.hasSuffix(".sharepoint.com") {
            return sharePoint(destination, host: host)
        }
        return LinkReading(
            summary: destination == raw ? nil : String(localized: "Link that leads to \(host)"),
            choices: [thisSite(host)]
        )
    }

    private static func thisSite(_ host: String, title: String = String(localized: "This site")) -> RuleChoice {
        RuleChoice(title: title, detail: String(localized: "Links to \(host) and its subdomains."), pattern: host)
    }

    private static func atlassian(_ host: String) -> LinkReading {
        var choices = [RuleChoice(
            title: String(localized: "This Atlassian site"),
            detail: String(localized: "Sign-in links and direct links to this site."),
            pattern: host
        )]
        if host.hasSuffix(".atlassian.net") {
            choices.append(RuleChoice(
                title: String(localized: "Every Atlassian site"),
                detail: String(localized: "Any company on Atlassian, sign-in or direct."),
                pattern: "atlassian.net"
            ))
        }
        return LinkReading(summary: String(localized: "Atlassian sign-in that leads to \(host)"), choices: choices)
    }

    private static func microsoft(_ raw: URL, destinationHost: String?) -> LinkReading {
        let clientID = URLComponents(url: raw, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "client_id" }?.value?.lowercased()
        let appName = clientID.flatMap { microsoftApps[$0] }
        let tenant = raw.pathComponents.dropFirst().first.flatMap { UUID(uuidString: $0) == nil ? nil : $0.lowercased() }

        var choices: [RuleChoice] = []
        let summary: String
        if let destinationHost {
            summary = String(localized: "Microsoft sign-in asked by \(destinationHost)")
            choices.append(thisSite(destinationHost, title: String(localized: "The site that asked")))
        } else if let clientID {
            let name = appName ?? String(localized: "this app")
            summary = String(localized: "Microsoft sign-in started by \(name). It returns to this Mac, not to a site.")
            choices.append(RuleChoice(
                title: String(localized: "Sign-ins started by \(name)"),
                detail: String(localized: "Every login that this app opens."),
                pattern: signInPrefix + "[^?#]*\\?([^#]*&)?client_id=\(escaped(clientID))(&|#|$)",
                matchType: .regex
            ))
        } else {
            summary = String(localized: "Microsoft sign-in that names no site")
        }

        if let tenant {
            choices.append(RuleChoice(
                title: String(localized: "This organisation"),
                detail: String(localized: "Every sign-in for the Microsoft organisation \(String(tenant.prefix(8)))."),
                pattern: signInPrefix + escaped(tenant) + "/",
                matchType: .regex
            ))
        }
        choices.append(RuleChoice(
            title: String(localized: "Every Microsoft sign-in"),
            detail: String(localized: "Every link to the Microsoft sign-in page."),
            pattern: URLUnwrapper.microsoftLoginHost
        ))
        if tenant == nil {
            choices.append(RuleChoice(
                title: String(localized: "This organisation"),
                detail: String(localized: "This link does not name an organisation."),
                isAvailable: false
            ))
        }
        return LinkReading(summary: summary, choices: choices)
    }

    private static func sharePoint(_ url: URL, host: String) -> LinkReading {
        var choices: [RuleChoice] = []
        var summary: String?
        if let company = sharePointCompany(url) {
            summary = String(localized: "SharePoint file of a person at \(company.domain)")
            choices.append(RuleChoice(
                title: String(localized: "Files of people at \(company.domain)"),
                detail: String(localized: "Personal SharePoint files of this company."),
                pattern: company.pattern,
                matchType: .regex
            ))
        }
        choices.append(RuleChoice(
            title: String(localized: "This SharePoint"),
            detail: String(localized: "Only the address \(host)."),
            pattern: host
        ))
        choices.append(RuleChoice(
            title: String(localized: "Every SharePoint"),
            detail: String(localized: "Any company on SharePoint."),
            pattern: "sharepoint.com"
        ))
        return LinkReading(summary: summary, choices: choices)
    }

    /// `/personal/<name>_<company>_<tld>/…` names the owner's company: the last two parts of
    /// the folder, or three for domains like `company.co.uk`.
    static func sharePointCompany(_ url: URL) -> (domain: String, pattern: String)? {
        let path = url.pathComponents
        guard let index = path.firstIndex(of: "personal"), path.indices.contains(index + 1) else { return nil }
        let parts = path[index + 1].lowercased().split(separator: "_")
        let secondLevel: Set<Substring> = ["co", "com", "org", "net", "gov", "ac"]
        let count = parts.count > 3 && secondLevel.contains(parts[parts.count - 2]) ? 3 : 2
        guard parts.count > count else { return nil }
        let suffix = parts.suffix(count)
        let folder = escaped("_" + suffix.joined(separator: "_"))
        return (suffix.joined(separator: "."), "^https://[a-z0-9.-]+\\.sharepoint\\.com(:\\d+)?/([^?#]*/)?personal/[^/?#]*\(folder)(/|\\?|#|$)")
    }
}
