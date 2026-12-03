import SwiftUI
import UIKit

/// The secure text field supplies the system's capture-excluded layer. If UIKit stops
/// providing that layer, no sensitive view is ever mounted into an ordinary layer.
struct FieldSecureScreen<Content: View>: UIViewControllerRepresentable {
    let visible: Bool
    let content: Content

    static var isSupported: Bool { canvas(in: secureField()) != nil }

    private static func secureField() -> UITextField {
        let field = UITextField()
        field.isSecureTextEntry = true
        return field
    }

    private static func canvas(in field: UITextField) -> UIView? {
        field.subviews.first { NSStringFromClass(type(of: $0)).hasSuffix("CanvasView") }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(visible: visible, content: content)
    }

    final class Controller: UIViewController {
        private let secureField = FieldSecureScreen.secureField()
        private var canvas: UIView?
        private var host: UIHostingController<Content>?
        private var visible = false
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let canvas = FieldSecureScreen.canvas(in: secureField) else { return }
            self.canvas = canvas
            canvas.translatesAutoresizingMaskIntoConstraints = false
            canvas.isUserInteractionEnabled = true
            view.addSubview(canvas)
            NSLayoutConstraint.activate([
                canvas.topAnchor.constraint(equalTo: view.topAnchor),
                canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
            registerForTraitChanges([UITraitSceneCaptureState.self]) { (self: Controller, _) in self.updateVisibility() }
            NotificationCenter.default.addObserver(self, selector: #selector(updateVisibility),
                                                   name: UIScreen.capturedDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(updateVisibility),
                                                   name: UIScene.didActivateNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(hideForDeactivation(_:)),
                                                   name: UIScene.willDeactivateNotification, object: nil)
            #if FIELD_TEST_HOOKS
            if CommandLine.arguments.contains("--field-test-capture-state") {
                traitOverrides.sceneCaptureState = .active
            }
            #endif
            updateVisibility()
        }

        func update(visible: Bool, content: Content) {
            loadViewIfNeeded()
            guard let canvas else { return }
            self.visible = visible
            if let host {
                host.rootView = content
            } else {
                let host = UIHostingController(rootView: content)
                self.host = host
                addChild(host)
                host.view.backgroundColor = .black
                host.view.translatesAutoresizingMaskIntoConstraints = false
                canvas.addSubview(host.view)
                NSLayoutConstraint.activate([
                    host.view.topAnchor.constraint(equalTo: canvas.topAnchor),
                    host.view.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
                    host.view.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
                    host.view.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
                ])
                host.didMove(toParent: self)
            }
            updateVisibility()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateVisibility()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updateVisibility()
        }

        @objc private func hideForDeactivation(_ notification: Notification) {
            if let scene = view.window?.windowScene, notification.object as? UIScene === scene {
                canvas?.isHidden = true
            }
        }

        @objc private func updateVisibility() {
            let window = view.window
            canvas?.isHidden = !visible || window?.windowScene?.activationState != .foregroundActive
                || window?.screen.isCaptured == true || traitCollection.sceneCaptureState == .active
        }
    }
}

struct FieldSecretField: UIViewRepresentable {
    let title: String
    @Binding var text: String
    var wordEntry = false
    var onFocus: (() -> Void)?

    func makeUIView(context: Context) -> Input {
        let input = Input()
        input.isSecureTextEntry = true
        input.textContentType = UITextContentType(rawValue: "")
        input.autocorrectionType = .no
        input.spellCheckingType = .no
        input.smartDashesType = .no
        input.smartQuotesType = .no
        input.smartInsertDeleteType = .no
        input.autocapitalizationType = .none
        input.keyboardType = wordEntry ? .asciiCapable : .default
        input.borderStyle = .roundedRect
        input.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.delegate = context.coordinator
        input.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return input
    }

    func updateUIView(_ input: Input, context: Context) {
        context.coordinator.parent = self
        input.attributedPlaceholder = wordEntry ? nil : NSAttributedString(
            string: title, attributes: [.foregroundColor: UIColor.secondaryLabel]
        )
        input.accessibilityLabel = title
        if input.text != text { input.text = text }
    }

    static func dismantleUIView(_ input: Input, coordinator: Coordinator) {
        input.text = nil
        input.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Input: UITextField {
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

        // Secure entry already suppresses the system editing menu. Drop any edit-menu request explicitly.
        override func paste(_ sender: Any?) {}
        override func copy(_ sender: Any?) {}
        override func cut(_ sender: Any?) {}
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: FieldSecretField

        init(_ parent: FieldSecretField) { self.parent = parent }

        @objc func changed(_ input: UITextField) { parent.text = input.text ?? "" }

        func textFieldDidBeginEditing(_ textField: UITextField) { parent.onFocus?() }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }
    }
}
