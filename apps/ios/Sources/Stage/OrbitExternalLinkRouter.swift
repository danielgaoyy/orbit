import SafariServices
import UIKit

/// Universal, first-principles external link router for Orbit iOS.
///
/// Zero vendor/domain hardcoding:
/// 1. Public `http(s)` links first probe OS-registered Universal Links (`[.universalLinksOnly: true]`).
///    If a native app owns the domain, iOS hands off directly to that app.
/// 2. Otherwise (including private enterprise domains and local/LAN dev URLs), presents an
///    `SFSafariViewController` stacked directly on the topmost presented `UIViewController` so it
///    preserves login cookies across sessions, supports AutoFill/Passkeys/SSO, and NEVER dismisses
///    currently open Orbit modal sheets (Board, `/btw`, File Preview, Git Diff, Dev Scripts).
/// 3. `mailto:` and explicit `.externalBrowser` requests delegate straight to `UIApplication.shared.open`.
@MainActor
public enum OrbitExternalLinkRouter {
    public static func open(
        _ url: URL,
        mode: OrbitExternalLinkMode = .smart,
        controlTintColor: UIColor? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        let raw = url.absoluteString
        guard !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            completion?(false)
            return
        }
        let classification = OrbitExternalLinkLogic.classify(raw)
        let steps = OrbitExternalLinkLogic.launchOrder(classification: classification, mode: mode)
        guard !steps.isEmpty else {
            completion?(false)
            return
        }
        runSteps(
            steps,
            index: 0,
            url: url,
            controlTintColor: controlTintColor,
            completion: completion
        )
    }

    private static func runSteps(
        _ steps: [OrbitExternalLinkLaunchStep],
        index: Int,
        url: URL,
        controlTintColor: UIColor?,
        completion: ((Bool) -> Void)?
    ) {
        guard index < steps.count else {
            completion?(false)
            return
        }

        switch steps[index] {
        case .universalLinkOnly:
            UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
                if opened {
                    completion?(true)
                } else {
                    Task { @MainActor in
                        runSteps(
                            steps,
                            index: index + 1,
                            url: url,
                            controlTintColor: controlTintColor,
                            completion: completion
                        )
                    }
                }
            }

        case .inAppSafari:
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty,
                  let presenter = topMostPresenter() else {
                runSteps(
                    steps,
                    index: index + 1,
                    url: url,
                    controlTintColor: controlTintColor,
                    completion: completion
                )
                return
            }

            let config = SFSafariViewController.Configuration()
            config.entersReaderIfAvailable = false
            config.barCollapsingEnabled = true

            let safari = SFSafariViewController(url: url, configuration: config)
            safari.dismissButtonStyle = .close
            safari.modalPresentationStyle = .pageSheet
            if let tint = controlTintColor {
                safari.preferredControlTintColor = tint
            }
            presenter.present(safari, animated: true) {
                completion?(true)
            }

        case .systemBrowser:
            UIApplication.shared.open(url, options: [:]) { opened in
                completion?(opened)
            }
        }
    }

    private static func topMostPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        let keyWindow = activeScene?.windows.first { $0.isKeyWindow }
            ?? activeScene?.windows.first { !$0.isHidden }
        guard var current = keyWindow?.rootViewController else {
            return nil
        }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        if current.presentedViewController != nil
            || current.isBeingDismissed
            || current.isBeingPresented
            || current.viewIfLoaded?.window == nil
            || current is SFSafariViewController {
            return nil
        }
        return current
    }
}
