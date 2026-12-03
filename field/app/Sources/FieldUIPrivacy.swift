import SwiftUI
import UIKit

/// Install the blank cover synchronously in the hosting window before the app switcher snapshots it.
struct FieldPrivacyShield: UIViewRepresentable {
    func makeUIView(context: Context) -> Observer { Observer() }
    func updateUIView(_ uiView: Observer, context: Context) {}

    final class Observer: UIView {
        private let shield = UIView()
        private weak var shieldedWindow: UIWindow?

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            shield.backgroundColor = .black
            shield.isOpaque = true
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shield.accessibilityViewIsModal = true
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(sceneLeaving(_:)),
                                      name: UIScene.willDeactivateNotification, object: nil)
            notifications.addObserver(self, selector: #selector(sceneLeaving(_:)),
                                      name: UIScene.didEnterBackgroundNotification, object: nil)
            notifications.addObserver(self, selector: #selector(sceneReturned(_:)),
                                      name: UIScene.didActivateNotification, object: nil)
            notifications.addObserver(self, selector: #selector(appLeaving(_:)),
                                      name: UIApplication.willResignActiveNotification, object: nil)
            notifications.addObserver(self, selector: #selector(appReturned(_:)),
                                      name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if shieldedWindow !== window { shield.removeFromSuperview() }
            shieldedWindow = window
            if let window {
                if window.windowScene?.activationState == .foregroundActive { requestLandscape() }
                else { cover() }
            }
        }

        @objc private func sceneLeaving(_ notification: Notification) {
            guard let window, notification.object as? UIScene === window.windowScene else { return }
            cover()
            #if FIELD_TEST_HOOKS
            if notification.name == UIScene.willDeactivateNotification,
               shield.superview === window, window.subviews.last === shield,
               shield.frame == window.bounds, shield.isOpaque, !shield.isHidden {
                FileHandle.standardOutput.write(Data("FIELD_SHIELD window_covered=1\n".utf8))
            }
            #endif
        }

        @objc private func sceneReturned(_ notification: Notification) {
            guard notification.object as? UIScene === window?.windowScene else { return }
            shield.removeFromSuperview()
            requestLandscape()
        }

        @objc private func appLeaving(_ notification: Notification) { cover() }

        @objc private func appReturned(_ notification: Notification) {
            if window?.windowScene?.activationState == .foregroundActive { shield.removeFromSuperview() }
        }

        private func requestLandscape() {
            guard let window, let scene = window.windowScene,
                  scene.traitCollection.userInterfaceIdiom == .pad,
                  !scene.effectiveGeometry.interfaceOrientation.isLandscape else { return }
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
        }

        private func cover() {
            guard let window else { return }
            UIView.performWithoutAnimation {
                shield.frame = window.bounds
                if shield.superview !== window { window.addSubview(shield) }
                window.bringSubviewToFront(shield)
            }
        }
    }
}
