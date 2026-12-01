import Foundation

@main struct GeminiAccessTests {
    static var count = 0
    static func expect(_ value: Bool, _ name: String) { guard value else { fatalError("FAIL: " + name) }; count += 1 }

    static func node(_ role: String, _ title: String, _ desc: String = "", x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0) -> GeminiUI.Node {
        GeminiUI.Node(role: role, title: title, description: desc, x: x, y: y, width: w, height: h)
    }

    static func main() {
        // Active chat detection from AXWebArea title.
        expect(GeminiUI.isOpenChat(webAreaTitle: "Agent Controller Gemini Integration - Outside of Project - Antigravity", chatTitle: "Agent Controller Gemini Integration"), "exact prefix before ' - ' matches")
        expect(GeminiUI.isOpenChat(webAreaTitle: "Pie Bird - Website - Antigravity", chatTitle: "Pie Bird"), "project-scoped chat matches")
        expect(!GeminiUI.isOpenChat(webAreaTitle: "Pie Bird 2 - Outside of Project - Antigravity", chatTitle: "Pie Bird"), "partial title prefix does not match another chat")
        expect(!GeminiUI.isOpenChat(webAreaTitle: "Pie Bird - Antigravity", chatTitle: ""), "empty title never matches")

        // Sidebar links and row Stop button alignment.
        let nodes = [
            node("AXButton", "New Conversation", x: 16, y: 95, w: 38, h: 24),
            node("AXButton", "Toggle Sidebar", x: 58, y: 93, w: 28, h: 28),
            node("AXButton", "Go Back", x: 90, y: 93, w: 28, h: 28),
            node("AXButton", "Go Forward", x: 122, y: 93, w: 28, h: 28),
            node("AXButton", "Search Conversations", x: 154, y: 93, w: 28, h: 28),
            node("AXButton", "Toggle Side Panel", x: 915, y: 93, w: 29, h: 28),
            node("AXLink", "New Conversation", x: 16, y: 127, w: 240, h: 32),
            node("AXLink", "Running Chat", x: 16, y: 247, w: 240, h: 31),
            node("AXButton", "Stop execution", x: 176, y: 250, w: 24, h: 24),
            node("AXLink", "Idle Chat", x: 16, y: 280, w: 240, h: 31),
            node("AXButton", "Archive conversation", x: 176, y: 283, w: 24, h: 24),
            node("AXLink", "Duplicate Chat", x: 16, y: 313, w: 240, h: 31),
            node("AXLink", "Duplicate Chat", x: 16, y: 346, w: 240, h: 31),
            node("AXPopUpButton", "Add context", x: 288, y: 959, w: 28, h: 28),
            node("AXPopUpButton", "Select model, current: Gemini 4 Neon High", x: 316, y: 959, w: 142, h: 28),
            node("AXPopUpButton", "Agent permissions preset selector, current: Turbo", x: 738, y: 959, w: 80, h: 28),
            node("AXButton", "Record voice memo", x: 818, y: 959, w: 29, h: 28),
            node("AXButton", "Start Voice mode", x: 852, y: 959, w: 29, h: 28),
            node("AXButton", "Cancel (⌃C)", x: 892, y: 959, w: 29, h: 28),
        ]

        let runningLinks = GeminiUI.sidebarLinkIndices(in: nodes, title: "Running Chat")
        expect(runningLinks == [7], "unique sidebar link is found")
        expect(GeminiUI.rowStopButtonIndex(in: nodes, forLinkAt: 7) == 8, "row Stop execution aligns with Running Chat")
        expect(GeminiUI.rowStopButtonIndex(in: nodes, forLinkAt: 9) == nil, "idle row has no Stop execution button")
        expect(GeminiUI.sidebarLinkIndices(in: nodes, title: "Duplicate Chat").count == 2, "duplicate titles are surfaced so caller refuses ambiguity")

        // Composer stop and voice controls.
        expect(GeminiUI.composerStopIndices(in: nodes) == [18], "composer Cancel button is found")
        expect(GeminiUI.voiceStartIndices(in: nodes) == [17], "Start Voice mode button is found")
        expect(GeminiUI.voiceStopIndices(in: nodes).isEmpty, "no stop voice button when idle")
        let activeVoice = [node("AXButton", "End voice mode")]
        expect(GeminiUI.voiceStopIndices(in: activeVoice) == [0] && GeminiUI.voiceStartIndices(in: activeVoice).isEmpty, "active voice mode stop button is recognized")

        // Desktop action targets.
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "newChat") == [0], "newChat prefers the top toolbar button")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "toggleSidebar") == [1], "toggleSidebar target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "goBack") == [2], "goBack target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "goForward") == [3], "goForward target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "searchChats") == [4], "searchChats target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "sessionDetails") == [5], "sessionDetails target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "addAttachment") == [13], "addAttachment target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "modelAndEffort") == [14], "modelAndEffort target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "permissionOptions") == [15], "permissionOptions target found")
        expect(GeminiUI.actionTargetIndices(in: nodes, actionID: "unknown").isEmpty, "unknown action returns empty")

        print("Gemini access: \(count) checks passed")
    }
}
