import Foundation

enum ProviderID: String, Codable, CaseIterable, Identifiable {
    case codex, claude, muse, gemini
    var id: String { rawValue }
    var name: String { switch self { case .codex: return "Codex"; case .claude: return "Claude"; case .muse: return "Muse"; case .gemini: return "Gemini" } }
    var slotPrefix: String { switch self { case .codex: return "A"; case .claude: return "C"; case .muse: return "M"; case .gemini: return "G" } }
    /// Shown while the connected Mac can show Gemini chats but cannot send to them (a stage-1 companion).
    /// View-only is a property of that Mac's `gemini` provider, not of Gemini: see `ProviderInfo.isGeminiViewOnly`.
    static let viewOnlyNotice = "Gemini is view-only for now. Sending comes in a later update."
    static let geminiStopNotice = "Gemini can’t be stopped from the controller. Stop it in Gemini on the Mac."
    /// The capability a Mac advertises when Gemini is installed and its chat list is readable.
    static let geminiCapability = "gemini"
}

struct RemoteHost: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var baseURL: String
    var hostID: String?
    /// The Mac on the local network, and the fingerprint of the certificate it
    /// must present there. Set when it was paired over Wi-Fi.
    var lanURL: String? = nil
    var pin: String? = nil

    enum Route: Equatable { case wifi, tailnet }
    /// Where this Mac can be reached, Wi-Fi first. A Mac paired only over Wi-Fi
    /// has one route; one with Tailscale too has both.
    var routes: [(route: Route, url: String)] {
        var all: [(route: Route, url: String)] = []
        if let lanURL, pin != nil { all.append((.wifi, lanURL)) }
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if base != lanURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) { all.append((.tailnet, baseURL)) }
        return all
    }
    static let demoHosts: [RemoteHost] = [
        .init(id: "mini-1", name: "Mini 1", baseURL: "https://preview.invalid:8451", hostID: nil),
        .init(id: "mini-2", name: "Mini 2", baseURL: "https://preview.invalid:8451", hostID: nil),
        .init(id: "neo", name: "Neo", baseURL: "https://preview.invalid:8451", hostID: nil)
    ]
}
struct ProviderInfo: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var installed: Bool
    var readiness: String
    var capabilities: [String]
    var reason: String?
    var actions: [RemoteAction]? = nil
    func supports(_ action: String) -> Bool {
        guard capabilities.contains(action) else { return false }
        // View-only Gemini companions (without sendPrompt) only offer reading chats, activity and threads.
        // Newer companions advertise the exact Gemini capabilities available (sendPrompt, newChat, nativeVoice, stop, artifacts, desktop actions).
        if id == ProviderID.gemini.rawValue {
            if isGeminiViewOnly { return [ProviderID.geminiCapability, "chatActivity", "readThread"].contains(action) && installed && readiness == "ready" }
            if action == "artifacts" { return true }
            if action == "launchApp" { return installed && readiness != "locked" }
            return installed && readiness == "ready"
        }
        if action == "artifacts" { return true } // Registered exports do not require an interactive desktop.
        if action == "launchApp" { return installed && readiness == "closed" } // Only offered while the app is shut.
        // The Mac offers this only while the app's background service cannot be reached.
        if action == "restartService" { return installed && readiness == "unavailable" }
        if id == "codex", ["newChat", "openSettings", "openSkills"].contains(action) {
            return installed && readiness != "locked" // Explicit launch routes do not need saved-chat inventory.
        }
        return installed && readiness == "ready"
    }
    // Capture is owned by the phone. Allow a local draft for an existing Codex
    // chat without claiming that the Mac can receive it or start native voice.
    /// A Mac whose Gemini can be read but not sent to. Absent Gemini, or a Gemini that does not list `sendPrompt`.
    /// Only a ready Gemini can be judged: a locked Mac or an unreadable chat list advertises nothing, and that is "not ready", not "view-only".
    var isGeminiViewOnly: Bool { id == ProviderID.gemini.rawValue && readiness == "ready" && !capabilities.contains("sendPrompt") }
    var supportsPhoneDictation: Bool { supports("sendPrompt") || (id == "codex" && supports("openChat")) }
    func supportsControllerAction(_ action: RemoteAction) -> Bool {
        action.id == "dictate" ? supportsPhoneDictation : supports(action.capability)
    }
    var navigationOnly: Bool { supports("openChat") && !supports("sendPrompt") }
    var controllerShortcuts: [ControllerShortcut] {
        ControllerShortcut.allCases.filter { $0 == .dictate ? supportsPhoneDictation : supports($0.capability) }
    }
    var actionCatalog: [RemoteAction] {
        var result = RemoteAction.defaults
        if id == "codex", !supports("sendPrompt"), let index = result.firstIndex(where: { $0.id == "dictate" }) {
            result[index].detail = "Record into this chat’s saved iPhone draft. Sending to Codex is not connected yet."
        }
        if id == "codex", supports("sendPrompt"), let index = result.firstIndex(where: { $0.id == "sendPrompt" }) {
            result[index].detail = "Queue your reviewed draft for the selected Codex chat once. Codex may process it later."
        }
        for action in actions ?? [] where !action.id.isEmpty && action.id.count <= 100 && !action.title.isEmpty {
            if !result.contains(where: { $0.id == action.id }) { result.append(action) }
        }
        return result
    }
    var availableActions: [RemoteAction] { actionCatalog.filter(supportsControllerAction) }
}
struct RemoteAction: Codable, Equatable, Identifiable {
    var id: String
    var title: String
    var group: String
    var detail: String
    var requiresChat: Bool
    var changesChat: Bool
    var opensNavigation: Bool? = nil
    var capability: String {
        if id == "dictate" { return "sendPrompt" }
        if ["previousControllerChat", "nextControllerChat"].contains(id) { return "openChat" }
        return id
    }
    var icon: String {
        if let local = ControllerShortcut(rawValue: id) { return local.icon }
        switch id {
        case "newChat": return "square.and.pencil"
        case "newWindow", "sideChat": return "macwindow.badge.plus"
        case "previousChat", "previousControllerChat", "goBack": return "arrow.left"
        case "nextChat", "nextControllerChat", "goForward": return "arrow.right"
        case "searchChats": return "magnifyingglass"
        case "reopenChat": return "arrow.uturn.backward"
        case "focusPrompt": return "text.cursor"
        case "addAttachment": return "paperclip"
        case "modelAndEffort", "viewOptions": return "slider.horizontal.3"
        case "permissionOptions": return "lock.shield"
        case "usageLimits": return "chart.bar"
        case "toggleSidebar": return "sidebar.left"
        case "toggleTerminal": return "terminal"
        case "toggleBrowser": return "globe"
        case "toggleFiles": return "folder"
        case "toggleChanges": return "arrow.triangle.branch"
        case "renameChat": return "pencil"
        case "sessionDetails", "chatOptions": return "ellipsis.circle"
        default: return "command"
        }
    }
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [title, group, detail].contains { $0.localizedCaseInsensitiveContains(query) }
    }
    static let groupOrder = ["Compose", "Navigate", "Panels", "Session", "Artifacts"]
    static let defaults: [RemoteAction] = [
        .init(id:"dictate",title:"Hold to talk",group:"Compose",detail:"Record on iPhone, then review your draft before sending.",requiresChat:true,changesChat:false),
        .init(id:"sendPrompt",title:"Send prompt",group:"Compose",detail:"Send the reviewed iPhone draft to the selected chat once.",requiresChat:true,changesChat:false),
        .init(id:"stop",title:"Stop response",group:"Compose",detail:"Stop the selected chat’s current response.",requiresChat:true,changesChat:false),
        .init(id:"nativeVoice",title:"Voice mode",group:"Compose",detail:"Start verified two-way voice in the selected chat.",requiresChat:true,changesChat:false),
        .init(id:"previousControllerChat",title:"Previous controller chat",group:"Navigate",detail:"Go back through chats opened from this controller on this Mac and provider.",requiresChat:false,changesChat:true),
        .init(id:"nextControllerChat",title:"Next controller chat",group:"Navigate",detail:"Go forward through chats opened from this controller on this Mac and provider.",requiresChat:false,changesChat:true),
        .init(id:"artifacts",title:"Artifact shelf",group:"Artifacts",detail:"Browse this Mac’s shared documents, images, and app links.",requiresChat:false,changesChat:false)
    ]
}
enum ControllerShortcut: String, CaseIterable, Identifiable {
    case dictate, artifacts, sendPrompt, stop, nativeVoice
    var id: String { rawValue }
    var capability: String { self == .dictate ? "sendPrompt" : rawValue }
    var title: String {
        switch self {
        case .dictate: return "Hold to talk"
        case .artifacts: return "Artifact shelf"
        case .sendPrompt: return "Send prompt"
        case .stop: return "Stop response"
        case .nativeVoice: return "Voice mode"
        }
    }
    var icon: String {
        switch self {
        case .dictate: return "mic"
        case .artifacts: return "square.stack.3d.up"
        case .sendPrompt: return "arrow.up"
        case .stop: return "stop.fill"
        case .nativeVoice: return "waveform"
        }
    }
}
/// What a press needs before it can do anything, said in terms of that press,
/// with the one step that gets there when there is one. Shown instead of a
/// catch-all message, so a key that cannot act yet says why and offers the way.
struct ControllerHint: Equatable, Identifiable {
    enum Step: Equatable {
        case assignKey(Int)     // choose a chat for this key
        case writeDraft         // put the cursor in the draft
        case reviewSend         // look at the Send whose result is unknown
        case pairMac            // open Settings to pair
        case openApp            // open (or widen) the app on the Mac
        case restartService     // restart the app's background service on the Mac
        case refresh            // ask the Mac again
    }
    var title: String
    var message: String
    var step: Step? = nil
    /// The button that takes the step. Present exactly when `step` is.
    var stepLabel: String? = nil
    var id: String { title + "\n" + message }
}

