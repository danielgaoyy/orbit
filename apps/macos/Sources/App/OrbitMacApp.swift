import AppKit

@main
enum OrbitMacAppMain {
    /// Strongly retains the AppKit delegate because `NSApplication.delegate` is weak.
    @MainActor
    private static var retainedDelegate: OrbitMacAppDelegate?

    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = OrbitMacAppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
