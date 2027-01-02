import AppKit
import ApplicationServices
import Security
import WebRTCTransport

/// Only the voice launcher's named controls are eligible. The adjacent unlabeled button
/// ends the session, so a changed or inaccessible launcher must fail closed.
enum MacSkydiveVoiceControl {
    enum Control: Equatable, Sendable {
        case expand(WebRTCSkydiveVoiceState)
        case mute
        case unmute

        init?(help: String, value: String?) {
            switch help {
            case "Mute microphone": self = .mute
            case "Unmute microphone": self = .unmute
            case "Expand voice input":
                switch value {
                case "Listening": self = .expand(.listening)
                case "Muted", "Microphone muted": self = .expand(.muted)
                default: return nil
                }
            default: return nil
            }
        }

        var state: WebRTCSkydiveVoiceState {
            switch self {
            case .expand(let state): state
            case .mute: .listening
            case .unmute: .muted
            }
        }
    }

    struct Operation {
        let command: WebRTCSkydiveVoiceCommand
        private var expanded = false
        private var pressed = false

        init(command: WebRTCSkydiveVoiceCommand) {
            self.command = command
        }

        enum Step: Equatable {
            case press, wait, finish(WebRTCSkydiveVoiceState)
        }

        mutating func next(_ control: Control?) -> Step {
            guard let control else {
                return expanded || pressed ? .wait : .finish(.unavailable)
            }
            if command == .status || (command == .mute && control.state == .muted)
                || (command == .unmute && control.state == .listening) {
                return .finish(control.state)
            }
            // AXPress can succeed before the accessibility tree updates. Never repeat a toggle.
            guard !pressed else { return .wait }
            if case .expand = control {
                guard !expanded else { return .wait }
                expanded = true
            } else {
                pressed = true
            }
            return .press
        }
    }

    struct Button: Sendable {
        let control: Control
        let pressIfUnchanged: @Sendable () -> Bool
    }

    private static let bundleID = "com.openai.sky.dive"

    static var isRunning: Bool {
        signedApplication() != nil
    }

    private static func signedApplication() -> NSRunningApplication? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard apps.count == 1, let app = apps.first, !app.isTerminated else { return nil }
        let text = #"identifier "com.openai.sky.dive" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
        var requirement: SecRequirement?
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: app.processIdentifier] as CFDictionary
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return app
    }

    /// AX queries run outside the screen service's authorization and capture locks.
    static func currentButton() async -> Button? {
        guard AXIsProcessTrusted(), let app = signedApplication() else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let launcher = windows.first(where: {
            attribute($0, kAXTitleAttribute) as? String == "Skydive Launcher"
        }) else { return nil }

        let deadline = ContinuousClock.now + .milliseconds(350)
        var elements = [launcher]
        var collapsed: Button?
        for _ in 0..<64 {
            guard let element = elements.popLast() else { return collapsed }
            guard ContinuousClock.now < deadline else { return nil }
            switch attribute(element, kAXRoleAttribute) as? String {
            case kAXWindowRole, kAXGroupRole, kAXButtonRole:
                if let control = voiceControl(element) {
                    let target = Target(element: element)
                    let button = Button(control: control) {
                        guard !app.isTerminated, voiceControl(target.element) == control else {
                            return false
                        }
                        // AppKit's click animation alone can take 100 ms.
                        AXUIElementSetMessagingTimeout(target.element, 0.25)
                        return AXUIElementPerformAction(
                            target.element, kAXPressAction as CFString
                        ) == .success
                    }
                    if case .expand = control {
                        collapsed = button
                    } else {
                        return button
                    }
                }
                let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                elements.append(contentsOf: children.reversed())
            default: break
            }
        }
        return nil
    }

    // This immutable AX reference is handed to the service once, for the final guarded press.
    private struct Target: @unchecked Sendable {
        let element: AXUIElement
    }

    private static func voiceControl(_ element: AXUIElement) -> Control? {
        guard attribute(element, kAXRoleAttribute) as? String == kAXButtonRole,
              attribute(element, kAXEnabledAttribute) as? Bool == true,
              let help = attribute(element, kAXHelpAttribute) as? String else { return nil }
        let value = help == "Expand voice input"
            ? attribute(element, kAXValueAttribute) as? String : nil
        return Control(help: help, value: value)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }
}