struct DictationControlPresentation: Equatable {
    var label: String
    var accessibilityLabel: String
    var summary: String?
    var explanation: String?
    var icon: String
    static func make(provider: ProviderID, info: ProviderInfo?, paired: Bool, hasChat: Bool,
                     busy: Bool, recording: Bool, finalizing: Bool) -> DictationControlPresentation {
        if provider == .gemini, info?.isGeminiViewOnly == true {
            return .init(label:"VIEW ONLY",accessibilityLabel:"Hold to Talk is unavailable. \(ProviderID.viewOnlyNotice)",summary:nil,
                         explanation:ProviderID.viewOnlyNotice,icon:"mic.slash")
        }
        if recording { return .init(label:"RELEASE TO REVIEW",accessibilityLabel:"Stop dictation",summary:nil,explanation:nil,icon:"waveform") }
        if finalizing { return blocked("FINISHING…", "Finishing your recording.", "Your recording is being turned into text. Wait a moment before recording again.") }
        if !paired { return blocked("PAIR YOUR MAC", "Pair a Mac to use dictation.", "Open controller settings and pair this Mac before using dictation.") }
        // Recording and the draft live on this device. With a chat chosen, a Mac
        // that is away only blocks Send, so the draft can be ready when it is back.
        func later(_ why: String) -> DictationControlPresentation {
            .init(label:"HOLD TO TALK",accessibilityLabel:"Dictate a draft to send later",
                  summary:"\(why) This records a draft here to send later.",
                  explanation:"\(why) Hold to record; the draft is saved on this device for the selected chat. Send it once the Mac is reachable and \(provider.name) is ready.",icon:"mic")
        }
        let canDraft = hasChat && !busy
        guard let info else {
            return canDraft ? later("Your Mac isn’t answering.") : blocked("NOT CONNECTED", "Connect to your Mac to use dictation.", "Check that your Mac is awake, Agent Micro Controller is running on it, and your phone is on the same Wi-Fi, then refresh the connection.")
        }
        if info.readiness == "locked" { return canDraft ? later("Your Mac is locked.") : blocked("MAC LOCKED", "Unlock your Mac to use dictation.", "Unlock the selected Mac, then refresh the controller connection.") }
        if info.readiness == "needsAccessibility" { return blocked("SETUP NEEDED", "Allow Accessibility for the companion on your Mac.", "Enable Accessibility for Agent Micro Controller on the selected Mac, then refresh.") }
        if info.readiness == "closed" { return canDraft ? later("\(provider.name) isn’t ready on your Mac.") : blocked("OPEN THE APP", "Open \(provider.name) on your Mac.", "Open \(provider.name) on the selected Mac, then refresh the controller connection.") }
        if !info.supportsPhoneDictation {
            return blocked("NOT CONNECTED", "\(provider.name) Talk and Send aren’t connected yet.", "Talk and Send aren’t connected to \(provider.name) in this iPhone app yet. The available chat, menu, and artifact controls still work. This button will not start recording.")
        }
        if !hasChat { return blocked("CHOOSE A CHAT", "Choose a chat before recording.", "Select one of your mapped chats, then hold this button to record a draft.") }
        if busy { return blocked("PLEASE WAIT", "Another controller action is finishing.", "Wait for the current action to finish, then hold this button to record.") }
        if provider == .codex, !info.supports("sendPrompt") {
            return .init(label:"HOLD TO TALK",accessibilityLabel:"Dictate a local Codex draft",
                summary:"Records to your iPhone draft. Codex Send is not connected yet.",
                explanation:"Hold to record, then release to review the text saved for this Codex chat on your iPhone. Nothing is sent to the Mac; Codex Send and live voice are not connected yet.",icon:"mic")
        }
        if provider == .codex {
            return .init(label:"HOLD TO TALK",accessibilityLabel:"Start Codex dictation",
                summary:"Record here, then tap Send to queue the draft in your selected Codex chat.",
                explanation:"Hold to record on iPhone, then release to review. Send adds the reviewed text to the selected Codex chat’s queue; a queued receipt confirms acceptance, not delivery or a response.",icon:"mic")
        }
        return .init(label:"HOLD TO TALK",accessibilityLabel:"Start dictation",summary:nil,explanation:nil,icon:"mic")
    }
    private static func blocked(_ label: String, _ summary: String, _ explanation: String) -> DictationControlPresentation {
        .init(label:label,accessibilityLabel:summary,summary:summary,explanation:explanation,icon:"mic.slash")
    }
}
struct HostStatus: Codable, Equatable {
    var protocolVersion: Int
    var hostID: String
    var hostName: String
    var providers: [ProviderInfo]
    /// Absent from companions older than 0.6.0. See `CompanionSupport`.
    var companionVersion: String? = nil
    /// This Mac says it can show Gemini chats. Older companions, and Macs without Gemini, never do.
    /// Gemini is on this Mac, even if it cannot be read just now (the Mac is locked, or is still checking).
    var hasGemini: Bool { advertisesGemini || providers.contains { $0.id == ProviderID.gemini.rawValue && $0.installed } }
    var advertisesGemini: Bool { providers.contains { $0.capabilities.contains(ProviderID.geminiCapability) } }
}
struct ChatRecord: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var state: String
    /// What the chat is doing, which is what its key's light shows.
    var activity: ChatActivity { ChatActivity(state: state) }
}

