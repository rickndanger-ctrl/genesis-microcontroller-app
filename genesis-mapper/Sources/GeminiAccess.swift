import AppKit
import ApplicationServices
import Foundation

/// Pure Accessibility matching rules for the Gemini desktop app (`com.google.GeminiMacOS`).
/// Separated from AXUIElement so every rule is unit-tested without Gemini running.
enum GeminiUI {
    struct Node: Equatable {
        var role: String
        var title: String
        var description: String
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0

        var label: String { !title.isEmpty ? title : description }
    }

    static let voiceStartLabels: Set<String> = ["start voice mode", "voice mode"]
    static let voiceStopLabels: Set<String> = ["stop voice mode", "end voice mode", "exit voice mode", "leave voice mode"]
    static let rowStopLabel = "Stop execution"

    /// Gemini's web area titles an open chat as "<Chat Title> - <Project or Outside of Project> - Antigravity".
    static func isOpenChat(webAreaTitle: String, chatTitle: String) -> Bool {
        let trimmed = chatTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return webAreaTitle == trimmed || webAreaTitle.hasPrefix(trimmed + " - ")
    }

    /// Sidebar links whose label matches the exact chat title.
    static func sidebarLinkIndices(in nodes: [Node], title: String) -> [Int] {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return nodes.indices.filter { nodes[$0].role == "AXLink" && nodes[$0].label == trimmed }
    }

    /// The row-level "Stop execution" button sitting horizontally inside and vertically aligned with a sidebar link.
    static func rowStopButtonIndex(in nodes: [Node], forLinkAt linkIndex: Int) -> Int? {
        guard nodes.indices.contains(linkIndex) else { return nil }
        let link = nodes[linkIndex]
        let matches = nodes.indices.filter { idx in
            let n = nodes[idx]
            guard n.role == "AXButton", n.label == rowStopLabel else { return false }
            let dy = abs((n.y + n.height / 2) - (link.y + link.height / 2))
            let withinX = link.width <= 0 || (n.x >= link.x - 4 && n.x <= link.x + link.width + 80)
            return dy <= 16 && withinX
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Composer Cancel/Stop button shown while the currently open chat is running.
    static func composerStopIndices(in nodes: [Node]) -> [Int] {
        nodes.indices.filter { idx in
            let n = nodes[idx]
            guard n.role == "AXButton" else { return false }
            return n.label == "Cancel (⌃C)" || n.label.hasPrefix("Cancel (") || n.label == "Stop"
        }
    }

    static func voiceStartIndices(in nodes: [Node]) -> [Int] {
        nodes.indices.filter { nodes[$0].role == "AXButton" && voiceStartLabels.contains(nodes[$0].label.lowercased()) }
    }

    static func voiceStopIndices(in nodes: [Node]) -> [Int] {
        nodes.indices.filter { nodes[$0].role == "AXButton" && voiceStopLabels.contains(nodes[$0].label.lowercased()) }
    }

    /// Locates the desktop control for a supported Gemini action ID.
    static func actionTargetIndices(in nodes: [Node], actionID: String) -> [Int] {
        switch actionID {
        case "newChat":
            // Prefer the top-bar button (smallest y), falling back to the sidebar link.
            let buttons = nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "New Conversation" }
            if let top = buttons.min(by: { nodes[$0].y < nodes[$1].y }) { return [top] }
            let links = nodes.indices.filter { nodes[$0].role == "AXLink" && nodes[$0].label == "New Conversation" }
            return links.count == 1 ? links : []
        case "toggleSidebar":
            return nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "Toggle Sidebar" }
        case "searchChats":
            return nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "Search Conversations" }
        case "goBack":
            return nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "Go Back" }
        case "goForward":
            return nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "Go Forward" }
        case "sessionDetails":
            return nodes.indices.filter { nodes[$0].role == "AXButton" && nodes[$0].label == "Toggle Side Panel" }
        case "modelAndEffort":
            return nodes.indices.filter { nodes[$0].role == "AXPopUpButton" && nodes[$0].label.hasPrefix("Select model") }
        case "permissionOptions":
            return nodes.indices.filter { nodes[$0].role == "AXPopUpButton" && nodes[$0].label.hasPrefix("Agent permissions") }
        case "addAttachment":
            return nodes.indices.filter { nodes[$0].role == "AXPopUpButton" && nodes[$0].label == "Add context" }
        default:
            return []
        }
    }
}

/// Drives the Gemini desktop app through macOS Accessibility for controls not exposed by the CLI:
/// Voice mode (`nativeVoice`), Stop (`stop`), switching the visible chat, and toolbar/composer actions.
final class GeminiAccess {
    static let bundle = GeminiChatList.bundle

    struct Outcome {
        let status: String
        let message: String
        static func confirmed(_ message: String) -> Outcome { Outcome(status: "confirmed", message: message) }
        static func failed(_ message: String) -> Outcome { Outcome(status: "failed", message: message) }
        static func uncertain(_ message: String) -> Outcome { Outcome(status: "uncertain", message: message) }
    }

