import Foundation
import Network

/// Local fixture: real HTTP sockets and URLSession, no live desktop or provider calls.
final class HTTPFixture: @unchecked Sendable {
    let hostID: String
    let name: String
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "genesis.integration.fixture")
    private var listener: NWListener?
    private var requests: [(String, [String: String], Data)] = []
    private var receiptState = "pending"
    private var receiptMissing = false
    private var receiptWrongID = false
    private var simulateUncertain = false
    private var rejectSend = false
    private var dropSendResponse = false
    private var sendAcceptedState = "confirmed"
    private var statusDelay: TimeInterval = 0
    private var statusUnavailable = false
    private var heldPaths = Set<String>()
    private var heldResponses: [String: [() -> Void]] = [:]
    private var savedProfiles: [String: [String: Any]] = [:]
    private var profileProviderOverride: String?
    private var providers: [ProviderInfo] = [.init(id:"claude",name:"Claude",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","stop","artifacts"],reason:nil)]
    private var actionResults: [String: [String: Any]] = [:]
    private var droppedActions = Set<String>()
    private var navigationActive = false
    private var navigationSession = UUID().uuidString
    private var navigationGeneration: Int?
    private var navigationChatID: String?
    private var acceptedNavigation = 0
    private var dispatched = Set<String>()
    private var startCompleted = false
    private(set) var port: UInt16 = 0
    let token = String(repeating: "test-only-token-", count: 4)
    let codexChatID = UUID().uuidString

    init(name: String) { self.name = name; hostID = UUID().uuidString }
    var baseURL: String { "http://127.0.0.1:\(port)" }
    var host: RemoteHost { .init(id: name, name: name, baseURL: baseURL, hostID: hostID) }
    var sendCount: Int { lock.lock(); defer { lock.unlock() }; return dispatched.count }
    var received: [(String, [String: String], Data)] { lock.lock(); defer { lock.unlock() }; return requests }
    func setUncertain(_ value: Bool) { lock.lock(); simulateUncertain = value; lock.unlock() }
    func rejectSend(_ value: Bool) { lock.lock(); rejectSend = value; lock.unlock() }
    func dropSendResponse(_ value: Bool) { lock.lock(); dropSendResponse = value; lock.unlock() }
    func setSendAcceptance(_ value: String) { lock.lock(); sendAcceptedState = value; lock.unlock() }
    func confirmReceipt() { lock.lock(); receiptState = "confirmed"; lock.unlock() }
    func setReceiptState(_ state: String) { lock.lock(); receiptState = state; lock.unlock() }
    func setReceiptMissing(_ value: Bool) { lock.lock(); receiptMissing = value; lock.unlock() }
    func setReceiptWrongID(_ value: Bool) { lock.lock(); receiptWrongID = value; lock.unlock() }
    func setProviders(_ value: [ProviderInfo]) { lock.lock(); providers = value; lock.unlock() }
    func overrideProfileProvider(_ value: String?) { lock.lock(); profileProviderOverride = value; lock.unlock() }
    func setActionResult(_ action: String, status: String = "confirmed", chat: ChatRecord? = nil) {
        var result: [String: Any] = ["status":status,"message":"Fixture action result"]
        if let chat { result["activeChat"] = try? JSONSerialization.jsonObject(with:JSONEncoder().encode(chat)) }
        lock.lock(); actionResults[action] = result; lock.unlock()
    }
    func dropAction(_ action: String, value: Bool) { lock.lock(); if value { droppedActions.insert(action) } else { droppedActions.remove(action) }; lock.unlock() }
    private var chatState = "Idle"
    private var geminiSecondChat = false
    private var threadReplies: [String: (status: String, message: String?, turns: [[String: String]])] = [:]
    /// A second Gemini chat in the list, so a test can switch between two.
    let secondGeminiChatID = UUID().uuidString.lowercased()
    func setSecondGeminiChat(_ value: Bool) { lock.lock(); geminiSecondChat = value; lock.unlock() }
    /// What `/v1/thread` answers for a chat. A chat with no entry gets a 404, as an older companion would.
    func setThread(_ chatID: String, status: String = "ok", message: String? = nil, turns: [(String, String)] = []) {
        lock.lock(); threadReplies[chatID] = (status, message, turns.map { ["role": $0.0, "text": $0.1] }); lock.unlock()
    }
    func threadRequests() -> [URLComponents] {
        received.compactMap { $0.0.hasPrefix("GET /v1/thread") ? URLComponents(string: "http://localhost" + ($0.0.split(separator: " ").dropFirst().first.map(String.init) ?? "")) : nil }
    }
    /// What the Mac says the fixture's chat is doing.
    func setChatState(_ state: String) { lock.lock(); chatState = state; lock.unlock() }
    private var leftOutTitles: [String] = []
    /// Titles the Mac reports as shared by more than one chat.
    func setLeftOut(_ titles: [String]) { lock.lock(); leftOutTitles = titles; lock.unlock() }
    private var pairingCode: String?
    private(set) var pairedDeviceNames: [String] = []
    /// Makes one single-use pairing code valid, as showing a QR code would.
    func offerPairingCode(_ code: String) { lock.lock(); pairingCode = code; lock.unlock() }
    func setNavigation(_ active: Bool, rotate: Bool = false) { lock.lock(); navigationActive = active; if rotate { navigationSession = UUID().uuidString }; lock.unlock() }
    var navigationCount: Int { lock.lock(); defer { lock.unlock() }; return acceptedNavigation }
    func delayStatus(_ delay: TimeInterval) { lock.lock(); statusDelay = delay; lock.unlock() }
    func setStatusUnavailable(_ value: Bool) { lock.lock(); statusUnavailable = value; lock.unlock() }
    func hold(_ path: String) { lock.lock(); heldPaths.insert(path); lock.unlock() }
    func heldCount(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; return heldResponses[path]?.count ?? 0 }
    func requestCount(_ path: String) -> Int { received.filter { $0.0.hasPrefix("GET \(path)?") || $0.0.hasPrefix("GET \(path) ") }.count }
    func release(_ path: String) {
        lock.lock(); heldPaths.remove(path); let replies = heldResponses.removeValue(forKey: path) ?? []; lock.unlock()
        queue.async { replies.forEach { $0() } }
    }
    func stop() { listener?.cancel() }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue); self.receive(connection, accumulated: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lock.lock(); let completed = self.startCompleted; self.startCompleted = true; self.lock.unlock()
                    guard !completed else { return }
                    self.port = listener.port!.rawValue; continuation.resume()
                case let .failed(error):
                    self.lock.lock(); let completed = self.startCompleted; self.startCompleted = true; self.lock.unlock()
                    if !completed { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] part, _, done, error in
            guard let self else { return }
            var data = accumulated; if let part { data.append(part) }
            if let boundary = data.range(of: Data("\r\n\r\n".utf8)), let header = String(data: data[..<boundary.lowerBound], encoding: .utf8) {
                let lines = header.components(separatedBy: "\r\n")
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    let pieces = line.split(separator: ":", maxSplits: 1).map(String.init)
                    if pieces.count == 2 { headers[pieces[0].lowercased()] = pieces[1].trimmingCharacters(in: .whitespaces) }
                }
                let length = Int(headers["content-length"] ?? "0") ?? 0
                if data.count >= boundary.upperBound + length {
                    let body = Data(data[boundary.upperBound..<(boundary.upperBound + length)])
                    self.reply(connection, firstLine: lines.first ?? "", headers: headers, body: body)
                    return
                }
            }
            if done || error != nil || data.count > 140_000 { connection.cancel() }
            else { self.receive(connection, accumulated: data) }
        }
    }
    private func reply(_ connection: NWConnection, firstLine: String, headers: [String: String], body: Data) {
        lock.lock(); requests.append((firstLine, headers, body)); let delay = statusDelay; let unavailable = statusUnavailable; let uncertain = simulateUncertain; let rejected = rejectSend; let dropped = dropSendResponse; let receiptState = self.receiptState; lock.unlock()
        let target = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let path = target.components(separatedBy: "?")[0]
        // Pairing is the one request that carries a single-use code instead of the secret.
        if path == "/v1/pair" {
            let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            lock.lock(); let expected = pairingCode; pairingCode = nil; pairedDeviceNames.append(sent?["deviceName"] as? String ?? ""); lock.unlock()
            if let expected, sent?["code"] as? String == expected { respond(connection, code: 200, json: ["token": token, "deviceID": UUID().uuidString, "deviceName": "Fixture phone"]) }
            else { respond(connection, code: 403, json: ["error": "This pairing code is no longer valid. Scan a fresh code from the Mac."]) }
            return
        }
        guard headers["authorization"] == "Bearer \(token)" else { respond(connection, code: 401, json: ["error": "Unauthorized"]); return }
        let queryProvider = URLComponents(string:"http://localhost" + target)?.queryItems?.first(where:{$0.name == "provider"})?.value ?? "claude"
        if path == "/v1/redirect" {
            respond(connection, code: 302, json: [:], extra: "Location: http://127.0.0.1:\(port)/v1/leaked\r\n"); return
        }
        if path == "/v1/conflict" { respond(connection, code: 409, json: ["error": "Profile changed"]); return }
        if path == "/v1/status" {
            if unavailable { respond(connection, code:503, json:["error":"Fixture temporarily unavailable"]); return }
            lock.lock(); let providerList = providers; lock.unlock()
            let value: [String: Any] = ["protocolVersion":1,"hostID":hostID,"hostName":name,
                "providers":(try? JSONSerialization.jsonObject(with:JSONEncoder().encode(providerList))) ?? []]
            queue.asyncAfter(deadline: .now() + delay) { self.respond(connection, code: 200, json: value) }; return
        }
        if path == "/v1/profile" {
            let edited = (try? JSONSerialization.jsonObject(with: body)) as? [String:Any]
            let provider = firstLine.hasPrefix("PUT ") ? edited?["provider"] as? String ?? queryProvider : queryProvider
            let chatID = ["codex","gemini"].contains(provider) ? codexChatID : "chat-\(name)"
            let slots = (0..<6).map { ["index":$0,"kind":$0 == 0 ? "chat":"empty","title":$0 == 0 ? "Fixture chat":"Assign","targetID":$0 == 0 ? chatID:""] as [String: Any] }
            lock.lock()
            var profile = savedProfiles[provider] ?? ["provider":provider,"revision":1,"slots":slots]
            if firstLine.hasPrefix("PUT "), var edited {
                edited["revision"] = (profile["revision"] as? Int ?? 1) + 1; profile = edited; savedProfiles[provider] = edited
            }
            if firstLine.hasPrefix("GET "), let profileProviderOverride { profile["provider"] = profileProviderOverride; profile["revision"] = 999 }
            lock.unlock()
            respond(connection, code: 200, json: profile, holdPath: firstLine.hasPrefix("GET ") ? path : nil); return
        }
        if path == "/v1/chats" {
            let id = ["codex","gemini"].contains(queryProvider) ? codexChatID : "chat-\(name)"
            lock.lock(); let shared = leftOutTitles; lock.unlock()
            lock.lock(); let reported = chatState; lock.unlock()
            lock.lock(); let second = geminiSecondChat; lock.unlock()
            var rows: [[String: Any]] = [["id":id,"title":queryProvider == "codex" ? "Existing Codex thread":"Fixture chat","state":reported]]
            if second, queryProvider == "gemini" { rows.append(["id":secondGeminiChatID,"title":"Second chat","state":reported]) }
            var listing: [String: Any] = ["chats":rows]
            if !shared.isEmpty { listing["leftOut"] = shared }
            respond(connection, code: 200, json: listing, holdPath: path); return
        }
        if path == "/v1/thread" {
            let query = URLComponents(string:"http://localhost" + target)?.queryItems ?? []
            let asked = query.first(where:{$0.name == "chatID"})?.value ?? ""
            lock.lock(); let planned = threadReplies[asked]; lock.unlock()
            guard let planned else { respond(connection, code: 404, json: ["error":"Not found"]); return }
            var reply: [String: Any] = ["provider":queryProvider,"chatID":asked,"status":planned.status,"turns":planned.turns.map { $0 as [String: Any] },"truncated":false]
            if let message = planned.message { reply["message"] = message }
            respond(connection, code: 200, json: reply, holdPath: path); return
        }
        if path == "/v1/artifacts" { respond(connection, code: 200, json: ["artifacts":[]], holdPath: path); return }
        if path == "/v1/navigation" {
            let query = URLComponents(string:"http://localhost" + target)?.queryItems ?? []
            lock.lock()
            navigationGeneration = Int(query.first(where:{$0.name == "generation"})?.value ?? "")
            navigationChatID = query.first(where:{$0.name == "chatID"})?.value
            let nav: [String:Any] = ["active":navigationActive,"session":navigationActive ? navigationSession : NSNull(),"label":"Fixture menu","selection":"First item"]
            lock.unlock(); respond(connection,code:200,json:nav,holdPath:path); return
        }
        if path == "/v1/commands", let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let id = object["id"] as? String {
            if object["hostID"] as? String != hostID { respond(connection, code: 422, json: ["error":"Wrong host"]); return }
            let action = object["action"] as? String ?? ""
            lock.lock(); let droppedAction = droppedActions.contains(action); var custom = actionResults[action]; lock.unlock()
            if droppedAction { connection.cancel(); return }
            if action.hasPrefix("menu") {
                lock.lock()
                let matches = navigationActive && object["navigationSession"] as? String == navigationSession &&
                    object["generation"] as? Int == navigationGeneration && object["chatID"] as? String == navigationChatID
                if matches { acceptedNavigation += 1 }
                if action == "menuHome", matches { navigationActive = false }
                let nav: [String:Any] = ["active":navigationActive,"session":navigationActive ? navigationSession : NSNull(),"label":"Fixture menu","selection":"Next item"]
                lock.unlock()
                guard matches else { respond(connection,code:409,json:["error":"Navigation context changed."]); return }
                if custom == nil { custom = ["status":"confirmed","message":"Navigation fixture"] }
                custom?["navigation"] = nav
            }
            if var custom { custom["id"] = id; respond(connection,code:200,json:custom,holdPath:"/v1/commands/"+action); return }
            if object["action"] as? String == "sendPrompt" {
                if rejected {
                    respond(connection, code: 200, json: ["id":id,"status":"failed","message":"The Mac composer already contains a draft or is unavailable. Nothing was replaced."]); return
                }
                lock.lock(); dispatched.insert(id); let accepted = sendAcceptedState; lock.unlock()
                if dropped { connection.cancel(); return }
                if uncertain { respond(connection, code: 200, json: ["id":id,"status":"uncertain","message":"Test delivery pending"]); return }
                respond(connection,code:200,json:["id":id,"status":accepted,"message":accepted == "queued" ? "Queued for Codex":"Fixture confirmed"],holdPath:"/v1/commands/"+action);return
            }
            respond(connection, code: 200, json: ["id":id,"status":"confirmed","message":"Fixture confirmed"],
                holdPath:"/v1/commands/"+action); return
        }
        if path.hasPrefix("/v1/commands/") {
            let id = String(path.dropFirst("/v1/commands/".count))
            lock.lock(); let known = dispatched.contains(id) && !receiptMissing; let wrongID = receiptWrongID; lock.unlock()
            if known { respond(connection, code: 200, json: ["id":wrongID ? UUID().uuidString : id,"status":receiptState,"message":"Fixture receipt"], holdPath: "/v1/commands/receipt") }
            else { respond(connection, code: 404, json: ["error":"No receipt"]) }
            return
        }
        respond(connection, code: 404, json: ["error":"Not found"])
    }
    private func respond(_ connection: NWConnection, code: Int, json: [String: Any], extra: String = "", holdPath: String? = nil) {
        if let holdPath {
            lock.lock()
            if heldPaths.contains(holdPath) {
                heldResponses[holdPath, default: []].append { self.respond(connection, code: code, json: json, extra: extra) }
                lock.unlock(); return
            }
            lock.unlock()
        }
        let body = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
        var response = Data("HTTP/1.1 \(code) Test\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\(extra)\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}

final class FixtureCredentials: ControllerCredentialVault {
    private var values: [String: String] = [:]
    func token(for hostID: String) -> String? { values[hostID] }
    func save(_ token: String, for hostID: String) throws { values[hostID] = token }
    func remove(for hostID: String) { values.removeValue(forKey: hostID) }
}

/// Exercises the real store capture path without requesting microphone access.
@MainActor final class FixtureDictation: PhoneDictationService {
    var onText: ((String) -> Void)?
    var onState: ((PhoneDictation.State) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var state: PhoneDictation.State = .idle { didSet { onState?(state) } }
    private(set) var starts = 0
    private(set) var recordings = 0
    private var epoch = 0
    private var authorization: CheckedContinuation<Void, Never>?
    var delayAuthorization = false
    var denyPermission = false
    var finalText: String?
    var delayFinalization = false
    private var finalization: CheckedContinuation<Void, Never>?
    func completeFinalization() { let pending = finalization; finalization = nil; pending?.resume() }
    func start() async throws {
        starts += 1; epoch += 1; let current = epoch
        state = .authorizing
        if delayAuthorization {
            delayAuthorization = false
            await withCheckedContinuation { authorization = $0 }
        }
        guard current == epoch else { return }
        if denyPermission { state = .idle; throw PhoneDictation.DictationError.permissions }
        recordings += 1; state = .recording
    }
    func completeAuthorization() { let pending = authorization; authorization = nil; pending?.resume() }
    func emit(_ text: String) { onText?(text) }
    func stop() async {
        guard state == .recording else { cancel(); return }
        state = .finalizing
        if delayFinalization {
            delayFinalization = false
            await withCheckedContinuation { finalization = $0 }
        }
        if let finalText { onText?(finalText); self.finalText = nil }
        state = .idle
    }
    func cancel() { epoch += 1; state = .idle }
    func interrupt() {
        cancel(); onError?("Recording was interrupted. Your partial draft is saved; nothing was sent.")
    }
}

@main struct RemoteHTTPIntegration {
    @MainActor static var count = 0
    @MainActor static func expect(_ value: Bool, _ label: String) {
        count += 1
        if !value { fatalError("FAIL: \(label)") }
    }
    @MainActor static func main() async throws {
        if ProcessInfo.processInfo.arguments.contains("--chat-readiness") {
            try await chatReadinessRegression()
            print("Chat readiness: \(count) integration checks passed")
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--duplicate-slots") {
            try await duplicateSlotRegression()
            print("Duplicate slot identity: \(count) integration checks passed")
            return
        }
        let first = HTTPFixture(name: "fixture-a"), second = HTTPFixture(name: "fixture-b")
        try await first.start(); try await second.start(); defer { first.stop(); second.stop() }
        let client = RemoteClient()
        let status = try await client.fetch(HostStatus.self, host: first.host, token: first.token, path: "/v1/status")
        expect(status.hostID == first.hostID, "Real HTTP status round trip")
        expect(first.received.last?.1["authorization"] == "Bearer \(first.token)", "Bearer only in request header")
        do {
            let _: HostStatus = try await client.fetch(HostStatus.self, host: first.host, token: "invalid", path: "/v1/status")
            fatalError("401 unexpectedly accepted")
        } catch RemoteError.server(let code, _) { expect(code == 401, "401 surfaced without fabricated success") }
        do {
            let _: HostStatus = try await client.fetch(HostStatus.self, host: first.host, token: first.token, path: "/v1/conflict")
            fatalError("409 unexpectedly accepted")
        } catch RemoteError.server(let code, _) { expect(code == 409, "Conflict not treated as saved") }
        do {
            let _: HostStatus = try await client.fetch(HostStatus.self, host: first.host, token: first.token, path: "/v1/redirect")
            fatalError("Redirect unexpectedly followed")
        } catch RemoteError.server(let code, _) { expect(code == 302, "Redirect refused") }
        expect(!first.received.contains { $0.0.contains("/v1/leaked") }, "Redirect cannot forward credentials")
        let _: ChatsResponse = try await client.fetch(ChatsResponse.self, host: first.host, token: first.token, path: "/v1/chats", query: [.init(name:"provider",value:"claude & muse")])
        expect(first.received.last?.0.contains("provider=claude%20%26%20muse") == true, "Query values safely encoded")
        let beforeOversize = first.received.count
        do {
            let _: CommandReceipt = try await client.fetch(CommandReceipt.self, host: first.host, token: first.token, path: "/v1/commands", method:"POST", body:Data(repeating:0,count:131_073))
            fatalError("Oversized prompt unexpectedly posted")
        } catch RemoteError.server(let code, _) { expect(code == 413, "Oversized prompt rejected locally") }
        expect(first.received.count == beforeOversize, "Oversized body never reaches HTTP service")

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("genesis-http-test-\(UUID().uuidString)")
        let freshStore = ControllerStore(client: client, credentials: FixtureCredentials(),
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("fresh")))
        expect(freshStore.hosts.isEmpty && freshStore.selectedHost == nil && !freshStore.isPaired,
               "Fresh install starts without owner-specific Mac entries")
        let firstPairing = PairingPayload(v:1,name:first.name,hostID:first.hostID,baseURL:first.baseURL,token:first.token)
        let firstPairingData = try JSONEncoder().encode(firstPairing).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        try await freshStore.pair(URL(string:"genesiscontroller://pair?data=\(firstPairingData)")!)
        expect(freshStore.hosts.count == 1 && freshStore.selectedHost?.hostID == first.hostID && freshStore.isPaired,
               "First QR pairing adds and selects the verified Mac")
        expect(freshStore.justPairedMac == first.name, "A pairing link tells the screen which Mac was just paired")

        // Removing a Mac forgets its address and its secret on this device.
        let removeCredentials = FixtureCredentials()
        let removeStore = ControllerStore(client: client, credentials: removeCredentials,
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("remove")))
        try await removeStore.pair(URL(string:"genesiscontroller://pair?data=\(firstPairingData)")!)
        let removedID = removeStore.selectedHostID
        expect(removeCredentials.token(for: removedID) != nil, "The paired Mac's secret is saved before removal")
        removeStore.removeHost(removedID)
        expect(removeStore.hosts.isEmpty && removeStore.selectedHost == nil && !removeStore.isPaired,
               "Removing the only Mac leaves the controller unpaired")
        expect(removeCredentials.token(for: removedID) == nil, "Removing a Mac deletes its saved secret")
        let reopened = ControllerStore(client: client, credentials: removeCredentials,
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("remove")))
        expect(reopened.hosts.isEmpty, "A removed Mac stays removed after the app restarts")
        try await removeStore.pair(URL(string:"genesiscontroller://pair?data=\(firstPairingData)")!)
        expect(removeStore.hosts.count == 1 && removeStore.isPaired, "A removed Mac can be paired again")

        // Version 2 pairing: the QR code carries a single-use code, which is
        // traded for a secret that belongs to this device alone.
        let singleUse = String(repeating:"single-use-code-", count:3)
        let codePairing = PairingPayload(v:2,name:first.name,hostID:first.hostID,baseURL:first.baseURL,token:singleUse)
        let codePairingData = try JSONEncoder().encode(codePairing).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        let codePairingURL = URL(string:"genesiscontroller://pair?data=\(codePairingData)")!
        let codeCredentials = FixtureCredentials()
        let codeStore = ControllerStore(client: client, credentials: codeCredentials,
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("code")))
        ControllerStore.deviceName = { "Fixture phone" }
        first.offerPairingCode(singleUse)
        try await codeStore.pair(codePairingURL)
        expect(codeStore.isPaired && codeStore.selectedHost?.hostID == first.hostID, "A single-use code pairs the Mac")
        let kept = codeStore.selectedHost.flatMap { codeCredentials.token(for: $0.id) }
        expect(kept == first.token && kept != singleUse, "The device keeps the secret it was issued, never the single-use code")
        expect(first.pairedDeviceNames.last == "Fixture phone", "Pairing tells the Mac what this device is called")
        let reuseCredentials = FixtureCredentials()
        let reuseStore = ControllerStore(client: client, credentials: reuseCredentials,
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("reuse")))
        do {
            try await reuseStore.pair(codePairingURL)
            fatalError("A used pairing code was accepted")
        } catch RemoteError.server(let code, _) { expect(code == 403, "A used pairing code is refused") }
        expect(reuseStore.hosts.isEmpty && !reuseStore.isPaired && reuseCredentials.token(for: first.hostID) == nil,
               "A refused code pairs nothing and saves no secret")
        let persistence = ControllerPersistence(directory: temporary)
        let credentials = FixtureCredentials()
        try credentials.save(first.token, for: first.name); try credentials.save(second.token, for: second.name)
        defer { credentials.remove(for: first.name); credentials.remove(for: second.name); try? FileManager.default.removeItem(at: temporary) }
        var saved = LocalControllerSettings()
        saved.hosts = [first.host,second.host]; saved.selectedHostID = first.name; saved.selectedProvider = .claude
        saved.selectedChats["\(first.hostID).claude"] = .init(id:"chat-\(first.name)",title:"Fixture chat",state:"Idle")
        saved.selectedChats["\(second.hostID).claude"] = .init(id:"chat-\(second.name)",title:"Other chat",state:"Idle")
        try persistence.save(saved)
        let store = ControllerStore(client: client, credentials: credentials, persistence: persistence)
        await store.refresh()
        expect(store.isPaired && store.status?.hostID == first.hostID, "Store authenticates paired host")
        expect(store.profile.slots.count == 6 && store.chats.count == 1, "Mapping and chat snapshots populated through HTTP")
        // Each key's light is what its chat is doing on the Mac.
        expect(store.activity(slot: 0) == .idle && store.selectedActivity == .idle, "An idle chat's key is idle")
        expect(store.activity(slot: 1) == nil && store.activity(slot: 5) == nil, "A key with no chat has no light")
        for (reported, light) in [("Working", ChatActivity.thinking), ("Needs input", .needsInput), ("Something went wrong", .error), ("Unread", .complete)] {
            first.setChatState(reported); await store.refresh()
            expect(store.activity(slot: 0) == light && store.selectedActivity == light, "A chat the Mac reports as \(reported) lights its key \(light.rawValue)")
        }
        await store.selectChat(store.chats[0])
        expect(store.activity(slot: 0) == .idle, "Opening a finished chat clears its light at once, without waiting for the Mac")
        first.setChatState("Idle"); await store.refresh()
        expect(store.activity(slot: 0) == .idle, "The Mac then agrees")
        // Between full refreshes only the chat list is re-read.
        func requests(_ prefix: String) -> Int { first.received.filter { $0.0.hasPrefix(prefix) }.count }
        let before = (requests("GET /v1/chats"), requests("GET /v1/profile"), requests("GET /v1/artifacts"), requests("GET /v1/status"))
        first.setChatState("Working"); await store.refreshLights()
        expect(store.activity(slot: 0) == .thinking, "A lights refresh picks up a chat that started working")
        expect(requests("GET /v1/chats") == before.0 + 1 && requests("GET /v1/profile") == before.1 && requests("GET /v1/artifacts") == before.2 && requests("GET /v1/status") == before.3,
               "A lights refresh asks the Mac for the chat list and nothing else")
        // A Mac that stops answering takes its lights with it: the last colors would be a guess.
        first.setStatusUnavailable(true); await store.refresh()
        expect(!store.lightsAreLive && store.activity(slot: 0) == nil && store.selectedActivity == nil, "An unreachable Mac shows no lights")
        let offlineChats = requests("GET /v1/chats")
        await store.refreshLights()
        expect(requests("GET /v1/chats") == offlineChats, "No lights refresh is attempted while the Mac is unreachable")
        first.setStatusUnavailable(false); first.setChatState("Idle"); await store.refresh()
        expect(store.lightsAreLive && store.activity(slot: 0) == .idle, "The lights come back with the Mac")

        // A press that cannot act says what it needs, and offers the step when there is one.
        let keptDraft = store.draft
        store.draft = ""
        var need = store.hint(forAction: "sendPrompt")
        expect(need.title == "Nothing to send yet" && need.step == .writeDraft && need.stepLabel == "Type a draft",
               "Send with an empty draft says there is nothing to send and offers the draft box")
        store.lastError = nil
        let ran = await store.runAction("sendPrompt")
        expect(!ran && store.hint?.title == "Nothing to send yet" && store.lastError == nil,
               "A key mapped to Send shows that hint, not a general error")
        store.hint = nil
        store.returnHome()
        expect(store.selectedChat == nil && store.selectedSlotIndex == nil, "Home leaves no chat selected")
        need = store.hint(forAction: "sendPrompt")
        expect(need.title == "Choose a chat first" && need.step == nil && need.message.contains("Send"),
               "Send with no chat open says to choose one, by name")
        need = store.hint(forAction: "dictate")
        expect(need.title == "Choose a chat first" && need.message.contains("Hold to Talk"), "Hold to Talk with no chat says the same in its own words")
        first.setStatusUnavailable(true); await store.refresh()
        need = store.hint(forAction: "sendPrompt")
        expect(need.title.hasPrefix("Can’t reach") && need.step == .refresh && need.stepLabel == "Refresh",
               "With the Mac away, Send says so and offers to try again")
        need = store.hint(forAction: "dictate")
        expect(need.title == "Choose a chat first", "Recording a draft does not need the Mac, only a chat")
        first.setStatusUnavailable(false); await store.refresh()
        await store.openSlot(0)
        expect(store.selectedChat != nil && store.selectedSlotIndex == 0, "Pressing the key opens the chat again")
        store.draft = keptDraft
        let emptyKeys = ControllerStore(client: client, credentials: FixtureCredentials(),
            persistence: ControllerPersistence(directory: temporary.appendingPathComponent("hints-unpaired")))
        need = emptyKeys.hint(forAction: "sendPrompt")
        expect(need.title == "Pair a Mac first" && need.step == .pairMac && need.stepLabel == "Open Settings", "An unpaired device is sent to pair, with the button")
        let beforeVoice = first.received.count
        await store.startNativeVoice()
        expect(first.received.count == beforeVoice, "Unavailable native voice cannot issue a network command")
        let wrongIdentity = PairingPayload(v:1,name:"Wrong Mac",hostID:UUID().uuidString,baseURL:first.baseURL,token:first.token)
        let b64 = try JSONEncoder().encode(wrongIdentity).base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        do {
            try await store.pair(URL(string:"genesiscontroller://pair?data=\(b64)")!)
            fatalError("Wrong host pairing accepted")
        } catch RemoteError.wrongHost { expect(true, "Pairing verifies identity through live status") }
        expect(credentials.token(for:wrongIdentity.hostID) == nil && store.selectedHostID == first.name, "Failed pairing neither saves token nor switches target")
        store.draft = "An explicit test prompt\nwith punctuation & Unicode café."
        expect(first.sendCount == 0, "Editing a draft never sends")
        first.setUncertain(true)
        await store.sendDraft()
        expect(first.sendCount == 1, "Explicit Send dispatches once")
        expect(store.hasUnresolvedSend && !store.canSend, "Uncertain delivery disables duplicate Send")
        expect(store.activity(slot: 0) == .error && store.selectedActivity == .error, "A Send whose result is unknown turns that chat's key to error")
        await store.sendDraft()
        expect(first.sendCount == 1, "Second tap cannot dispatch while result is unresolved")
        let posted = first.received.last { $0.0.hasPrefix("POST /v1/commands ") }!
        let command = try JSONDecoder().decode(RemoteCommand.self, from: posted.2)
        expect(command.chatID == "chat-\(first.name)" && command.hostID == first.hostID, "Send pinned to exact host/chat")
        expect(command.text == store.draft, "Reviewed text preserved through HTTP JSON encoding")
        let restored = ControllerStore(client: client, credentials: credentials, persistence: persistence)
        expect(restored.hasUnresolvedSend && restored.draft == store.draft, "Restart retains both draft and original request ID")
        first.confirmReceipt()
        await restored.refresh()
        expect(!restored.hasUnresolvedSend && restored.draft.isEmpty, "GET receipt confirms delivery and clears matching draft")
        expect(first.sendCount == 1, "Receipt recovery never posts again")
        // An unconfirmed Send on a chat that is not open is checked as well, so its red key clears without opening it.
        expect(store.unresolvedSendCount == 1, "The first controller still holds the unconfirmed Send")
        store.selectProvider(.codex)
        for _ in 0..<100 {
            await store.refresh()
            if store.unresolvedSendCount == 0 { break }
            try? await Task.sleep(nanoseconds:20_000_000)
        }
        expect(store.unresolvedSendCount == 0 && first.sendCount == 1, "A refresh resolves an unconfirmed Send on another chat, and never posts again")
        store.selectProvider(.claude)
        expect(!store.hasUnresolvedSend && store.activity(slot: 0) != .error, "Its key is no longer red when you come back")
        try? await Task.sleep(nanoseconds:200_000_000)

        store.acknowledgeUncertainSend(wasSent: true)
        store.draft = "Draft for first Mac"
        first.delayStatus(0.4)
        let oldRefresh = Task { await store.refresh() }
        try? await Task.sleep(nanoseconds:50_000_000)
        store.selectHost(second.name)
        store.draft = "Draft for second Mac"
        await oldRefresh.value
        try? await Task.sleep(nanoseconds:200_000_000)
        expect(store.status?.hostID == second.hostID, "Delayed first-host status cannot replace second-host state")
        expect(store.draft == "Draft for second Mac", "Delayed response cannot change current draft")
        store.selectHost(first.name)
        expect(store.draft == "Draft for first Mac", "Returning to first Mac restores only its own draft")
        expect(first.sendCount == 1 && second.sendCount == 0, "Switching never sends saved drafts")
        first.delayStatus(0)
        await store.refresh()
        try? await Task.sleep(nanoseconds:450_000_000)
        await store.refresh()
        first.dropSendResponse(true)
        store.draft = "Lost response fixture"
        await store.sendDraft()
        expect(!store.hasUnresolvedSend && store.lastReceipt?.status == "confirmed" && store.lastError == nil,
               "Lost POST response checks the exact receipt before showing a false warning")
        expect(first.sendCount == 2, "Transport loss retains one distinct command identity")
        first.confirmReceipt(); first.dropSendResponse(false)
        await store.recoverPendingSend()
        expect(!store.hasUnresolvedSend && store.draft.isEmpty && first.sendCount == 2, "Receipt lookup recovers after network loss without another command")
        store.setForeground(false)

        // Latency regression: hold each read reply at the server. All independent
        // requests must arrive before any is released, without blocking actions.
        let fast = HTTPFixture(name: "fixture-responsive"); try await fast.start(); defer { fast.stop() }
        try credentials.save(fast.token, for: fast.name)
        var responsiveSettings = LocalControllerSettings()
        responsiveSettings.hosts = [fast.host, second.host]; responsiveSettings.selectedHostID = fast.name
        responsiveSettings.selectedChats["\(fast.hostID).claude"] = .init(id: "chat-\(fast.name)", title: "Fixture chat", state: "Idle")
        responsiveSettings.selectedChats["\(second.hostID).claude"] = .init(id: "chat-\(second.name)", title: "Second fixture chat", state: "Idle")
        let responsivePersistence = ControllerPersistence(directory: temporary.appendingPathComponent("responsive"))
        try responsivePersistence.save(responsiveSettings)
        let responsive = ControllerStore(client: client, credentials: credentials, persistence: responsivePersistence)
        await responsive.refresh()
        fast.rejectSend(true)
        responsive.draft = "Keep this reviewed draft after a rejected Send"
        await responsive.sendDraft()
        expect(responsive.lastError?.contains("composer") == true && responsive.draft == "Keep this reviewed draft after a rejected Send",
               "Rejected Send reports the composer problem without deleting the phone draft")
        fast.hold("/v1/commands/openChat")
        let openAfterFailure = Task { await responsive.openSlot(0) }
        for _ in 0..<100 {
            if fast.heldCount("/v1/commands/openChat") == 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(responsive.isBusy && responsive.lastError == nil && responsive.lastReceipt == nil,
               "A new navigation command clears the old error and receipt while awaiting confirmation")
        fast.release("/v1/commands/openChat")
        await openAfterFailure.value
        let attemptedActions = fast.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) }.map(\.action)
        expect(attemptedActions == ["sendPrompt", "openChat"] && responsive.lastError == nil && fast.sendCount == 0,
               "A thread tap clears the earlier Send warning and issues only openChat")
        expect(responsive.draft == "Keep this reviewed draft after a rejected Send",
               "Returning to the same thread keeps its unsent draft intact")
        fast.rejectSend(false)
        // Let changeChat's independent shelf fetch finish before holding the next cycle.
        await responsive.refresh()
        let readPaths = ["/v1/profile", "/v1/chats", "/v1/artifacts"]
        readPaths.forEach { fast.hold($0) }
        let artifactsBefore = fast.requestCount("/v1/artifacts")
        let overlappingReads = Task { await responsive.refresh() }
        for _ in 0..<100 {
            if readPaths.allSatisfy({ fast.heldCount($0) == 1 }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(readPaths.allSatisfy { fast.heldCount($0) == 1 }, "Profile, chats and artifacts overlap after verified status")
        async let duplicateShelf: Void = responsive.refreshArtifacts()
        async let repeatedShelf: Void = responsive.refreshArtifacts()
        _ = await (duplicateShelf, repeatedShelf)
        expect(fast.requestCount("/v1/artifacts") == artifactsBefore + 1, "Overlapping artifact refreshes share one request per selection")
        let mapping = SlotMapping(index: 0, kind: "chat", title: "New mapping", targetID: "chat-updated")
        let savedMapping = await responsive.saveSlot(mapping)
        expect(savedMapping && responsive.profile.revision == 2, "Mapping save completes while older read replies are pending")
        readPaths.forEach { fast.release($0) }
        await overlappingReads.value
        expect(responsive.profile.revision == 2 && responsive.profile.slots[0] == mapping,
               "A delayed profile snapshot cannot overwrite the mapping just saved")
        expect(responsivePersistence.load().profiles["\(fast.hostID).claude"]?.slots[0] == mapping,
               "The newer mapping survives reopening persisted state")

        fast.hold("/v1/chats"); fast.hold("/v1/artifacts")
        let slowBackground = Task { await responsive.refresh() }
        for _ in 0..<100 {
            if fast.heldCount("/v1/chats") == 1 && fast.heldCount("/v1/artifacts") == 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let another = ChatRecord(id: "chat-another", title: "Another fixture chat", state: "Idle")
        await responsive.selectChat(another)
        expect(responsive.selectedChat?.id == another.id && !responsive.isBusy && responsive.canDictate,
               "Confirmed chat opens and unlocks talk before background scans finish")
        let navigation = fast.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) }.last
        expect(navigation?.action == "openChat" && navigation?.chatID == another.id && fast.sendCount == 0,
               "Responsive navigation remains a confirmed explicit command without sending a draft")
        responsive.selectHost(second.name)
        responsive.draft = "Second Mac draft during delayed first-Mac reads"
        fast.release("/v1/chats"); fast.release("/v1/artifacts")
        await slowBackground.value
        for _ in 0..<100 {
            if responsive.status?.hostID == second.hostID && responsive.chats.first?.id == "chat-\(second.name)" { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(responsive.status?.hostID == second.hostID && responsive.chats.first?.id == "chat-\(second.name)",
               "Delayed parallel snapshots cannot replace the newly selected Mac")
        expect(responsive.draft == "Second Mac draft during delayed first-Mac reads" && fast.sendCount == 0 && second.sendCount == 0,
               "Switching during parallel refresh preserves the new target draft without sending")

        // Receipt presentation belongs to its command. Recovery may finish while
        // another action or target is active; the journal still reconciles safely.
        let receiptFixture = HTTPFixture(name: "fixture-receipts"); try await receiptFixture.start(); defer { receiptFixture.stop() }
        try credentials.save(receiptFixture.token, for: receiptFixture.name)
        var receiptSettings = LocalControllerSettings()
        receiptSettings.hosts = [receiptFixture.host, second.host]; receiptSettings.selectedHostID = receiptFixture.name
        receiptSettings.selectedChats["\(receiptFixture.hostID).claude"] = .init(id:"chat-\(receiptFixture.name)",title:"Receipt fixture",state:"Idle")
        receiptSettings.selectedChats["\(second.hostID).claude"] = .init(id:"chat-\(second.name)",title:"Second fixture",state:"Idle")
        let receiptPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("receipts"))
        try receiptPersistence.save(receiptSettings)
        let receiptStore = ControllerStore(client:client,credentials:credentials,persistence:receiptPersistence)
        await receiptStore.refresh()
        receiptFixture.dropSendResponse(true)
        receiptStore.draft = "Pending receipt stays protected"
        await receiptStore.sendDraft()
        expect(receiptStore.hasUnresolvedSend && receiptStore.lastReceipt?.status == "pending" && !receiptStore.canSend,
               "A readback still pending preserves the journal and blocks another Send")
        await receiptStore.runAction("sendPrompt")
        expect(receiptFixture.sendCount == 1, "Repeated tap while receipt is pending never posts again")
        receiptFixture.confirmReceipt(); await receiptStore.recoverPendingSend()
        expect(!receiptStore.hasUnresolvedSend && receiptStore.lastError == nil && receiptStore.draft.isEmpty,
               "Confirmed recovery clears only its own unresolved-Send alert")

        receiptFixture.dropSendResponse(false); receiptFixture.setUncertain(true)
        receiptStore.draft = "Recover without clearing a newer warning"
        await receiptStore.sendDraft()
        receiptFixture.hold("/v1/commands/receipt")
        let recoveryWithNewError = Task { await receiptStore.recoverPendingSend() }
        for _ in 0..<100 {
            if receiptFixture.heldCount("/v1/commands/receipt") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        receiptStore.lastError = "Microphone permission unavailable."
        receiptFixture.release("/v1/commands/receipt"); await recoveryWithNewError.value
        expect(!receiptStore.hasUnresolvedSend && receiptStore.lastError == "Microphone permission unavailable.",
               "Late confirmed recovery preserves an unrelated newer error")

        receiptStore.draft = "Recover without replacing a newer command receipt"
        await receiptStore.sendDraft()
        receiptFixture.hold("/v1/commands/receipt")
        let recoveryWithNewCommand = Task { await receiptStore.recoverPendingSend() }
        for _ in 0..<100 {
            if receiptFixture.heldCount("/v1/commands/receipt") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        await receiptStore.stopResponse()
        let newerReceipt = receiptStore.lastReceipt
        receiptFixture.release("/v1/commands/receipt"); await recoveryWithNewCommand.value
        expect(!receiptStore.hasUnresolvedSend && receiptStore.lastReceipt == newerReceipt && newerReceipt?.isConfirmed == true,
               "An older Send readback reconciles its journal without replacing the newer Stop receipt")

        receiptFixture.dropSendResponse(true); receiptFixture.setReceiptMissing(true)
        receiptStore.draft = "Unknown receipt must not be sent twice"
        let beforeUnknown = receiptFixture.sendCount
        await receiptStore.sendDraft(); await receiptStore.sendDraft()
        expect(receiptStore.hasUnresolvedSend && receiptStore.lastReceipt?.status == "uncertain" && receiptFixture.sendCount == beforeUnknown + 1,
               "Unknown receipt stays protected with exactly one POST")
        receiptStore.acknowledgeUncertainSend(wasSent:false)
        receiptFixture.setReceiptMissing(false); receiptFixture.setReceiptWrongID(true)
        receiptStore.draft = "Mismatched receipt must not confirm"
        await receiptStore.sendDraft(); await receiptStore.recoverPendingSend()
        expect(receiptStore.hasUnresolvedSend && !receiptStore.draft.isEmpty && receiptStore.lastReceipt?.status == "uncertain",
               "Receipt ID mismatch never confirms or clears the draft")
        receiptStore.acknowledgeUncertainSend(wasSent:false); receiptFixture.setReceiptWrongID(false)

        receiptFixture.hold("/v1/commands/receipt")
        receiptStore.draft = "Deadline preserves this draft"
        let deadlineStart = ProcessInfo.processInfo.systemUptime
        await receiptStore.sendDraft()
        let readbackDuration = ProcessInfo.processInfo.systemUptime - deadlineStart
        expect(readbackDuration < 3.5 && !receiptStore.isBusy && receiptStore.hasUnresolvedSend,
               "Immediate receipt readback has a bounded wall-clock deadline and releases busy state")
        let timedOutID = receiptStore.lastReceipt?.id
        receiptFixture.release("/v1/commands/receipt")
        try? await Task.sleep(nanoseconds:80_000_000)
        expect(receiptStore.hasUnresolvedSend && receiptStore.lastReceipt?.id == timedOutID && !receiptStore.draft.isEmpty,
               "A cancelled readback cannot later confirm silently when its delayed response arrives")
        await receiptStore.recoverPendingSend()
        expect(!receiptStore.hasUnresolvedSend && receiptStore.lastError == nil && receiptStore.draft.isEmpty,
               "A fresh background receipt check confirms after the short readback deadline")

        receiptFixture.dropSendResponse(false)
        receiptStore.draft = "Original Mac draft awaiting receipt"
        await receiptStore.sendDraft()
        receiptFixture.hold("/v1/commands/receipt")
        let switchedRecovery = Task { await receiptStore.recoverPendingSend() }
        for _ in 0..<100 {
            if receiptFixture.heldCount("/v1/commands/receipt") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        receiptStore.selectHost(second.name)
        receiptStore.draft = "New Mac draft must stay untouched"
        receiptStore.lastError = "New Mac warning"
        receiptFixture.release("/v1/commands/receipt"); await switchedRecovery.value
        expect(receiptStore.selectedHostID == second.name && receiptStore.draft == "New Mac draft must stay untouched" &&
               receiptStore.lastReceipt == nil && receiptStore.lastError == "New Mac warning",
               "Recovery for a previous Mac cannot change the new target's draft, receipt, or alert")
        let originalRoute = DraftRoute(hostID:receiptFixture.hostID,provider:"claude",chatID:"chat-\(receiptFixture.name)")
        expect(receiptPersistence.load().ledger.pendingSends[originalRoute.storageKey] == nil,
               "Original Send is still reconciled in persistence after switching Macs")
        let sendPosts = receiptFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) }.filter { $0.action == "sendPrompt" }
        expect(receiptFixture.sendCount == 7 && sendPosts.count == 7, "All receipt scenarios use one POST per explicit Send and no retries")
        print(String(format:"Receipt readback deadline observed: %.2f seconds", readbackDuration))

        // Codex can expose existing chats independently of prompt delivery.
        let codexFixture = HTTPFixture(name:"fixture-codex"); try await codexFixture.start(); defer { codexFixture.stop() }
        let claudeInfo = ProviderInfo(id:"claude",name:"Claude",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","stop","artifacts"],reason:nil)
        let codexInfo = ProviderInfo(id:"codex",name:"Codex",installed:true,readiness:"ready",capabilities:["openChat","artifacts"],reason:"Chat switching is available. Sending is not verified.")
        codexFixture.setProviders([claudeInfo,codexInfo])
        try credentials.save(codexFixture.token, for:codexFixture.name)
        var codexSettings = LocalControllerSettings()
        codexSettings.hosts = [codexFixture.host]; codexSettings.selectedHostID = codexFixture.name; codexSettings.selectedProvider = .codex
        codexSettings.selectedChats["\(codexFixture.hostID).claude"] = .init(id:"chat-\(codexFixture.name)",title:"Claude fixture",state:"Idle")
        let codexPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("codex"))
        try codexPersistence.save(codexSettings)
        let codexSpeech = FixtureDictation()
        let codexStore = ControllerStore(client:client,credentials:credentials,persistence:codexPersistence,speech:codexSpeech)
        await codexStore.refresh()
        expect(codexStore.canMapChats && codexStore.navigationOnly && codexStore.chats.first?.id == codexFixture.codexChatID,
               "Navigation-only Codex lists existing UUID-addressed chats without Send capability")
        let codexMapping = SlotMapping(index:0,kind:"chat",title:"Existing Codex thread",targetID:codexFixture.codexChatID)
        let codexSaved = await codexStore.saveSlot(codexMapping)
        await codexStore.openSlot(0)
        let codexOpen = codexFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }.last
        expect(codexSaved && codexStore.profile.provider == "codex" && codexStore.selectedChat?.id == codexFixture.codexChatID &&
               codexOpen?.provider == "codex" && codexOpen?.action == "openChat" && codexOpen?.chatID == codexFixture.codexChatID,
               "Codex A-slot save and open target the exact existing thread and provider")
        codexStore.draft = "Existing local Codex draft"
        expect(!codexStore.canSend && codexStore.canDictate && codexStore.availableShortcuts == [.dictate,.artifacts],
               "Codex can capture a local draft without enabling remote Send")
        expect(codexStore.dictationControl.label == "HOLD TO TALK" && codexStore.dictationControl.summary?.contains("iPhone draft") == true,
               "Codex mic offers local capture and clearly distinguishes the destination")
        let commandCount = codexFixture.received.filter { $0.0.hasPrefix("POST /v1/commands ") }.count
        await codexStore.sendDraft(); await codexStore.stopResponse(); await codexStore.startNativeVoice()
        expect(codexFixture.received.filter { $0.0.hasPrefix("POST /v1/commands ") }.count == commandCount && !codexStore.isRecording &&
               !codexStore.hasUnresolvedSend && codexStore.draft == "Existing local Codex draft",
               "Unsupported Codex delivery controls cannot create a Send journal or remove the draft")
        let localTalkMapped = await codexStore.saveSlot(.init(index:2,kind:"action",title:"Hold to talk",targetID:"dictate"))
        let localQuickMapped = await codexStore.saveQuickAction(1,actionID:"dictate")
        await codexStore.openSlot(2)
        expect(localTalkMapped && localQuickMapped && codexStore.isRecording && codexSpeech.starts == 1,
               "Mapped Talk starts local recording instead of requesting a nonexistent panel")
        await codexStore.startDictation()
        expect(codexSpeech.recordings == 1 && codexStore.isRecording && !codexStore.canSend,
               "Codex Hold to talk starts the phone capture service while Send remains unavailable")
        codexSpeech.emit("Partial words")
        codexSpeech.emit("  ")
        expect(codexStore.draft == "Existing local Codex draft\nPartial words", "Empty speech results cannot erase a valid partial draft")
        codexSpeech.finalText = "Final words from local dictation."
        codexSpeech.delayFinalization = true
        let finalizingShortcut = Task { await codexStore.runAction("dictate") }
        for _ in 0..<100 { if codexStore.isFinalizing { break }; await Task.yield() }
        await codexStore.stopDictation()
        expect(codexStore.isFinalizing && !codexStore.sendReady, "A duplicate release does not finish the pending transcript early")
        codexSpeech.completeFinalization()
        let stoppedFromShortcut = await finalizingShortcut.value
        expect(stoppedFromShortcut && !codexStore.isRecording && codexStore.sendReady,
               "A second mapped Talk activation finalizes the draft for review without sending")
        let codexRoute = DraftRoute(hostID:codexFixture.hostID,provider:"codex",chatID:codexFixture.codexChatID)
        expect(!codexStore.isRecording && codexStore.draft == "Existing local Codex draft\nFinal words from local dictation." &&
               codexPersistence.load().ledger.text(for:codexRoute) == codexStore.draft,
               "Release finalizes and persists dictated text for the exact Codex chat without sending")
        await codexStore.sendDraft()
        expect(codexFixture.received.filter { $0.0.hasPrefix("POST /v1/commands ") }.count == commandCount &&
               !codexStore.canSend && !codexStore.hasUnresolvedSend,
               "Recording, release, and a disabled Send never post commands or create a delivery journal")
        codexStore.draft = "Existing local Codex draft"
        codexSpeech.delayAuthorization = true
        let pendingCapture = Task { await codexStore.startDictation() }
        for _ in 0..<100 { if codexSpeech.state == .authorizing { break }; await Task.yield() }
        await codexStore.stopDictation(); codexSpeech.completeAuthorization(); await pendingCapture.value
        expect(codexSpeech.recordings == 1 && !codexStore.isRecording && codexStore.draft == "Existing local Codex draft",
               "Releasing Codex Talk during permission startup prevents a later microphone start")
        codexSpeech.denyPermission = true; await codexStore.startDictation(); codexSpeech.denyPermission = false
        expect(!codexStore.isRecording && codexStore.lastError?.contains("Settings") == true && codexStore.draft == "Existing local Codex draft",
               "Denied microphone permission preserves the local Codex draft and offers typed input")
        _ = await codexStore.saveSlot(.init(index:1,kind:"action",title:"Legacy Send shortcut",targetID:"sendPrompt"))
        await codexStore.openSlot(1)
        expect(codexStore.hint?.title == "Send isn’t connected for Codex here" && codexStore.hint?.step == nil && codexStore.draft == "Existing local Codex draft" &&
               codexFixture.received.filter { $0.0.hasPrefix("POST /v1/commands ") }.count == commandCount,
               "An older unsupported Send mapping explains its limitation without dispatching or discarding text")
        let capturePersistence = ControllerPersistence(directory:temporary.appendingPathComponent("codex-capture"))
        var captureSettings = codexPersistence.load()
        captureSettings.hosts.append(second.host)
        let otherCodexChat = ChatRecord(id:UUID().uuidString,title:"Other Mac Codex chat",state:"Idle")
        captureSettings.selectedChats["\(second.hostID).codex"] = otherCodexChat
        let otherCodexRoute = DraftRoute(hostID:second.hostID,provider:"codex",chatID:otherCodexChat.id)
        captureSettings.ledger.set("Other Mac draft",for:otherCodexRoute)
        try capturePersistence.save(captureSettings)
        let captureSpeech = FixtureDictation()
        let captureStore = ControllerStore(client:client,credentials:credentials,persistence:capturePersistence,speech:captureSpeech)
        await captureStore.refresh()
        await captureStore.startDictation(); captureSpeech.emit("Preserved before switching.")
        let oldTranscript = captureSpeech.onText
        let capturedText = captureStore.draft
        captureStore.selectProvider(.claude); captureStore.draft = "Separate Claude draft"
        oldTranscript?("Late Codex words")
        expect(!captureStore.isRecording && captureStore.draft == "Separate Claude draft" &&
               capturePersistence.load().ledger.text(for:codexRoute) == capturedText,
               "Changing provider stops local Codex capture and ignores its late transcript without losing either draft")
        captureStore.selectProvider(.codex); captureStore.selectHost(second.name)
        oldTranscript?("Late words for another Mac")
        expect(captureStore.draft == "Other Mac draft" && captureStore.selectedHostID == second.name,
               "Changing Macs restores its own Codex draft and rejects old microphone output")
        captureStore.selectHost(codexFixture.name)
        for _ in 0..<100 {
            if captureStore.canDictate && captureStore.providerInfo?.readiness == "ready" { break }
            try? await Task.sleep(nanoseconds:10_000_000); await captureStore.refresh()
        }
        await captureStore.startDictation(); captureSpeech.emit("Before selecting another chat.")
        let oldChatTranscript = captureSpeech.onText
        let originalChatDraft = captureStore.draft
        let nextCodexChat = ChatRecord(id:UUID().uuidString,title:"Second Codex chat",state:"Idle")
        await captureStore.selectChat(nextCodexChat)
        oldChatTranscript?("Late first-chat words")
        expect(captureStore.selectedChat?.id == nextCodexChat.id && captureStore.draft.isEmpty && !captureStore.isRecording &&
               capturePersistence.load().ledger.text(for:codexRoute) == originalChatDraft,
               "Selecting another Codex chat cancels capture and preserves text only under its original UUID")
        await captureStore.startDictation(); captureSpeech.emit("Interrupted draft")
        captureSpeech.interrupt()
        expect(!captureStore.isRecording && captureStore.sendReady && captureStore.draft == "Interrupted draft" && captureStore.lastError?.contains("interrupted") == true,
               "Audio interruption leaves the captured Codex draft available for editing")
        let interruptedCallback = captureSpeech.onText
        interruptedCallback?("Late interrupted callback")
        expect(captureStore.draft == "Interrupted draft", "An interrupted recording cannot overwrite a draft with late speech")
        await captureStore.startDictation()
        codexFixture.setProviders([])
        await captureStore.refresh()
        expect(captureStore.canRunAction("dictate") && captureStore.actionUnavailableReason("dictate") == nil,
               "The mapped microphone remains stoppable when the Mac loses provider readiness")
        let offlineStopped = await captureStore.runAction("dictate")
        expect(offlineStopped && !captureStore.isRecording && captureStore.sendReady && captureStore.draft == "Interrupted draft",
               "Stopping an offline recording preserves its draft and review state")
        codexFixture.setProviders([claudeInfo,codexInfo]); await captureStore.refresh()
        captureSpeech.delayAuthorization = true
        let obsoleteAuthorization = Task { await captureStore.startDictation() }
        for _ in 0..<100 { if captureSpeech.state == .authorizing { break }; await Task.yield() }
        await captureStore.stopDictation()
        await captureStore.startDictation()
        captureSpeech.completeAuthorization(); await obsoleteAuthorization.value
        expect(captureStore.isRecording && captureSpeech.state == .recording,
               "A canceled authorization finishing later cannot cancel the next recording")
        await captureStore.stopDictation()
        captureStore.setForeground(true)
        captureSpeech.delayAuthorization = true
        let backgroundCapture = Task { await captureStore.startDictation() }
        for _ in 0..<100 { if captureSpeech.state == .authorizing { break }; await Task.yield() }
        let recordingsBeforeBackground = captureSpeech.recordings
        captureStore.setForeground(false); captureSpeech.completeAuthorization(); await backgroundCapture.value
        expect(!captureStore.isRecording && captureSpeech.recordings == recordingsBeforeBackground && captureStore.draft == "Interrupted draft",
               "Backgrounding during Codex microphone authorization prevents a deferred recording start")
        let captureRestored = ControllerStore(client:client,credentials:credentials,persistence:capturePersistence,speech:FixtureDictation())
        expect(captureRestored.draft == "Interrupted draft" && captureRestored.selectedChat?.id == nextCodexChat.id &&
               capturePersistence.load().ledger.text(for:codexRoute) == originalChatDraft &&
               capturePersistence.load().ledger.text(for:otherCodexRoute) == "Other Mac draft" &&
               capturePersistence.load().ledger.pendingSends.isEmpty,
               "Restart restores local capture drafts by exact Mac/provider/chat without creating pending delivery")
        let correctCodexProfile = codexStore.profile
        codexFixture.overrideProfileProvider("claude"); await codexStore.refresh(); codexFixture.overrideProfileProvider(nil)
        expect(codexStore.profile == correctCodexProfile,
               "A wrong-provider profile is rejected even with a newer revision")
        codexFixture.hold("/v1/chats")
        let oldCodexRefresh = Task { await codexStore.refresh() }
        for _ in 0..<100 {
            if codexFixture.heldCount("/v1/chats") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        codexStore.selectProvider(.claude)
        codexStore.draft = "Claude draft stays separate"
        for _ in 0..<100 {
            if codexFixture.heldCount("/v1/chats") == 2 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        codexFixture.release("/v1/chats"); await oldCodexRefresh.value
        for _ in 0..<100 {
            if codexStore.chats.first?.id == "chat-\(codexFixture.name)" && !codexStore.isRefreshingChats { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        expect(codexStore.selectedProvider == .claude && codexStore.profile.provider == "claude" &&
               codexStore.chats.first?.id == "chat-\(codexFixture.name)" && codexStore.draft == "Claude draft stays separate" && codexStore.canDictate,
               "Delayed Codex refresh cannot replace Claude chats, mappings, draft, or working Talk control")
        expect(codexStore.dictationControl.label == "HOLD TO TALK" && codexStore.dictationControl.explanation == nil,
               "Switching back to ready Claude restores the normal Hold-to-talk presentation")
        codexFixture.setUncertain(true); codexFixture.confirmReceipt()
        await codexStore.sendDraft()
        codexFixture.hold("/v1/commands/receipt")
        let crossProviderRecovery = Task { await codexStore.recoverPendingSend() }
        for _ in 0..<100 {
            if codexFixture.heldCount("/v1/commands/receipt") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        codexStore.selectProvider(.codex)
        codexFixture.release("/v1/commands/receipt"); await crossProviderRecovery.value
        expect(codexStore.selectedProvider == .codex && codexStore.draft == "Existing local Codex draft" && codexStore.lastReceipt == nil,
               "Late Claude Send recovery cannot overwrite the selected Codex draft or receipt")
        let claudeRoute = DraftRoute(hostID:codexFixture.hostID,provider:"claude",chatID:"chat-\(codexFixture.name)")
        expect(codexPersistence.load().ledger.pendingSends[claudeRoute.storageKey] == nil && codexFixture.sendCount == 1,
               "Claude Send reconciles separately and no Codex Send is issued")
        for _ in 0..<100 {
            if codexStore.canMapChats { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        var unavailableCodex = codexInfo; unavailableCodex.readiness = "unavailable"; unavailableCodex.capabilities = ["artifacts"]
        unavailableCodex.reason = "Codex chat navigation is unavailable on this host."
        codexFixture.setProviders([claudeInfo,unavailableCodex])
        await codexStore.refresh()
        for _ in 0..<100 {
            if codexStore.providerInfo?.readiness == "unavailable" { break }
            try? await Task.sleep(nanoseconds:10_000_000)
            await codexStore.refresh()
        }
        expect(!codexStore.canMapChats && codexStore.chatAvailabilityMessage == unavailableCodex.reason && codexStore.availableShortcuts == [.artifacts],
               "Unsupported Codex reports the actual limitation instead of claiming there are no chats")

        // The Mac says which chats it left out for sharing a title.
        codexFixture.setProviders([claudeInfo,codexInfo])
        codexFixture.setLeftOut(["Hello","Muse Lens initialization"])
        for _ in 0..<100 {
            await codexStore.refresh()
            if !codexStore.leftOutChatTitles.isEmpty { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        expect(codexStore.leftOutChatTitles == ["Hello","Muse Lens initialization"] && codexStore.leftOutChatsNotice?.contains("2 titles") == true,
               "The phone reports which chat titles the Mac left out")
        codexFixture.setLeftOut([])
        for _ in 0..<100 {
            await codexStore.refresh()
            if codexStore.leftOutChatTitles.isEmpty { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        expect(codexStore.leftOutChatsNotice == nil, "The notice goes once the titles are unique again")
        codexFixture.setProviders([claudeInfo,unavailableCodex]); await codexStore.refresh()

        // The Mac can offer to restart an app's background service while it cannot be reached.
        expect(!codexStore.canRestartProviderService, "No restart is offered unless the Mac offers one")
        var lostService = unavailableCodex; lostService.capabilities = ["restartService","artifacts"]
        lostService.reason = "Codex’s background service lost its connection file."
        codexFixture.setProviders([claudeInfo,lostService])
        for _ in 0..<100 {
            await codexStore.refresh()
            if codexStore.canRestartProviderService { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        expect(codexStore.canRestartProviderService && !codexStore.canOpenProviderApp, "A lost service offers a restart, not an app launch")
        func restartCommands() -> Int {
            codexFixture.received.filter { $0.0.hasPrefix("POST /v1/commands") && String(data:$0.2,encoding:.utf8)?.contains("\"restartService\"") == true }.count
        }
        let restartsBefore = restartCommands()
        codexFixture.setProviders([claudeInfo,codexInfo])
        await codexStore.restartProviderService()
        expect(restartCommands() == restartsBefore + 1, "Restart sends exactly one command to the Mac")
        for _ in 0..<100 {
            if codexStore.providerInfo?.readiness == "ready" { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        expect(codexStore.providerInfo?.readiness == "ready" && !codexStore.canRestartProviderService,
               "After a restart the phone asks again and stops offering it")
        await codexStore.restartProviderService()
        expect(restartCommands() == restartsBefore + 1, "A service that answers is never sent a restart")

        let queueFixture = HTTPFixture(name:"fixture-codex-queue"); try await queueFixture.start(); defer { queueFixture.stop() }
        var queueProvider = codexInfo; queueProvider.capabilities.append("sendPrompt")
        queueFixture.setProviders([claudeInfo,queueProvider]); queueFixture.setSendAcceptance("queued"); queueFixture.setReceiptState("queued")
        try credentials.save(queueFixture.token,for:queueFixture.name)
        let queuePersistence = ControllerPersistence(directory:temporary.appendingPathComponent("codex-queue"))
        var queueSettings = LocalControllerSettings()
        queueSettings.hosts = [queueFixture.host]; queueSettings.selectedHostID = queueFixture.name; queueSettings.selectedProvider = .codex
        queueSettings.selectedChats["\(queueFixture.hostID).claude"] = .init(id:"chat-\(queueFixture.name)",title:"Separate Claude chat",state:"Idle")
        try queuePersistence.save(queueSettings)
        let queueSpeech = FixtureDictation()
        let queueStore = ControllerStore(client:client,credentials:credentials,persistence:queuePersistence,speech:queueSpeech)
        await queueStore.refresh(); await queueStore.openSlot(0)
        await queueStore.startDictation(); queueSpeech.emit("One reviewed queued prompt."); await queueStore.stopDictation()
        expect(queueStore.canSend && queueStore.canDictate && queueFixture.sendCount == 0 &&
               queueStore.dictationControl.summary?.contains("queue") == true,
               "Codex capture prepares a reviewed draft, exposes queue semantics, and waits for explicit Send")
        let queuedAction = await queueStore.runAction("sendPrompt")
        let sentQueueCommand = queueFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }.last { $0.action == "sendPrompt" }
        expect(queuedAction && sentQueueCommand?.provider == "codex" && sentQueueCommand?.hostID == queueFixture.hostID &&
               sentQueueCommand?.chatID == queueFixture.codexChatID && sentQueueCommand?.text == "One reviewed queued prompt.",
               "Explicit queue Send posts the reviewed text once to the exact selected Codex UUID and Mac")
        expect(queueStore.lastReceipt?.isQueued == true && queueStore.lastReceipt?.isConfirmed == false &&
               queueStore.draft.isEmpty && !queueStore.hasUnresolvedSend && !queueStore.canSend && queueFixture.sendCount == 1,
               "Accepted queue custody clears only the submitted draft and is never labeled delivered")
        await queueStore.sendDraft()
        expect(queueFixture.sendCount == 1, "A repeated tap after queue acceptance cannot resend the cleared prompt")
        let queuedRestart = ControllerStore(client:client,credentials:credentials,persistence:queuePersistence,speech:FixtureDictation())
        expect(queuedRestart.draft.isEmpty && !queuedRestart.hasUnresolvedSend, "Queue acceptance remains resolved after app restart")

        queueStore.draft = "Submitted before editing"
        queueFixture.hold("/v1/commands/sendPrompt")
        let queueWhileEditing = Task { await queueStore.sendDraft() }
        for _ in 0..<100 { if queueFixture.heldCount("/v1/commands/sendPrompt") == 1 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        queueStore.draft = "Newer draft for my next turn"
        queueFixture.release("/v1/commands/sendPrompt"); await queueWhileEditing.value
        expect(queueStore.draft == "Newer draft for my next turn" && queueStore.canSend && !queueStore.hasUnresolvedSend && queueFixture.sendCount == 2,
               "A delayed queued receipt preserves newer draft edits and does not send them automatically")

        queueFixture.dropSendResponse(true); queueStore.draft = "Response lost after queueing"
        await queueStore.sendDraft()
        let recoveredQueueID = queueStore.lastReceipt?.id ?? ""
        expect(queueStore.lastReceipt?.isQueued == true && queueStore.lastError == nil && queueStore.draft.isEmpty &&
               !queueStore.hasUnresolvedSend && queueFixture.sendCount == 3 &&
               queueFixture.received.contains(where:{$0.0.hasPrefix("GET /v1/commands/\(recoveredQueueID) ")}),
               "Lost POST response recovers the original queued receipt by GET without a duplicate enqueue")

        queueFixture.setReceiptMissing(true); queueStore.draft = "Uncertain queue operation"
        await queueStore.sendDraft(); await queueStore.sendDraft()
        expect(queueStore.hasUnresolvedSend && !queueStore.canSend && queueStore.draft == "Uncertain queue operation" && queueFixture.sendCount == 4,
               "Unknown queue acceptance keeps the original draft and blocks another POST")
        queueFixture.setReceiptMissing(false); queueFixture.setReceiptWrongID(true)
        await queueStore.recoverPendingSend()
        expect(queueStore.hasUnresolvedSend && queueStore.draft == "Uncertain queue operation", "A different queue receipt cannot resolve the original request")
        queueFixture.setReceiptWrongID(false); queueFixture.hold("/v1/commands/receipt")
        let lateQueueRecovery = Task { await queueStore.recoverPendingSend() }
        for _ in 0..<100 { if queueFixture.heldCount("/v1/commands/receipt") == 1 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        queueStore.lastError = "Keep this newer controller error"
        queueFixture.release("/v1/commands/receipt"); await lateQueueRecovery.value
        expect(queueStore.lastReceipt?.isQueued == true && !queueStore.hasUnresolvedSend && queueStore.draft.isEmpty &&
               queueStore.lastError == "Keep this newer controller error" && queueFixture.sendCount == 4,
               "Delayed queue recovery resolves custody without erasing an unrelated newer error or retrying")

        queueFixture.dropSendResponse(false); queueFixture.hold("/v1/commands/sendPrompt")
        queueStore.draft = "Queue before switching provider"
        let crossProviderQueue = Task { await queueStore.sendDraft() }
        for _ in 0..<100 { if queueFixture.heldCount("/v1/commands/sendPrompt") == 1 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        queueStore.selectProvider(.claude); queueStore.draft = "Claude work must remain here"
        queueFixture.release("/v1/commands/sendPrompt"); await crossProviderQueue.value
        let queueRoute = DraftRoute(hostID:queueFixture.hostID,provider:"codex",chatID:queueFixture.codexChatID)
        expect(queueStore.selectedProvider == .claude && queueStore.draft == "Claude work must remain here" && queueStore.lastReceipt == nil &&
               queuePersistence.load().ledger.pendingSends[queueRoute.storageKey] == nil && queuePersistence.load().ledger.text(for:queueRoute).isEmpty,
               "Late queued acceptance reconciles its original Codex draft without modifying the newer Claude route")

        let actionsFixture = HTTPFixture(name:"fixture-actions"); try await actionsFixture.start(); defer { actionsFixture.stop() }
        let newAction = RemoteAction(id:"newChat",title:"New chat",group:"Navigate",detail:"Open a new empty chat.",requiresChat:false,changesChat:true)
        let priorAction = RemoteAction(id:"previousChat",title:"Previous native chat",group:"Navigate",detail:"Use the provider navigation.",requiresChat:false,changesChat:true)
        let focusAction = RemoteAction(id:"focusPrompt",title:"Focus prompt",group:"Compose",detail:"Focus the selected prompt.",requiresChat:true,changesChat:false)
        let attachAction = RemoteAction(id:"addAttachment",title:"Add attachment",group:"Compose",detail:"Choose a file.",requiresChat:true,changesChat:false,opensNavigation:true)
        let searchAction = RemoteAction(id:"searchChats",title:"Search chats",group:"Navigate",detail:"Find a session.",requiresChat:false,changesChat:false,opensNavigation:true)
        var actionInfo = claudeInfo
        actionInfo.capabilities += ["newChat","previousChat","focusPrompt","addAttachment","searchChats","menuNavigation"]
        actionInfo.actions = [newAction,priorAction,focusAction,attachAction,searchAction]
        actionsFixture.setProviders([actionInfo,codexInfo]); try credentials.save(actionsFixture.token,for:actionsFixture.name)
        let originalChat = ChatRecord(id:"chat-\(actionsFixture.name)",title:"Original chat",state:"Idle")
        let otherChat = ChatRecord(id:"second-action-chat",title:"Second chat",state:"Idle")
        var actionSettings = LocalControllerSettings()
        actionSettings.hosts = [actionsFixture.host]; actionSettings.selectedHostID = actionsFixture.name
        actionSettings.selectedChats["\(actionsFixture.hostID).claude"] = originalChat
        actionSettings.selectedChats["\(actionsFixture.hostID).codex"] = .init(id:actionsFixture.codexChatID,title:"Codex fixture",state:"Idle")
        let actionPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("actions"))
        try actionPersistence.save(actionSettings)
        let actionStore = ControllerStore(client:client,credentials:credentials,persistence:actionPersistence)
        await actionStore.refresh()
        let originalSlots = actionStore.profile.slots
        let quickSaved = await actionStore.saveQuickAction(0,actionID:"newChat")
        expect(quickSaved && actionStore.profile.quickActionIDs[0] == "newChat" && actionStore.profile.slots == originalSlots,
               "Quick-key mapping uses profile revisions while preserving all six chat slots")
        _ = await actionStore.saveSlot(.init(index:2,kind:"action",title:newAction.title,targetID:newAction.id))
        expect(actionStore.profile.quickActionIDs[0] == "newChat" && actionStore.profile.slots[2].targetID == "newChat",
               "Saving a slot preserves the independently editable quick-key row")
        actionStore.draft = "Original chat draft"
        await actionStore.runAction("focusPrompt")
        let focusPosted = actionsFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }.last
        expect(focusPosted?.action == "focusPrompt" && focusPosted?.chatID == originalChat.id && focusPosted?.provider == "claude",
               "Advertised context action targets the selected provider and exact chat")
        await actionStore.openSlot(2)
        expect(actionStore.selectedChat == nil && !actionStore.canSend && !actionStore.canRunAction("focusPrompt"),
               "New-chat action without a verified resulting chat clears the old Send target")
        await actionStore.runAction("previousControllerChat")
        expect(actionStore.selectedChat?.id == originalChat.id && actionStore.draft == "Original chat draft",
               "Previous controller chat restores the exact visited route and its draft")
        await actionStore.selectChat(otherChat); actionStore.draft = "Second chat draft"
        await actionStore.runAction("previousControllerChat")
        expect(actionStore.selectedChat?.id == originalChat.id && actionStore.draft == "Original chat draft",
               "Controller history opens the previous chat without transferring the current draft")
        await actionStore.runAction("nextControllerChat")
        expect(actionStore.selectedChat?.id == otherChat.id && actionStore.draft == "Second chat draft",
               "Forward controller history restores the second chat's own draft")
        let historyRestore = ControllerStore(client:client,credentials:credentials,persistence:actionPersistence)
        await historyRestore.refresh()
        expect(historyRestore.canRunAction("previousControllerChat") && historyRestore.profile.quickActionIDs[0] == "newChat",
               "Visited-chat history and quick-key mappings survive reopening the app")
        let created = ChatRecord(id:"verified-created-chat",title:"Verified new chat",state:"Idle")
        actionsFixture.setActionResult("newChat",chat:created)
        await actionStore.runAction("newChat")
        expect(actionStore.selectedChat == created && actionStore.draft.isEmpty,
               "Verified activeChat receipt becomes the new target with its own draft")
        actionStore.draft = "Keep this new chat draft"
        actionsFixture.setActionResult("previousChat",status:"uncertain")
        await actionStore.runAction("previousChat")
        expect(actionStore.selectedChat == nil && !actionStore.canSend,
               "Uncertain native navigation cannot leave the previous chat eligible for Send")
        await actionStore.runAction("previousControllerChat")
        expect(actionStore.selectedChat?.id == created.id && actionStore.draft == "Keep this new chat draft",
               "Uncertain navigation retains the original target's draft for recovery")
        actionsFixture.dropAction("newChat",value:true); await actionStore.runAction("newChat"); actionsFixture.dropAction("newChat",value:false)
        expect(actionStore.selectedChat == nil && actionStore.lastReceipt?.status == "uncertain",
               "Lost navigation response also clears the old target without retrying the action")
        await actionStore.runAction("previousControllerChat")

        actionsFixture.setNavigation(true)
        await actionStore.runAction("addAttachment")
        expect(actionStore.requestedPanel == "navigate" && actionStore.navigation.active,
               "Opening an advertised menu action fetches a fresh navigation lease")
        let firstLease = actionStore.navigation.session
        await actionStore.navigate("menuNext")
        let navPosted = actionsFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }.last
        expect(navPosted?.navigationSession == firstLease && navPosted?.chatID == created.id && actionsFixture.navigationCount == 1,
               "Navigation input carries its exact session, chat, and generation")
        // Previous and Next pressed while a step is in flight wait their turn. Select never waits.
        actionsFixture.hold("/v1/commands/menuNext")
        let heldStep = Task { await actionStore.navigate("menuNext") }
        for _ in 0..<100 {
            if actionsFixture.heldCount("/v1/commands/menuNext") == 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let postedWhileHeld = actionsFixture.received.count
        await actionStore.navigate("menuPrevious"); await actionStore.navigate("menuSelect"); await actionStore.navigate("menuPrevious")
        expect(actionStore.isBusy && actionsFixture.received.count == postedWhileHeld, "Menu presses during a step in flight send nothing yet")
        actionsFixture.release("/v1/commands/menuNext")
        await heldStep.value
        let menuSteps = actionsFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }.map(\.action).filter { $0.hasPrefix("menu") }
        expect(Array(menuSteps.suffix(3)) == ["menuNext","menuPrevious","menuPrevious"] && !actionStore.isBusy && actionStore.navigation.active,
               "Queued Previous and Next run in order after the step in flight, and a Select pressed meanwhile is never sent")
        actionsFixture.setActionResult("menuSelect",chat:created)
        await actionStore.navigate("menuSelect")
        expect(actionStore.selectedChat?.id == created.id && actionStore.draft == "Keep this new chat draft",
               "Verified same-chat file selection keeps the draft and target intact")
        actionsFixture.setActionResult("menuSelect")
        await actionStore.navigate("menuSelect")
        expect(actionStore.selectedChat?.id == created.id && actionStore.draft == "Keep this new chat draft",
               "A confirmed choice in the chat's own menu keeps that chat, even when the Mac names none")
        // A search result may be any chat, so the same outcome there clears the target.
        actionsFixture.setNavigation(true)
        await actionStore.runAction("searchChats")
        await actionStore.navigate("menuSelect")
        expect(actionStore.selectedChat == nil && !actionStore.canSend,
               "Menu Select after a search, without a verified chat, clears a possibly changed target")
        await actionStore.runAction("previousControllerChat"); await actionStore.refreshNavigation()
        let acceptedBefore = actionsFixture.navigationCount
        actionsFixture.setNavigation(true,rotate:true)
        await actionStore.navigate("menuSelect")
        expect(actionsFixture.navigationCount == acceptedBefore && actionStore.selectedChat == nil,
               "Rejected stale lease is never retried and cannot retain an unsafe Send target")
        actionsFixture.setNavigation(false); await actionStore.refreshNavigation()
        let requestsBeforeInactive = actionsFixture.received.count
        await actionStore.navigate("menuNext")
        expect(actionsFixture.received.count == requestsBeforeInactive, "Inactive navigation emits no input")
        await actionStore.runAction("previousControllerChat")
        actionsFixture.setNavigation(true); await actionStore.refreshNavigation(); await actionStore.navigate("menuHome")
        expect(actionStore.selectedChat == nil && !actionStore.navigation.active,
               "Closing menus returns home without retaining a hidden Send target")
        actionsFixture.setNavigation(true); actionsFixture.hold("/v1/navigation")
        let lateNavigation = Task { await actionStore.refreshNavigation() }
        for _ in 0..<100 {
            if actionsFixture.heldCount("/v1/navigation") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        actionStore.selectProvider(.codex); actionStore.draft = "Codex route draft"
        actionsFixture.release("/v1/navigation"); await lateNavigation.value
        expect(!actionStore.navigation.active && actionStore.draft == "Codex route draft" && actionStore.selectedProvider == .codex,
               "A delayed menu lease cannot activate controls for a different provider")
        expect(actionStore.profile.quickActionIDs == ["newChat","previousControllerChat","keyboardShortcuts","artifacts"],
               "Quick keys remain separate per provider and Codex receives useful defaults")
        actionStore.selectProvider(.claude)
        for _ in 0..<100 {
            if actionStore.canRunAction("newChat") { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        actionsFixture.hold("/v1/commands/newChat")
        let lateNewChat = Task { await actionStore.runAction("newChat") }
        for _ in 0..<100 {
            if actionsFixture.heldCount("/v1/commands/newChat") == 1 { break }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        actionStore.selectProvider(.codex); actionStore.draft = "Codex draft after a different action"
        actionsFixture.release("/v1/commands/newChat"); _ = await lateNewChat.value
        expect(actionStore.selectedProvider == .codex && actionStore.selectedChat?.id == actionsFixture.codexChatID &&
               actionStore.draft == "Codex draft after a different action",
               "Late chat-changing result cannot select or clear a newer provider's route")
        let actionCommands = actionsFixture.received.compactMap { try? JSONDecoder().decode(RemoteCommand.self,from:$0.2) }
        expect(!actionCommands.contains(where:{$0.action == "sendPrompt" || $0.action == "previousControllerChat" || $0.action == "nextControllerChat"}),
               "Action browsing, history, and navigation never auto-send or post local-only action IDs")
        let demoStore = ControllerStore(demo:true)
        expect(demoStore.availableActions.contains(where:{$0.id == "modelAndEffort"}) && demoStore.isDemo,
               "Demo clearly exposes the expanded action catalog for visual review")
        await demoStore.refreshNavigation(); await demoStore.navigate("menuHome")
        expect(!demoStore.navigation.active && demoStore.selectedChat == nil, "Demo menu preview closes without remote input")
        demoStore.selectProvider(.codex)
        expect(demoStore.navigationOnly && demoStore.canDictate && !demoStore.canSend && demoStore.availableActions.contains(where:{$0.id == "newChat"}),
               "Demo Codex previews local draft capture and navigation without inventing remote Send support")
        let modelAction = demoStore.availableActions.first { $0.id == "modelAndEffort" }
        expect(modelAction?.title == "Change model" && modelAction?.requiresChat == false &&
               modelAction?.changesChat == false && modelAction?.opensNavigation == true,
               "Codex model shortcut advertises current-view navigation without changing the chat")
        let demoSlots = demoStore.profile.slots
        let mappedModel = await demoStore.saveQuickAction(2, actionID:"modelAndEffort")
        expect(mappedModel && demoStore.profile.quickActionIDs[2] == "modelAndEffort" && demoStore.profile.slots == demoSlots,
               "Codex model shortcut maps to a quick key while preserving all chat assignments")
        let mappedModelSlot = await demoStore.saveSlot(.init(index:5,kind:"action",title:"Change model",targetID:"modelAndEffort"))
        expect(mappedModelSlot && demoStore.profile.slots[5].targetID == "modelAndEffort" &&
               demoStore.profile.quickActionIDs[2] == "modelAndEffort",
               "Codex model shortcut also maps to an agent slot without replacing the quick key")
        demoStore.selectProvider(.claude)
        expect(demoStore.action("modelAndEffort")?.title == "Model & effort" &&
               demoStore.profile.quickActionIDs[2] == "nativeVoice",
               "Claude retains its model control and independently mapped quick keys")

        // Independent holds append to one draft; release/pause is not a new chat
        // and a late callback from an earlier hold cannot replace the new words.
        let repeatFixture = HTTPFixture(name:"fixture-repeat-holds")
        try await repeatFixture.start(); defer { repeatFixture.stop() }
        try credentials.save(repeatFixture.token, for:repeatFixture.name)
        var repeatSettings = LocalControllerSettings()
        repeatSettings.hosts = [repeatFixture.host]; repeatSettings.selectedHostID = repeatFixture.name
        repeatSettings.selectedProvider = .claude
        let repeatChat = ChatRecord(id:"chat-\(repeatFixture.name)",title:"Repeat hold fixture",state:"Idle")
        repeatSettings.selectedChats["\(repeatFixture.hostID).claude"] = repeatChat
        let repeatPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("repeat-holds"))
        try repeatPersistence.save(repeatSettings)
        let repeatSpeech = FixtureDictation()
        let repeatStore = ControllerStore(client:client,credentials:credentials,persistence:repeatPersistence,speech:repeatSpeech)
        await repeatStore.refresh()
        var expectedPhrases: [String] = []
        var retiredTranscript: ((String) -> Void)?
        for index in 1...4 {
            expect(repeatStore.canDictate && !repeatStore.isRecording && !repeatStore.isFinalizing,
                   "Hold \(index) is ready after the previous release")
            await repeatStore.startDictation()
            expect(repeatStore.isRecording && repeatSpeech.recordings == index,
                   "Hold \(index) starts a fresh capture")
            retiredTranscript?("Stale previous hold")
            expect(repeatStore.draft == expectedPhrases.joined(separator:"\n"),
                   "Old hold cannot overwrite the current draft")
            repeatSpeech.emit("Phrase \(index)")
            repeatSpeech.finalText = "Phrase \(index)."
            retiredTranscript = repeatSpeech.onText
            await repeatStore.stopDictation()
            expectedPhrases.append("Phrase \(index).")
            expect(repeatStore.draft == expectedPhrases.joined(separator:"\n") && repeatStore.canSend && repeatStore.sendReady,
                   "Release \(index) preserves every preceding phrase for explicit Send")
        }
        let repeatRestored = ControllerStore(client:client,credentials:credentials,persistence:repeatPersistence,speech:FixtureDictation())
        expect(repeatRestored.draft == expectedPhrases.joined(separator:"\n"),
               "Repeated holds persist the complete draft across app restart")
        expect(!repeatFixture.received.contains(where:{$0.0.hasPrefix("POST /v1/commands")}),
               "Repeated hold/release never sends a remote prompt")

        // The real accumulator and store must preserve words for both providers,
        // including nonempty shortened/reset partials in the same held recording.
        repeatFixture.setProviders([
            .init(id:"claude",name:"Claude",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","artifacts"],reason:nil),
            .init(id:"codex",name:"Codex",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","artifacts"],reason:nil)
        ])
        for provider in [ProviderID.claude, .codex] {
            var lossSettings = repeatSettings
            lossSettings.selectedProvider = provider
            let chatID = provider == .codex ? repeatFixture.codexChatID : repeatChat.id
            lossSettings.selectedChats["\(repeatFixture.hostID).\(provider.rawValue)"] = .init(id:chatID,title:"Text retention fixture",state:"Idle")
            let lossPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("loss-\(provider.rawValue)"))
            try lossPersistence.save(lossSettings)
            let lossSpeech = FixtureDictation()
            let lossStore = ControllerStore(client:client,credentials:credentials,persistence:lossPersistence,speech:lossSpeech)
            await lossStore.refresh()
            lossStore.draft = "Already saved."
            await lossStore.startDictation()
            expect(lossStore.isRecording, "\(provider.rawValue) starts real store capture for partial-reset regression")
            var accumulator = DictationTranscript()
            let segment = UUID(); accumulator.beginSegment(segment)
            let firstSentence = "Please keep the beginning and the ending of my message."
            let secondSentence = "Add this detail after a pause."
            for incoming in [firstSentence, "Please keep", "my message.", secondSentence] {
                if let merged = accumulator.receive(incoming,segment:segment,firstTimestamp:0,lastTimestamp:0) { lossSpeech.emit(merged) }
                expect(lossStore.draft.contains(firstSentence), "\(provider.rawValue) keeps the earlier sentence through a partial/reset result")
            }
            lossSpeech.finalText = accumulator.text
            await lossStore.stopDictation()
            let expected = "Already saved.\n" + firstSentence + " " + secondSentence
            expect(lossStore.draft == expected && lossStore.canSend && lossStore.sendReady,
                   "\(provider.rawValue) release retains both full sentences for review")
            let restored = ControllerStore(client:client,credentials:credentials,persistence:lossPersistence,speech:FixtureDictation())
            expect(restored.draft == expected, "\(provider.rawValue) complete recognized draft survives restart")
        }
        expect(!repeatFixture.received.contains(where:{$0.0.hasPrefix("POST /v1/commands")}),
               "Text-retention regressions never send an agent message")

        // Regression: .task + scenePhase both reported active while the third Mac
        // was still answering. Polling cancellation must not cancel provisioning.
        let third = HTTPFixture(name:"fixture-c"); try await third.start(); defer { third.stop() }
        third.delayStatus(0.45)
        let setupDirectory = temporary.appendingPathComponent("setup", isDirectory:true)
        try FileManager.default.createDirectory(at: setupDirectory, withIntermediateDirectories:true)
        let setupURL = setupDirectory.appendingPathComponent("GenesisPairing.json")
        let payloads = [first,second,third].map { PairingPayload(v:1,name:$0.name,hostID:$0.hostID,baseURL:$0.baseURL,token:$0.token) }
        try JSONEncoder().encode(payloads).write(to:setupURL)
        let freshProvisioningStore = ControllerStore(client:client, credentials:FixtureCredentials(),
            persistence:ControllerPersistence(directory:temporary.appendingPathComponent("fresh-provisioning")),
            provisioningDirectory:setupDirectory)
        await freshProvisioningStore.importProvisioningIfPresent()
        expect(freshProvisioningStore.isPaired && freshProvisioningStore.selectedHost?.hostID == first.hostID &&
               freshProvisioningStore.hosts.count == 3 && !FileManager.default.fileExists(atPath:setupURL.path),
               "First private provisioning selects the first verified Mac and consumes the provisioning file")
        try JSONEncoder().encode(payloads).write(to:setupURL)
        var setupSettings = LocalControllerSettings()
        setupSettings.hosts = [first,second,third].map { .init(id:$0.name,name:$0.name,baseURL:$0.baseURL,hostID:nil) }
        setupSettings.selectedHostID = second.name
        let setupPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("setup-state"))
        try setupPersistence.save(setupSettings)
        let setupVault = FixtureCredentials()
        let setupStore = ControllerStore(client:client,credentials:setupVault,persistence:setupPersistence,provisioningDirectory:setupDirectory)
        let priorThirdStatusReads = third.received.filter { $0.0.hasPrefix("GET /v1/status ") }.count
        setupStore.setForeground(true)
        for _ in 0..<50 {
            if third.received.filter({ $0.0.hasPrefix("GET /v1/status ") }).count > priorThirdStatusReads { break }
            try? await Task.sleep(nanoseconds:20_000_000)
        }
        expect(!FileManager.default.fileExists(atPath:setupURL.path), "Plaintext provisioning removed before delayed third verification")
        setupStore.setForeground(true)
        setupStore.setForeground(true)
        setupStore.setForeground(false)
        setupStore.setForeground(true)
        for _ in 0..<80 {
            if setupStore.hosts.allSatisfy({$0.hostID != nil}) { break }
            try? await Task.sleep(nanoseconds:20_000_000)
        }
        expect(setupStore.hosts.count == 3 && setupStore.hosts.allSatisfy({$0.hostID != nil}), "All three hosts survive duplicate active and background callbacks")
        expect(setupStore.selectedHostID == second.name, "Provisioning never changes the selected Mac")
        expect([first,second,third].allSatisfy({setupVault.token(for:$0.name) == $0.token}), "Only verified credentials reach the vault")
        let savedState = try Data(contentsOf:temporary.appendingPathComponent("setup-state/controller.json"))
        expect(!String(decoding:savedState,as:UTF8.self).contains(first.token), "Provisioning tokens never enter state JSON")
        setupStore.setForeground(false)

        // A failed candidate survives in memory, not a second plaintext file.
        third.delayStatus(0); third.setStatusUnavailable(true)
        try JSONEncoder().encode([payloads[2]]).write(to:setupURL)
        let retryPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("retry-state"))
        try retryPersistence.save(setupSettings)
        let retryStore = ControllerStore(client:client,credentials:FixtureCredentials(),persistence:retryPersistence,provisioningDirectory:setupDirectory)
        retryStore.setForeground(true)
        for _ in 0..<50 {
            if retryStore.lastError != nil { break }
            try? await Task.sleep(nanoseconds:20_000_000)
        }
        expect(retryStore.hosts.first(where:{$0.id == third.name})?.hostID == nil, "Unavailable host is not marked paired")
        expect(!FileManager.default.fileExists(atPath:setupURL.path), "Failed import does not recreate plaintext credentials")
        third.setStatusUnavailable(false)
        retryStore.setForeground(false); retryStore.setForeground(true)
        for _ in 0..<50 {
            if retryStore.hosts.first(where:{$0.id == third.name})?.hostID != nil { break }
            try? await Task.sleep(nanoseconds:20_000_000)
        }
        expect(retryStore.hosts.first(where:{$0.id == third.name})?.hostID == third.hostID, "Failed verification retries from memory on next foreground")
        retryStore.setForeground(false)
        // Native G2 follow reuses the same Mac credentials and command receipt
        // path. Only display writes use this in-memory fixture; chat/send still
        // traverse the real local HTTP fixture above.
        let followMac = HTTPFixture(name:"follow-mac"); try await followMac.start(); defer { followMac.stop() }
        let followVault = FixtureCredentials(); try followVault.save(followMac.token, for:followMac.name)
        var followSettings = LocalControllerSettings()
        followSettings.hosts = [followMac.host, second.host]; followSettings.selectedHostID = followMac.name
        followSettings.selectedProvider = .claude
        let followChat = ChatRecord(id:"chat-\(followMac.name)",title:"Follow fixture chat",state:"Idle")
        followSettings.selectedChats["\(followMac.hostID).claude"] = followChat
        let followPersistence = ControllerPersistence(directory:temporary.appendingPathComponent("follow-state"))
        try followPersistence.save(followSettings)
        let followDisplay = GlassesFollowFixture()
        let followSpeech = FixtureDictation()
        let followStore = ControllerStore(client:client,credentials:followVault,persistence:followPersistence,speech:followSpeech,glassesTransport:followDisplay,glassesPreferences:nil)
        followStore.setForeground(true)
        for _ in 0..<100 { if followStore.status != nil { break }; try? await Task.sleep(nanoseconds:20_000_000) }
        followStore.enableGlassesFollow()
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(followStore.glasses.enabled && followDisplay.current(followMac.host).state?.chatID == nil,
               "Follow does not publish a merely restored chat before open confirmation")
        followMac.hold("/v1/commands/openChat")
        let followOpening = Task { await followStore.selectChat(followChat) }
        for _ in 0..<100 { if followMac.heldCount("/v1/commands/openChat") > 0 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(followDisplay.current(followMac.host).state?.chatID == nil, "In-flight chat open cannot prematurely redirect G2")
        followMac.release("/v1/commands/openChat"); await followOpening.value
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(followDisplay.current(followMac.host).state?.chatID == followChat.id, "Confirmed ordinary open receipt publishes matching G2 target")
        await followStore.startDictation(); followSpeech.emit("First spoken sentence.")
        await followStore.stopDictation()
        await followStore.startDictation(); followSpeech.emit("Second spoken sentence.")
        await followStore.stopDictation()
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        let followDraft = "First spoken sentence.\nSecond spoken sentence."
        expect(followStore.draft == followDraft && followDisplay.current(followMac.host).state?.draft == followDraft,
               "Repeated hold/release retains the complete native draft and shares its review snapshot")
        expect(followMac.sendCount == 0, "G2 draft review never sends a message")
        await followStore.sendDraft()
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(followMac.sendCount == 1 && followStore.draft.isEmpty && !followStore.hasUnresolvedSend &&
               followDisplay.current(followMac.host).state?.sendState == .confirmed && followDisplay.current(followMac.host).state?.view == .reply,
               "Dedicated Send path retains native receipt/ledger behavior and only observes delivery on G2")
        followStore.draft = "A new unsent draft"
        try? await Task.sleep(nanoseconds:300_000_000)
        await followStore.glasses.waitForWrites()
        expect(followDisplay.current(followMac.host).state?.sendState == GlassesSendState.none && followMac.sendCount == 1,
               "Editing after a confirmed send clears display receipt without sending again")
        followStore.selectProvider(.codex)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(!followStore.glasses.enabled && !followDisplay.current(followMac.host).active,
               "Provider change releases Follow and its private draft")
        followStore.selectProvider(.claude)
        followStore.enableGlassesFollow()
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        followStore.setForeground(false)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(!followDisplay.current(followMac.host).active && followStore.draft == "A new unsent draft",
               "Background releases G2 draft while preserving the native draft ledger")
        followStore.setForeground(true)
        expect(!followStore.glasses.enabled, "Foreground return does not silently reclaim or steal Follow")
        for _ in 0..<100 { if followStore.providerInfo?.supports("openChat") == true { break }; try? await Task.sleep(nanoseconds:20_000_000) }
        await followStore.selectChat(followChat)
        followStore.enableGlassesFollow()
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(followStore.glasses.canSetKeepReading, "Refreshed and confirmed chat enables reading preference")
        followStore.glasses.setKeepReading(true)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        await followStore.startDictation(); followSpeech.emit("Kept while locking.")
        let lockedDraft = followStore.draft
        followStore.setForeground(false); followStore.setForeground(false)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(!followStore.isRecording && followStore.draft == lockedDraft && followDisplay.current(followMac.host).readingOnly == true && followDisplay.current(followMac.host).state?.draft == "",
               "Armed background stops microphone and keeps the local draft while Mac displays only conversation")
        followStore.setForeground(true); followStore.setForeground(true)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(followStore.glasses.controlsAvailable && followStore.draft == lockedDraft && followDisplay.current(followMac.host).state?.draft == lockedDraft && followMac.sendCount == 1,
               "Foreground resumes exact display lease and restores saved draft without restarting microphone or sending")
        followStore.setForeground(false)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        followStore.selectHost(second.name)
        for _ in 0..<4 { await followStore.glasses.waitForWrites(); await Task.yield() }
        expect(!followStore.glasses.enabled && !followDisplay.current(followMac.host).active,
               "Host change releases old display owner without publishing to another Mac")
        followStore.setForeground(false)
        let normalWithPreviewFlag = ControllerStore(client:client,credentials:followVault,persistence:followPersistence,speech:FixtureDictation(),demoFollow:true)
        expect(!normalWithPreviewFlag.glasses.enabled && !normalWithPreviewFlag.isDemo, "--demo-follow alone cannot activate a fixture in the real app")
        try await duplicateSlotRegression()
        try await chatReadinessRegression()
        try await geminiViewOnlyRegression()
        print("Remote HTTP + ControllerStore: \(count) integration checks passed")
    }

    @MainActor static func chatReadinessRegression() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("genesis-chat-readiness-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let mac = HTTPFixture(name:"readiness-mac"); try await mac.start(); defer { mac.stop() }
        let vault = FixtureCredentials(); try vault.save(mac.token, for:mac.name)
        let persistence = ControllerPersistence(directory:temporary)
        let speech = FixtureDictation()
        let chat = ChatRecord(id:"chat-\(mac.name)",title:"Saved Claude chat",state:"Idle")
        var settings = LocalControllerSettings()
        settings.hosts = [mac.host]; settings.selectedHostID = mac.name; settings.selectedProvider = .claude
        settings.selectedChats["\(mac.hostID).claude"] = chat
        try persistence.save(settings)
        let store = ControllerStore(client:RemoteClient(),credentials:vault,persistence:persistence,speech:speech)
        await store.refresh(); store.draft = "Keep this draft while the app is unavailable."
        let originalSelection = store.selectedChat
        let cases: [(String, Bool, [String], String)] = [
            ("closed", true, ["openChat"], "Open Claude on readiness-mac, then refresh."),
            ("locked", true, ["openChat"], "Unlock readiness-mac to open its chats."),
            ("needsAccessibility", true, ["openChat"], "Allow Accessibility for Agent Micro Controller on readiness-mac."),
            ("missing", false, [], "Install Claude on readiness-mac, then refresh."),
            ("loading", true, ["openChat"], "Claude is not ready on readiness-mac. Open it, then refresh."),
            ("ready", true, [], "Chat switching is not available for Claude on this Mac yet.")
        ]
        for (readiness, installed, capabilities, expected) in cases {
            mac.setProviders([.init(id:"claude",name:"Claude",installed:installed,readiness:readiness,capabilities:capabilities,reason:nil)])
            await store.refresh(); await store.selectChat(chat)
            expect(store.lastError == expected && store.chatAvailabilityMessage == expected,
                   "\(readiness) blocked chat tap matches its actionable inline readiness message")
            expect(store.selectedChat == originalSelection && store.draft == "Keep this draft while the app is unavailable.",
                   "\(readiness) blocked chat tap preserves the exact selection and draft")
        }
        mac.setProviders([]); await store.refresh(); await store.selectChat(chat)
        expect(store.lastError == "Open Claude on readiness-mac, then refresh to check its controls.",
               "An absent provider suggests checking the app instead of claiming an unsupported feature")

        mac.hold("/v1/status")
        store.selectProvider(.codex)
        expect(store.status == nil && store.connectionMessage == "Connecting…", "Provider switch immediately clears the previous connection label")
        await store.selectChat(.init(id:mac.codexChatID,title:"Codex fixture",state:"Idle"))
        expect(store.lastError == "Connecting to readiness-mac. Wait for the connection, then try again.",
               "A tap while the new provider connects reports waiting, not unsupported chat controls")
        for _ in 0..<100 { if mac.heldCount("/v1/status") > 0 { break }; try? await Task.sleep(nanoseconds:5_000_000) }
        mac.release("/v1/status")
        for _ in 0..<100 { if store.status != nil { break }; try? await Task.sleep(nanoseconds:5_000_000) }
        vault.remove(for:mac.name); store.selectProvider(.claude)
        expect(store.connectionMessage == "Pair this Mac", "Unpaired provider switch immediately shows pairing status")
        await store.selectChat(chat)
        expect(store.lastError == "Pair this Mac to see its available chats.", "Unpaired chat tap asks for pairing")
        expect(!mac.received.contains(where: { $0.0.hasPrefix("POST /v1/commands ") }) && speech.starts == 0,
               "Readiness checks and switching never send commands or start dictation")
    }

    /// Gemini is shown only when the Mac advertises it, can be read and selected, and never sends the Mac a command.
    @MainActor static func geminiViewOnlyRegression() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("genesis-gemini-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let mac = HTTPFixture(name:"gemini-mac"); try await mac.start(); defer { mac.stop() }
        let vault = FixtureCredentials(); try vault.save(mac.token, for:mac.name)
        let claude = ProviderInfo(id:"claude",name:"Claude",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","stop","artifacts"],reason:nil)
        // A Mac that does not advertise Gemini: the choice is not offered, and a saved Gemini selection falls back.
        mac.setProviders([claude])
        var settings = LocalControllerSettings()
        settings.hosts = [mac.host]; settings.selectedHostID = mac.name; settings.selectedProvider = .gemini
        let persistence = ControllerPersistence(directory:temporary)
        try persistence.save(settings)
        let store = ControllerStore(client:RemoteClient(),credentials:vault,persistence:persistence,speech:FixtureDictation())
        expect(store.selectedProvider == .gemini && store.availableProviders.contains(.gemini), "A saved Gemini choice stays on screen until the Mac has answered")
        await store.refresh()
        expect(store.selectedProvider == .claude && store.availableProviders == [.codex, .claude, .muse],
               "A saved Gemini choice meeting a Mac without Gemini falls back, and Gemini is not offered")
        for _ in 0..<100 { if store.status != nil { break }; try? await Task.sleep(nanoseconds:5_000_000) }
        // A Mac that advertises it.
        mac.setProviders([claude, .init(id:"gemini",name:"Gemini",installed:true,readiness:"ready",capabilities:["gemini","chatActivity"],reason:nil)])
        for _ in 0..<100 { await store.refresh(); if store.availableProviders.contains(.gemini) { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.availableProviders == [.codex, .claude, .muse, .gemini], "Gemini is offered when the Mac advertises it")
        store.selectProvider(.gemini)
        for _ in 0..<100 { await store.refresh(); if !store.chats.isEmpty { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        let chat = ChatRecord(id:mac.codexChatID,title:"Fixture chat",state:"Working")
        expect(store.chats.first?.id == chat.id && store.canMapChats && store.lightsAreLive, "Gemini chats are listed and light up")
        store.setThreadVisible(true, owner: UUID())
        await store.selectChat(chat)
        await store.refreshThread(userInitiated: true)
        store.draft = "Never sent."
        let ran = await store.runAction("sendPrompt")
        let stopped = await store.runAction("stop"), made = await store.runAction("newChat"), talked = await store.runAction("dictate")
        await store.sendDraft()
        expect(store.selectedChat?.id == chat.id, "Choosing a Gemini chat selects it")
        expect(store.isViewOnly && !ran && !stopped && !made && !talked && !store.canSend && !store.canDictate && store.availableActions.isEmpty, "A stage-1 Gemini offers nothing to send, stop, create or dictate")
        expect(store.connectionMessage == "Gemini is view-only for now. Sending comes in a later update.", "The status line says Gemini is view-only")
        expect(store.thread == .unavailable("Gemini threads aren’t available yet."), "The thread pane says threads are not available")
        let sent = mac.received.map(\.0)
        expect(!sent.contains { $0.hasPrefix("POST /v1/commands") } && !sent.contains { $0.contains("/v1/thread") } && mac.sendCount == 0,
               "Nothing is sent to a stage-1 Mac for Gemini, and its thread is not requested")

        // A stage-2 Mac: Gemini lists sendPrompt without openChat/stop/newChat/voice. Sending works; unlisted actions stay off.
        let sendable = ProviderInfo(id:"gemini",name:"Gemini",installed:true,readiness:"ready",capabilities:["gemini","chatActivity","sendPrompt"],reason:nil)
        mac.setProviders([claude, sendable])
        for _ in 0..<100 { await store.refresh(); if !store.isViewOnly { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(!store.isViewOnly && store.selectedProvider == .gemini && store.connectionMessage != ProviderID.viewOnlyNotice,
               "View-only follows the Mac: a Gemini that lists sendPrompt is not view-only, and the status line is the normal one")
        await store.selectChat(chat)
        expect(store.selectedChat?.id == chat.id && !mac.received.contains { $0.0.hasPrefix("POST /v1/commands") },
               "Selecting a Gemini chat without openChat selects locally")
        store.draft = "  "
        expect(!store.canSend, "An empty draft cannot be sent")
        store.draft = "Reviewed Gemini prompt."
        expect(store.canSend && store.canDictate, "A draft can be sent and dictated on a stage-2 Mac")
        let stoppedNow = await store.runAction("stop"), madeNow = await store.runAction("newChat"), voiced = await store.runAction("nativeVoice"), shelf = await store.runAction("artifacts")
        expect(!stoppedNow && !madeNow && !voiced && !shelf, "Stop, New chat, Mac voice and Artifacts stay unavailable when not advertised")
        expect(store.actionUnavailableReason("stop") == ProviderID.geminiStopNotice && store.hint(forAction: "stop").message == ProviderID.geminiStopNotice,
               "Stop explains why it is unavailable on an older companion")
        expect(!mac.received.contains { $0.0.hasPrefix("POST /v1/commands") }, "Unavailable Gemini actions send nothing")
        let delivered = await store.runAction("sendPrompt")
        let posts = mac.received.compactMap { $0.0.hasPrefix("POST /v1/commands") ? try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) : nil }
        expect(delivered && posts.count == 1 && mac.sendCount == 1 && posts[0].action == "sendPrompt" && posts[0].provider == "gemini" &&
               posts[0].chatID == mac.codexChatID && posts[0].text == "Reviewed Gemini prompt.",
               "A stage-2 Send is exactly one sendPrompt command for gemini with the chat's UUID")
        expect(store.draft.isEmpty && !store.hasUnresolvedSend, "A confirmed Gemini Send clears the draft and the pending ledger")
        expect(!mac.received.contains { $0.0.contains("/v1/thread") } && store.thread == .unavailable("Gemini threads aren’t available yet."),
               "Gemini's thread is still not requested without readThread")
        // The same double-send protection as every other provider: an unconfirmed Send blocks the next one.
        mac.setUncertain(true); mac.setReceiptMissing(true)
        store.draft = "Second prompt."
        _ = await store.runAction("sendPrompt")
        expect(store.hasUnresolvedSend && mac.sendCount == 2, "An uncertain Gemini Send stays pending")
        store.draft = "Third prompt."
        _ = await store.runAction("sendPrompt")
        expect(mac.sendCount == 2 && !store.canSend, "A pending Gemini Send blocks another until it is resolved")
        let all = mac.received.compactMap { $0.0.hasPrefix("POST /v1/commands") ? try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) : nil }
        expect(!all.contains { $0.action != "sendPrompt" }, "No unlisted command is ever posted for Gemini")
        store.acknowledgeUncertainSend(wasSent: true)
        mac.setUncertain(false); mac.setReceiptMissing(false)

        // Full Gemini companion (0.9.2+): openChat, Voice mode, Stop, New chat and Artifacts all work.
        let newChatAction = RemoteAction(id:"newChat",title:"New chat",group:"Navigate",detail:"Start a new Gemini conversation.",requiresChat:false,changesChat:true)
        let fullGemini = ProviderInfo(id:"gemini",name:"Gemini",installed:true,readiness:"ready",
            capabilities:["gemini","chatActivity","openChat","sendPrompt","readThread","newChat","nativeVoice","stop","artifacts"],reason:nil,actions:[newChatAction])
        mac.setProviders([claude, fullGemini])
        for _ in 0..<100 { await store.refresh(); if store.providerInfo?.supports("nativeVoice") == true { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.canRunAction("nativeVoice") && store.canRunAction("stop") && store.canRunAction("newChat"), "Full Gemini enables Voice mode, Stop and New chat")
        let voiceOK = await store.runAction("nativeVoice")
        let stopOK = await store.runAction("stop")
        let newOK = await store.runAction("newChat")
        expect(voiceOK && stopOK && newOK, "Gemini Voice mode, Stop and New chat execute against a capable Mac")
        let fullPosts = mac.received.compactMap { $0.0.hasPrefix("POST /v1/commands") ? try? JSONDecoder().decode(RemoteCommand.self, from: $0.2) : nil }
        expect(fullPosts.contains { $0.provider == "gemini" && $0.action == "nativeVoice" }, "Voice mode posts nativeVoice for gemini")
        expect(fullPosts.contains { $0.provider == "gemini" && $0.action == "stop" }, "Stop posts stop for gemini")
        expect(fullPosts.contains { $0.provider == "gemini" && $0.action == "newChat" }, "New chat posts newChat for gemini")
        try await geminiThreadRegression()
    }

    /// A Mac whose gemini provider lists readThread: the thread pane reads `/v1/thread` like any other provider.
    @MainActor static func geminiThreadRegression() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("genesis-gemini-thread-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let mac = HTTPFixture(name:"gemini-thread-mac"); try await mac.start(); defer { mac.stop() }
        let vault = FixtureCredentials(); try vault.save(mac.token, for:mac.name)
        let claude = ProviderInfo(id:"claude",name:"Claude",installed:true,readiness:"ready",capabilities:["openChat","sendPrompt","stop","artifacts"],reason:nil)
        let reader = ProviderInfo(id:"gemini",name:"Gemini",installed:true,readiness:"ready",capabilities:["gemini","chatActivity","sendPrompt","readThread"],reason:nil)
        let first = mac.codexChatID, second = mac.secondGeminiChatID
        mac.setSecondGeminiChat(true)
        mac.setThread(first, turns: [("user", "First question"), ("assistant", "First answer")])
        mac.setThread(second, turns: [("user", "Second question")])
        mac.setProviders([claude, reader])
        var settings = LocalControllerSettings()
        settings.hosts = [mac.host]; settings.selectedHostID = mac.name; settings.selectedProvider = .gemini
        let persistence = ControllerPersistence(directory:temporary)
        try persistence.save(settings)
        let store = ControllerStore(client:RemoteClient(),credentials:vault,persistence:persistence,speech:FixtureDictation())
        for _ in 0..<100 { await store.refresh(); if store.chats.count == 2 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.selectedProvider == .gemini && store.chats.count == 2, "The readThread fixture lists two Gemini chats")
        let owner = UUID()
        store.setThreadVisible(true, owner: owner)
        await store.selectChat(store.chats[0])
        await store.refreshThread()
        for _ in 0..<100 { if case .loaded = store.thread { break }; await store.refreshThread(); try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.thread == .loaded([ThreadTurn(role:"user",text:"First question"),ThreadTurn(role:"assistant",text:"First answer")], truncated:false),
               "A Gemini thread shows the turns from /v1/thread")
        var asked = mac.threadRequests()
        expect(!asked.isEmpty && asked.allSatisfy { $0.queryItems?.first(where:{$0.name == "provider"})?.value == "gemini" && $0.queryItems?.first(where:{$0.name == "chatID"})?.value == first },
               "Every Gemini thread request names provider gemini and the selected chat's UUID")
        expect(!mac.received.contains { $0.0.hasPrefix("POST /v1/commands") }, "Selecting a Gemini chat still posts no command")
        // Switching Gemini chats switches the thread, and a slow answer for the old chat is never shown.
        mac.hold("/v1/thread")
        await store.selectChat(store.chats[1])
        for _ in 0..<200 { if mac.heldCount("/v1/thread") > 0 { break }; try? await Task.sleep(nanoseconds:5_000_000) }
        let held = mac.heldCount("/v1/thread")
        expect(held > 0 && store.selectedChat?.id == second, "The new chat's thread request is waiting on the Mac")
        await store.selectChat(store.chats[0])
        mac.release("/v1/thread")
        for _ in 0..<100 { await store.refreshThread(); if case .loaded = store.thread { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.selectedChat?.id == first && store.thread == .loaded([ThreadTurn(role:"user",text:"First question"),ThreadTurn(role:"assistant",text:"First answer")], truncated:false),
               "A late answer for the chat that was left is not shown for the chat now selected")
        await store.selectChat(store.chats[1])
        for _ in 0..<100 { await store.refreshThread(); if store.thread == .loaded([ThreadTurn(role:"user",text:"Second question")], truncated:false) { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        expect(store.thread == .loaded([ThreadTurn(role:"user",text:"Second question")], truncated:false), "Choosing another Gemini chat shows that chat's thread")
        asked = mac.threadRequests()
        expect(asked.contains { $0.queryItems?.first(where:{$0.name == "chatID"})?.value == second }, "The second chat's UUID was requested")
        // An "unavailable" reply shows its message.
        mac.setThread(second, status: "unavailable", message: "Gemini can’t show this chat right now.")
        await store.refreshThread(userInitiated: true)
        expect(store.thread == .unavailable("Gemini can’t show this chat right now."), "An unavailable Gemini thread shows the Mac's message")
        // An older companion that lists readThread but has no /v1/thread route: update prompt, no hammering.
        let missing = ChatRecord(id: UUID().uuidString.lowercased(), title: "Unknown", state: "Saved")
        await store.selectChat(missing)
        await store.refreshThread(userInitiated: true)
        expect(store.thread == .needsUpdate, "A 404 shows the Update the Mac companion notice for Gemini too")
        // The Mac drops readThread: back to the fixed message and no more requests.
        mac.setProviders([claude, .init(id:"gemini",name:"Gemini",installed:true,readiness:"ready",capabilities:["gemini","chatActivity","sendPrompt"],reason:nil)])
        for _ in 0..<100 { await store.refresh(); if store.providerInfo?.supports("readThread") != true { break }; try? await Task.sleep(nanoseconds:10_000_000) }
        let before = mac.threadRequests().count
        await store.selectChat(store.chats[0])
        await store.refreshThread(userInitiated: true)
        expect(store.thread == .unavailable("Gemini threads aren’t available yet.") && mac.threadRequests().count == before,
               "Without readThread the thread is the fixed message and no request is made")
        store.setThreadVisible(false, owner: owner)
    }

    @MainActor static func duplicateSlotRegression() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("genesis-duplicate-slot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        for provider in [ProviderID.codex, .claude] {
            let mac = HTTPFixture(name:"duplicate-\(provider.rawValue)")
            try await mac.start(); defer { mac.stop() }
            let focus = RemoteAction(id:"focusPrompt",title:"Focus prompt",group:"Compose",detail:"Fixture only",requiresChat:true,changesChat:false)
            mac.setProviders([.init(id:provider.rawValue,name:provider.name,installed:true,readiness:"ready",
                                    capabilities:["openChat","sendPrompt","focusPrompt"],actions:[focus])])
            let vault = FixtureCredentials(); try vault.save(mac.token, for:mac.name)
            var settings = LocalControllerSettings()
            settings.hosts = [mac.host]; settings.selectedHostID = mac.name; settings.selectedProvider = provider
            let persistence = ControllerPersistence(directory:temporary.appendingPathComponent(provider.rawValue))
            try persistence.save(settings)
            let display = GlassesFollowFixture()
            let store = ControllerStore(client:RemoteClient(),credentials:vault,persistence:persistence,
                                        speech:FixtureDictation(),glassesTransport:display)
            store.setForeground(true)
            defer { store.setForeground(false) }
            for _ in 0..<100 { if !store.chats.isEmpty { break }; try? await Task.sleep(nanoseconds:10_000_000) }
            let chat = ChatRecord(id: provider == .codex ? mac.codexChatID : "chat-\(mac.name)", title:"Duplicate fixture",state:"Idle")
            let saved = await store.saveSlot(.init(index:4,kind:"chat",title:chat.title,targetID:chat.id))
            expect(saved, "\(provider.rawValue) fixture assigns same chat to first and fifth slots")
            await store.openSlot(0)
            store.enableGlassesFollow()
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedSlotIndex == 0 && display.current(mac.host).state?.slotIndex == 0,
                   "\(provider.rawValue) first slot is initially confirmed on native and G2")

            mac.hold("/v1/commands/openChat")
            let openingFifth = Task { await store.openSlot(4) }
            for _ in 0..<100 { if mac.heldCount("/v1/commands/openChat") > 0 { break }; try? await Task.sleep(nanoseconds:10_000_000) }
            expect(mac.heldCount("/v1/commands/openChat") == 1 && store.selectedSlotIndex == 0 && display.current(mac.host).state?.slotIndex == 0,
                   "\(provider.rawValue) pending duplicate-slot open waits for its receipt")
            mac.release("/v1/commands/openChat"); await openingFifth.value
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedSlotIndex == 4 && store.glasses.desired.slotIndex == 4 && display.current(mac.host).state?.slotIndex == 4,
                   "\(provider.rawValue) fifth-slot receipt preserves the exact tapped slot through G2 publication")
            let updates = display.requests.compactMap { $0.1.state }
            expect(updates.last?.chatID == chat.id && updates.last?.slotIndex == 4,
                   "\(provider.rawValue) duplicate identity changes slot but retains the same exact chat")

            mac.setActionResult("focusPrompt",chat:chat)
            _ = await store.runAction("focusPrompt")
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedSlotIndex == 4 && display.current(mac.host).state?.slotIndex == 4,
                   "\(provider.rawValue) confirmed action reporting same active chat preserves fifth slot")
            await store.selectChat(chat)
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedSlotIndex == 4 && display.current(mac.host).state?.slotIndex == 4,
                   "\(provider.rawValue) generic same-chat reopen does not collapse duplicate identity")

            for status in ["failed", "uncertain", "queued"] {
                mac.setActionResult("openChat",status:status)
                await store.openSlot(0)
                for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
                expect(store.selectedSlotIndex == 4 && display.current(mac.host).state?.slotIndex == 4,
                       "\(provider.rawValue) \(status) open cannot falsely select another duplicate slot")
            }
            mac.setActionResult("openChat",status:"confirmed")
            await store.openSlot(0)
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedSlotIndex == 0 && display.current(mac.host).state?.slotIndex == 0,
                   "\(provider.rawValue) confirmed tap can switch back to first duplicate slot")
            let distinctID = UUID().uuidString
            _ = await store.saveSlot(.init(index:5,kind:"chat",title:"Distinct sixth slot",targetID:distinctID))
            await store.openSlot(5)
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
            expect(store.selectedChat?.id == distinctID && store.selectedSlotIndex == 5 && display.current(mac.host).state?.slotIndex == 5,
                   "\(provider.rawValue) distinct sixth slot still publishes its own target")
            expect(mac.sendCount == 0, "\(provider.rawValue) slot regression never sends a prompt")
            store.setForeground(false)
            for _ in 0..<4 { await store.glasses.waitForWrites(); await Task.yield() }
        }
    }
}