/// What a chat is doing, read from the state its app reports on the Mac.
/// The key lights mean one thing each: white is idle, blue is working, green
/// has finished since you last looked, yellow is waiting on you, red is an error.
enum ChatActivity: String, CaseIterable, Equatable {
    case idle, thinking, complete, needsInput, error

    /// The states the Mac companion reports today. Anything it does not
    /// recognise is idle: a light must never claim work it cannot see.
    init(state: String) {
        switch state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working", "running", "thinking", "answering": self = .thinking
        case "unread", "complete", "completed", "done": self = .complete
        case "awaiting input", "needs input", "waiting": self = .needsInput
        case "something went wrong", "error", "failed": self = .error
        default: self = .idle
        }
    }

    /// One or two words, for the chat header and for VoiceOver.
    var label: String {
        switch self {
        case .idle: return "Idle"
        case .thinking: return "Thinking"
        case .complete: return "Done"
        case .needsInput: return "Needs input"
        case .error: return "Error"
        }
    }
    /// A sentence for the legend in Settings.
    var meaning: String {
        switch self {
        case .idle: return "Nothing is running."
        case .thinking: return "The agent is working."
        case .complete: return "Finished since you last opened it."
        case .needsInput: return "Waiting for you to answer or approve."
        case .error: return "Something went wrong, or a Send is unconfirmed."
        }
    }
    /// Lights that mean "look at this" are stronger than the ones that do not.
    var wantsAttention: Bool { self == .needsInput || self == .error }
}
struct ControllerChatHistory: Codable, Equatable {
    var entries: [ChatRecord] = []
    var cursor = -1
    mutating func record(_ chat: ChatRecord) {
        if entries.indices.contains(cursor), entries[cursor].id == chat.id { entries[cursor] = chat; return }
        if cursor + 1 < entries.count { entries = Array(entries.prefix(max(0, cursor + 1))) }
        entries.append(chat)
        if entries.count > 32 { entries.removeFirst(entries.count - 32) }
        cursor = entries.count - 1
    }
    func destination(_ delta: Int, hasCurrentChat: Bool = true) -> Int? {
        let target = !hasCurrentChat && delta < 0 ? cursor : cursor + delta
        return entries.indices.contains(target) ? target : nil
    }
}
struct SlotMapping: Codable, Identifiable, Equatable {
    var index: Int
    var kind: String
    var title: String
    var targetID: String
    var id: Int { index }
    static func empty(_ index: Int) -> SlotMapping { .init(index: index, kind: "empty", title: "Assign a chat", targetID: "") }
}
struct RemoteProfile: Codable, Equatable {
    var provider: String
    var revision: Int
    var slots: [SlotMapping]
    var quickActions: [String]? = nil
    static let defaultQuickActions = ["sendPrompt", "stop", "nativeVoice", "artifacts"]
    var quickActionIDs: [String] {
        if let quickActions, quickActions.count == 4 { return quickActions }
        if provider == "codex" { return ["newChat", "previousControllerChat", "keyboardShortcuts", "artifacts"] }
        // Muse cannot be stopped from here, so its second key starts a new side chat instead.
        if provider == "muse" { return ["sendPrompt", "newChat", "nativeVoice", "artifacts"] }
        return Self.defaultQuickActions
    }
    static func empty(_ provider: ProviderID) -> RemoteProfile { .init(provider: provider.rawValue, revision: 0, slots: (0..<6).map(SlotMapping.empty)) }
    var orderedSlots: [SlotMapping] { (0..<6).map { index in slots.first { $0.index == index } ?? .empty(index) } }
}
struct RemoteCommand: Codable, Equatable {
    var id: String
    var hostID: String
    var provider: String
    var chatID: String?
    var action: String
    var text: String?
    var artifactID: String?
    var generation: Int
    var navigationSession: String? = nil
    /// Sent only after you were told the Mac's message box has text in it and chose to replace it.
    var replaceDraft: Bool? = nil
}
struct RemoteNavigationState: Codable, Equatable {
    var active: Bool
    var session: String?
    var label: String
    var selection: String?
    static let inactive = RemoteNavigationState(active:false,session:nil,label:"Open a menu or file picker on your Mac.",selection:nil)
}
struct CommandReceipt: Codable, Equatable {
    var id: String
    var status: String
    var message: String
    var activeChat: ChatRecord? = nil
    var navigation: RemoteNavigationState? = nil
    /// Why nothing was done, when there is a way past it from here. "macDraft": the Mac's message box already has text.
    var blocker: String? = nil
    var isConfirmed: Bool { status == "confirmed" }
    var isQueued: Bool { status == "queued" }
    // Accepted queue custody ends this Send attempt, without asserting that
    // Codex consumed the message or that any navigation action completed.
    var isAcceptedSend: Bool { isConfirmed || isQueued }
    var statusIcon: String { isQueued ? "tray.and.arrow.down.fill" : isConfirmed ? "checkmark.circle.fill" : "info.circle" }
    var deliveryNote: String? { isQueued ? "Queue accepted · delivery not confirmed" : nil }
    var isUnresolved: Bool { status == "pending" || status == "uncertain" }
}
struct ArtifactRecord: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var kind: String
    var url: String?
    var mimeType: String?
    var hostID: String
    var provider: String
    var chatID: String
}
/// `leftOut` lists titles carried by more than one chat on the Mac, which it cannot tell apart.
struct ChatsResponse: Codable { var chats: [ChatRecord]; var leftOut: [String]? = nil }
struct ArtifactsResponse: Codable { var artifacts: [ArtifactRecord] }

