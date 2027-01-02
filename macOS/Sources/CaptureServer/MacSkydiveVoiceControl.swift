import AppKit
import ApplicationServices
import Security
import WebRTCTransport

/// Only named voice controls are eligible. The launcher's unlabeled button ends the session.
enum MacSkydiveVoiceControl {
    enum Control: Equatable, Sendable {
        case startVoice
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
            // The phone reports the microphone state. A stopped session is also off.
            case .startVoice, .unmute: .muted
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
            // If the user stopped voice while we were expanding a launcher, respect that stop.
            if expanded && control == .startVoice { return .finish(.muted) }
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
        guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] else {
            return nil
        }
        guard let launcher = windows.first(where: {
            attribute($0, kAXTitleAttribute) as? String == "Skydive Launcher"
        }) else { return startVoiceButton(in: root, app: app) }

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

    /// The launcher disappears when voice ends. Only an explicit unmute may start it again.
    private static func startVoiceButton(in root: AXUIElement, app: NSRunningApplication) -> Button? {
        guard let bar = attribute(root, kAXMenuBarAttribute),
              CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let session = uniqueChild(of: bar as! AXUIElement, role: kAXMenuBarItemRole, title: "Session"),
              let menus = attribute(session, kAXChildrenAttribute) as? [AXUIElement], menus.count == 1,
              attribute(menus[0], kAXRoleAttribute) as? String == kAXMenuRole,
              let start = uniqueChild(of: menus[0], role: kAXMenuItemRole, title: "Start Voice"),
              let stop = uniqueChild(of: menus[0], role: kAXMenuItemRole, title: "Stop Skydive"),
              canStartVoice(start: start, stop: stop) else { return nil }

        let target = Target(element: start)
        let stopped = Target(element: stop)
        return Button(control: .startVoice) {
            guard !app.isTerminated,
                  canStartVoice(start: target.element, stop: stopped.element) else { return false }
            AXUIElementSetMessagingTimeout(target.element, 0.25)
            return AXUIElementPerformAction(target.element, kAXPressAction as CFString) == .success
        }
    }

    private static func uniqueChild(
        of parent: AXUIElement, role: String, title: String
    ) -> AXUIElement? {
        guard let children = attribute(parent, kAXChildrenAttribute) as? [AXUIElement],
              children.count <= 32 else { return nil }
        let matches = children.filter {
            attribute($0, kAXTitleAttribute) as? String == title &&
            attribute($0, kAXRoleAttribute) as? String == role
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func canStartVoice(start: AXUIElement, stop: AXUIElement) -> Bool {
        attribute(start, kAXTitleAttribute) as? String == "Start Voice" &&
        attribute(start, kAXEnabledAttribute) as? Bool == true &&
        attribute(stop, kAXTitleAttribute) as? String == "Stop Skydive" &&
        attribute(stop, kAXEnabledAttribute) as? Bool == false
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
