// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Which way the app may turn. The app follows the device, except while a landscape game is on screen:
/// Geometry Dash is a landscape game, and a fixed-size surface cannot follow a rotation.
enum HuskOrientation {
    static var standard: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : [.portrait, .landscapeLeft, .landscapeRight]
    }
    static var mask: UIInterfaceOrientationMask = standard

    /// Allow only `new`, and turn the screen to it if it is not already there.
    ///
    /// A game's screen asks as it appears, while its full-screen cover is still being presented, and iOS can refuse then
    /// ("Supported: portrait") because it has not yet asked the cover what it allows. So a refusal is retried a few times,
    /// a moment apart, for as long as `new` is still what is wanted.
    @MainActor static func set(_ new: UIInterfaceOrientationMask, attempt: Int = 0) {
        mask = new
        guard #available(iOS 16, *) else {
            // iOS 15 asks the view controllers again when the device turns; nudge it to ask now
            UIViewController.attemptRotationToDeviceOrientation()
            return
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            if #available(iOS 16.0, *) {
                huskRequestGeometryUpdate(scene, new) { error in
                    HuskLog.log("ui", "orientation change refused (attempt \(attempt + 1)): \(error.localizedDescription)")
                    guard attempt < 5 else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        if mask == new { set(new, attempt: attempt + 1) }
                    }
                }
            } else {
                // iOS 15 and earlier have neither requestGeometryUpdate nor
                // setNeedsUpdateOfSupportedInterfaceOrientations. The delegate
                // method above already returns the new mask -- that half is
                // unchanged -- but iOS 15 only re-reads it when something asks
                // the device to rotate, which is what setting `orientation` on
                // UIDevice does. This is the long-standing KVO nudge rather than
                // a documented API; it is the only mechanism available below
                // iOS 16. The retry loop above does not apply, because it exists
                // to handle the refusal requestGeometryUpdate can return, which
                // has no equivalent here.
                var target: UIInterfaceOrientation = .portrait
                if new.contains(.landscapeRight) { target = .landscapeRight }
                else if new.contains(.landscapeLeft) { target = .landscapeLeft }
                else if new.contains(.portraitUpsideDown) { target = .portraitUpsideDown }
                UIDevice.current.setValue(target.rawValue, forKey: "orientation")
                HuskLog.log("ui", "orientation set to \(target.rawValue) via the iOS 15 path")
            }
        }
    }
}

final class HuskAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        HuskOrientation.mask
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The download session reconnects to whatever was running before Husk was closed or relaunched in the background.
        _ = Downloads.shared
        return true
    }

    /// iOS woke Husk because background downloads finished or need attention: handle them, then say so.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Downloads.sessionID else { completionHandler(); return }
        HuskLog.log("downloads", "woken for background download events")
        Downloads.shared.backgroundCompletion = completionHandler
    }
}

@main
struct HuskApp: App {
    @UIApplicationDelegateAdaptor(HuskAppDelegate.self) private var appDelegate

    init() {
        // `.scrollIndicators(_:axes:)` is iOS 16 and there is no SwiftUI
        // equivalent below it, so the four call sites that used it lost their
        // modifiers and the indicators came back. Restored here instead of at
        // each site: SwiftUI's ScrollView is a UIScrollView, and List is a
        // UICollectionView, so this reaches exactly the scroll views that asked
        // to be indicator-free and leaves every List alone. Set before any view
        // exists, which is why it is in init() rather than on the root view.
        UIScrollView.appearance().showsVerticalScrollIndicator = false
        UIScrollView.appearance().showsHorizontalScrollIndicator = false

        // Order matters. HuskLog redirects stderr, so anything that logs before
        // this point is lost -- and the JIT path is exactly what we cannot afford
        // to lose the first line of.
        HuskLog.start()
        HuskLog.logFootprint("app-launch")
        // Before anything asks a debugger for anything: was this process already marked as debugged (a jailbreak that allows JIT in apps)?
        JITBootstrap.noteLaunchState()
        HuskLog.log("jit", "debugged at launch: \(JITBootstrap.debuggedAtLaunch); TrollStore install: \(JITBootstrap.isInstalledWithTrollStore); jailbreak: \(JITBootstrap.isJailbroken); can grant its own JIT: \(JITBootstrap.canGrantOwnJIT)")

        // Then the trap guard: without it, any brk we issue when StikDebug is
        // absent kills the process outright rather than returning an error.
        JITBootstrap.installTrapGuard()

        // Copies of shared APKs that were never placed.
        IncomingFiles.clearLeftovers()

        // Game controllers, for the games the native runtime runs.
        Task { @MainActor in HuskGamepads.shared.start() }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                // An APK shared to Husk, or opened in it from Files.
                .onOpenURL { url in
                    // husk://open_app?unique_identifier=… from a Home Screen clip; anything else may be a shared APK
                    if GameLink.handle(url) { return }
                    if SigningCertificate.shared.handle(url) { return }   // husk://certificate from SideStore / AltStore
                    if !AppClip.handle(url) { IncomingFiles.shared.receive(url) }
                }
        }
    }
}