/// What a pairing QR code carries. In version 1 `token` is the Mac's one
/// shared secret. In version 2 it is a single-use code, which is traded for a
/// secret belonging to this device alone.
struct PairingPayload: Codable, Equatable {
    var v: Int
    var name: String
    var hostID: String
    var baseURL: String
    var token: String
    /// Present when the Mac offers Wi-Fi pairing: its local address and its certificate's fingerprint.
    var lanURL: String? = nil
    var pin: String? = nil

    static func validPin(_ pin: String) -> Bool {
        pin.count == 43 && pin.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_").contains($0) }
    }

    static func decode(_ url: URL, allowLocalhost: Bool = false) throws -> PairingPayload {
        guard url.scheme?.lowercased() == "genesiscontroller", url.host?.lowercased() == "pair", url.path.isEmpty || url.path == "/",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let fields = parts.queryItems, fields.count == 1, fields[0].name == "data",
              let encoded = fields[0].value, encoded.count <= 16_384 else { throw RemoteError.invalidPairing }
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64), let payload = try? JSONDecoder().decode(PairingPayload.self, from: data),
              [1, 2].contains(payload.v), UUID(uuidString: payload.hostID) != nil,
              !payload.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, payload.name.count <= 100,
              payload.token.count >= 32, payload.token.count <= 1024,
              payload.token.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }),
              validEndpoint(payload.baseURL, allowLocalhost: allowLocalhost) else { throw RemoteError.invalidPairing }
        // Wi-Fi details come as a pair: an address without a fingerprint could
        // not be trusted, and a fingerprint without an address means nothing.
        switch (payload.lanURL, payload.pin) {
        case (nil, nil): break
        case let (lan?, pin?): guard validEndpoint(lan), validPin(pin) else { throw RemoteError.invalidPairing }
        default: throw RemoteError.invalidPairing
        }
        return payload
    }

    static func validEndpoint(_ string: String, allowLocalhost: Bool = false) -> Bool {
        guard let u = URLComponents(string: string), let host = u.host, !host.isEmpty,
              u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
              u.path.isEmpty || u.path == "/" else { return false }
        if u.scheme == "https" { return true }
        return allowLocalhost && u.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)
    }
}

