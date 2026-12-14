import Foundation

/// Started with a known command (`appcat rules`, `appcat open …`), the app binary runs as the
/// command-line tool and exits without starting the UI. Otherwise it starts the menu bar app.
@main
enum AppCatMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if AppCatCLI.handles(args) {
            reexecFromBundleIfSymlinked()
            exit(MainActor.assumeIsolated { AppCatCLI.run(args) })
        }
        AppCatApp.main()
    }

    /// Run through a symlink (`/usr/local/bin/appcat`), the binary does not find its bundle, so the
    /// bundle id, settings domain and app channel would be wrong. Start again from the real path.
    private static func reexecFromBundleIfSymlinked() {
        guard Bundle.main.bundleIdentifier == nil, let path = Bundle.main.executablePath else { return }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard real != path else { return }
        var argv: [UnsafeMutablePointer<CChar>?] = ([real] + CommandLine.arguments.dropFirst()).map { strdup($0) }
        argv.append(nil)
        execv(real, argv)
    }
}