    struct Snapshot {
        let webAreaTitle: String
        let elements: [AXUIElement]
        let nodes: [GeminiUI.Node]
    }

    var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first { !$0.isTerminated }
    }

    private func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.35)
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &out) == .success ? out : nil
    }

    private func string(_ element: AXUIElement, _ key: String) -> String {
        (value(element, key) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func frame(_ element: AXUIElement) -> CGRect {
        var pt = CGPoint.zero, sz = CGSize.zero
        if let p = value(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID() {
            AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        }
        if let s = value(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() {
            AXValueGetValue(s as! AXValue, .cgSize, &sz)
        }
        return CGRect(origin: pt, size: sz)
    }

    private func mainWindow() -> AXUIElement? {
        guard let pid = app?.processIdentifier else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.5)
        _ = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if let focused = value(root, kAXFocusedWindowAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            return (focused as! AXUIElement)
        }
        guard let windows = value(root, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return windows.first
    }

    func snapshot(timeout: TimeInterval = 2.0) -> Snapshot? {
        guard let window = mainWindow() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var webAreaTitle = ""
        var elements: [AXUIElement] = []
        var nodes: [GeminiUI.Node] = []
        var visited = 0
        let keepRoles: Set<String> = [kAXButtonRole as String, "AXLink", kAXPopUpButtonRole as String, "AXWebArea"]

        func walk(_ element: AXUIElement, depth: Int) {
            if depth > 16 || visited >= 2400 || ProcessInfo.processInfo.systemUptime > deadline { return }
            visited += 1
            let role = string(element, kAXRoleAttribute)
            if keepRoles.contains(role) {
                let title = string(element, kAXTitleAttribute)
                let desc = string(element, kAXDescriptionAttribute)
                if role == "AXWebArea", webAreaTitle.isEmpty {
                    webAreaTitle = !title.isEmpty ? title : desc
                } else if !title.isEmpty || !desc.isEmpty {
                    let rect = frame(element)
                    elements.append(element)
                    nodes.append(GeminiUI.Node(role: role, title: title, description: desc,
                                               x: Double(rect.origin.x), y: Double(rect.origin.y),
                                               width: Double(rect.size.width), height: Double(rect.size.height)))
                }
            }
            if let children = value(element, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children {
                    walk(child, depth: depth + 1)
                    if visited >= 2400 || ProcessInfo.processInfo.systemUptime > deadline { return }
                }
            }
        }

        walk(window, depth: 0)
        return Snapshot(webAreaTitle: webAreaTitle, elements: elements, nodes: nodes)
    }

    @MainActor func activate() async -> Bool {
        guard let running = app else { return false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier { return true }
        NSApp.yieldActivation(to: running)
        if let url = running.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } else {
            running.activate(options: [])
        }
        for _ in 0..<8 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier
    }

    /// Launches Gemini in the foreground when it is not running yet, waiting up to `wait` seconds for its window.
    @MainActor func ensureOpen(wait: TimeInterval = 5.0) async -> Bool {
        if app == nil, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundle) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if let snap = snapshot(), !GeminiUI.voiceStartIndices(in: snap.nodes).isEmpty || !GeminiUI.voiceStopIndices(in: snap.nodes).isEmpty || !snap.nodes.isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return snapshot() != nil
    }

    /// Switches Gemini's desktop window to `title` if its sidebar link is uniquely visible.
    /// Returns true when the chat is already open or was clicked; false when not visible in the window.
    @MainActor func openChat(title: String, contextIsCurrent: () -> Bool) async -> Bool {
        guard contextIsCurrent(), let snap = snapshot() else { return false }
        if GeminiUI.isOpenChat(webAreaTitle: snap.webAreaTitle, chatTitle: title) { return true }
        let matches = GeminiUI.sidebarLinkIndices(in: snap.nodes, title: title)
        guard matches.count == 1 else { return false }
        guard contextIsCurrent() else { return false }
        return AXUIElementPerformAction(snap.elements[matches[0]], kAXPressAction as CFString) == .success
    }

    /// Presses New Conversation in Gemini's desktop window when open. Best-effort companion to newChat.
    @MainActor func openNewConversation(contextIsCurrent: () -> Bool) async -> Bool {
        guard contextIsCurrent(), let snap = snapshot() else { return false }
        let targets = GeminiUI.actionTargetIndices(in: snap.nodes, actionID: "newChat")
        guard targets.count == 1 else { return false }
        return AXUIElementPerformAction(snap.elements[targets[0]], kAXPressAction as CFString) == .success
    }

    /// Stops a running response for `title` via its sidebar row Stop button, or the composer Cancel button if it is open.
    @MainActor func stopChat(title: String, contextIsCurrent: () -> Bool) async -> Outcome {
        guard contextIsCurrent(), let snap = snapshot() else { return .failed("Open Gemini on this Mac to stop a response.") }
        let links = GeminiUI.sidebarLinkIndices(in: snap.nodes, title: title)
        if links.count == 1, let stopIndex = GeminiUI.rowStopButtonIndex(in: snap.nodes, forLinkAt: links[0]) {
            _ = await activate()
            guard contextIsCurrent(), AXUIElementPerformAction(snap.elements[stopIndex], kAXPressAction as CFString) == .success else {
                return .failed("Gemini did not accept the Stop press.")
            }
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let after = snapshot() else { break }
                let afterLinks = GeminiUI.sidebarLinkIndices(in: after.nodes, title: title)
                if afterLinks.count == 1, GeminiUI.rowStopButtonIndex(in: after.nodes, forLinkAt: afterLinks[0]) == nil {
                    return .confirmed("Stopped Gemini’s response.")
                }
            }
            return .confirmed("Asked Gemini to stop.")
        }
        if GeminiUI.isOpenChat(webAreaTitle: snap.webAreaTitle, chatTitle: title) {
            let cancel = GeminiUI.composerStopIndices(in: snap.nodes)
            guard cancel.count == 1 else { return .failed("No response is running in this Gemini chat.") }
            _ = await activate()
            guard contextIsCurrent(), AXUIElementPerformAction(snap.elements[cancel[0]], kAXPressAction as CFString) == .success else {
                return .failed("Gemini did not accept the Stop press.")
            }
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                if let after = snapshot(), GeminiUI.composerStopIndices(in: after.nodes).isEmpty {
                    return .confirmed("Stopped Gemini’s response.")
                }
            }
            return .confirmed("Asked Gemini to stop.")
        }
        return .failed("No response is running in this Gemini chat.")
    }

    /// Starts (or ends, if already active) Gemini's two-way live Voice mode on this Mac.
    @MainActor func toggleVoice(chatTitle: String?, isNewChat: Bool, contextIsCurrent: () -> Bool) async -> Outcome {
        guard await ensureOpen() else { return .failed("Open Gemini on this Mac to use Voice mode.") }
        _ = await activate()
        guard contextIsCurrent() else { return .failed("Gemini context changed before Voice mode started.") }
        if isNewChat {
            if await openNewConversation(contextIsCurrent: contextIsCurrent) {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        } else if let chatTitle, !chatTitle.isEmpty {
            if let snap = snapshot(), !GeminiUI.isOpenChat(webAreaTitle: snap.webAreaTitle, chatTitle: chatTitle) {
                if await openChat(title: chatTitle, contextIsCurrent: contextIsCurrent) {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
        guard contextIsCurrent(), let snap = snapshot() else { return .failed("Gemini’s window could not be read.") }
        let stopButtons = GeminiUI.voiceStopIndices(in: snap.nodes)
        if stopButtons.count == 1 {
            guard AXUIElementPerformAction(snap.elements[stopButtons[0]], kAXPressAction as CFString) == .success else {
                return .failed("Gemini did not accept the press to end Voice mode.")
            }
            return .confirmed("Asked Gemini to end Voice mode on this Mac.")
        }
        let startButtons = GeminiUI.voiceStartIndices(in: snap.nodes)
        guard startButtons.count == 1 else {
            return .failed("Gemini is not showing its Voice mode control. Open a chat in Gemini on this Mac and try again.")
        }
        guard AXUIElementPerformAction(snap.elements[startButtons[0]], kAXPressAction as CFString) == .success else {
            return .failed("Gemini did not accept the press to start Voice mode.")
        }
        return .confirmed("Asked Gemini to start Voice mode on this Mac. It uses the Mac’s microphone and speakers, not the phone’s.")
    }

    /// Runs a desktop toolbar or composer action inside the open Gemini window.
    @MainActor func performAction(_ actionID: String, title: String, contextIsCurrent: () -> Bool) async -> Outcome {
        guard contextIsCurrent(), let snap = snapshot() else { return .failed("Open Gemini on this Mac first.") }
        let targets = GeminiUI.actionTargetIndices(in: snap.nodes, actionID: actionID)
        guard targets.count == 1 else {
            return .failed("\(title) is not showing in Gemini’s window right now.")
        }
        _ = await activate()
        guard contextIsCurrent(), AXUIElementPerformAction(snap.elements[targets[0]], kAXPressAction as CFString) == .success else {
            return .failed("Gemini did not accept \(title).")
        }
        return .confirmed("Requested \(title) in Gemini.")
    }

    /// Read-only probe for "Check this Mac": whether Gemini's window and Voice mode button are visible.
    func selfCheck() -> (windowFound: Bool, voiceFound: Bool) {
        guard let snap = snapshot(timeout: 1.5) else { return (false, false) }
        let hasVoice = GeminiUI.voiceStartIndices(in: snap.nodes).count == 1 || GeminiUI.voiceStopIndices(in: snap.nodes).count == 1
        return (true, hasVoice)
    }
}