enum RemoteError: LocalizedError {
    case invalidPairing, unpaired, invalidEndpoint, wrongHost, unsupportedProtocol, invalidResponse
    case server(Int, String), capability(String), unresolvedSend
    var errorDescription: String? {
        switch self {
        case .invalidPairing: return "This is not a valid pairing code. Scan the code shown by your Mac companion."
        case .unpaired: return "Pair this Mac before connecting."
        case .invalidEndpoint: return "The companion must use a private HTTPS address."
        case .wrongHost: return "This connection belongs to a different Mac. Pair it again before sending."
        case .unsupportedProtocol: return "Update the Mac companion to a compatible version."
        case .invalidResponse: return "The companion returned an unexpected response."
        case let .server(code, message):
            if code == 401 { return "Pairing expired or was revoked. Pair this Mac again." }
            if code == 502 { return "Could not reach the Mac companion (502). Open Agent Micro Controller on the selected Mac, then tap Refresh." }
            return message
        case let .capability(action): return "\(action) is not available for this Mac and provider yet."
        case .unresolvedSend: return "The previous Send is still unconfirmed. Check its receipt before sending another prompt."
        }
    }
}

struct DraftRoute: Hashable, Codable {
    var hostID: String
    var provider: String
    var chatID: String
    var storageKey: String { [hostID, provider, chatID].map { Data($0.utf8).base64EncodedString() }.joined(separator: ".") }
}
struct DraftRecord: Codable, Equatable {
    var text: String
    var modifiedAt: Date
}
struct PendingSend: Codable, Equatable {
    var commandID: String
    var route: DraftRoute
    var textDigest: String
    var createdAt: Date
}

/// A stale network response can never update a newly selected Mac/provider/chat.
struct SelectionGate {
    private(set) var generation = 0
    mutating func advance() { generation &+= 1 }
    func accepts(_ expected: Int) -> Bool { expected == generation }
}

struct DraftLedger: Codable {
    var drafts: [String: DraftRecord] = [:]
    var pendingSends: [String: PendingSend] = [:]
    mutating func set(_ text: String, for route: DraftRoute) {
        drafts[route.storageKey] = DraftRecord(text: text, modifiedAt: Date())
    }
    func text(for route: DraftRoute) -> String { drafts[route.storageKey]?.text ?? "" }
    mutating func begin(_ pending: PendingSend) throws {
        guard pendingSends[pending.route.storageKey] == nil else { throw RemoteError.unresolvedSend }
        pendingSends[pending.route.storageKey] = pending
    }
    mutating func resolve(_ receipt: CommandReceipt, route: DraftRoute) {
        guard pendingSends[route.storageKey]?.commandID == receipt.id else { return }
        if receipt.isAcceptedSend || receipt.status == "failed" { pendingSends.removeValue(forKey: route.storageKey) }
    }
}

/// One message of a chat's conversation, as the Mac reads it. Shown, never stored.
struct ThreadTurn: Decodable, Equatable {
    let role: String
    let text: String
    var isUser: Bool { role == "user" }
}
struct ThreadResponse: Decodable {
    let provider: String
    let chatID: String
    let status: String
    let message: String?
    let turns: [ThreadTurn]?
    let truncated: Bool?
}
enum ThreadState: Equatable {
    case idle, loading
    case loaded([ThreadTurn], truncated: Bool)
    case unavailable(String)
    case needsUpdate
    case failed(String)
}
