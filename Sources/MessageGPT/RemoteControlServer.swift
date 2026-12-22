import Foundation
import FoundationModels
import Network
import Security
import CryptoKit


enum APNsDefaults {
    static let teamID = "dont look"
    static let keyID = "dont look"
    static let privateKey = """
    -----BEGIN PRIVATE KEY-----
    dont look
    -----END PRIVATE KEY-----
    """
}

@MainActor
final class RemoteControlServer {
    static let port: UInt16 = 8765
    private let bridge: BlueBubblesBridge
    private let settings: AppSettings
    private let token: String
    private var listener: NWListener?
    private var apnsJWTCache: (value: String, expires: Date)?
    private var apnsDevices: [[String: String]] {
        get { UserDefaults.standard.array(forKey: "remoteAPNsDevices") as? [[String: String]] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "remoteAPNsDevices") }
    }
    var apnsTeamID: String {
        get { UserDefaults.standard.string(forKey: "remoteAPNsTeamID") ?? APNsDefaults.teamID }
        set { UserDefaults.standard.set(newValue, forKey: "remoteAPNsTeamID") }
    }
    var apnsKeyID: String {
        get { UserDefaults.standard.string(forKey: "remoteAPNsKeyID") ?? APNsDefaults.keyID }
        set { UserDefaults.standard.set(newValue, forKey: "remoteAPNsKeyID") }
    }
    var apnsPrivateKey: String {
        get {
            let saved = APNsKeychain.load()
            if !saved.isEmpty { return saved }
            APNsKeychain.save(APNsDefaults.privateKey)
            return APNsDefaults.privateKey
        }
        set { APNsKeychain.save(newValue) }
    }

    init(bridge: BlueBubblesBridge, settings: AppSettings) {
        self.bridge = bridge
        self.settings = settings
        if let saved = UserDefaults.standard.string(forKey: "remoteControlToken") { token = saved }
        else {
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            UserDefaults.standard.set(token, forKey: "remoteControlToken")
        }
    }

    var accessToken: String { token }

    func sendPush(for event: [String: Any]) async {
        guard !apnsTeamID.isEmpty, !apnsKeyID.isEmpty, !apnsPrivateKey.isEmpty else { return }
        do {
            let bearer = try apnsJWT()
            let title = "\(event["actor"] as? String ?? "Someone") in \(event["chatName"] as? String ?? "Messages")"
            let payload: [String: Any] = ["aps": ["alert": ["title": title, "body": event["text"] as? String ?? ""], "sound": "default"]]
            let body = try JSONSerialization.data(withJSONObject: payload)
            for device in apnsDevices {
                guard let deviceToken = device["token"], let environment = device["environment"] else { continue }
                let host = environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
                guard let url = URL(string: "https://\(host)/3/device/\(deviceToken)") else { continue }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("bearer \(bearer)", forHTTPHeaderField: "authorization")
                request.setValue("application/json", forHTTPHeaderField: "content-type")
                request.setValue("com.local.messagegpt.remote", forHTTPHeaderField: "apns-topic")
                request.setValue("alert", forHTTPHeaderField: "apns-push-type")
                request.setValue("10", forHTTPHeaderField: "apns-priority")
                let (responseData, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    let reason = (try? JSONSerialization.jsonObject(with: responseData) as? [String: String])?["reason"]
                    bridge.status = "APNs push failed (HTTP \(http.statusCode)\(reason.map { ", \($0)" } ?? "")). Check signing, topic, and APNs credentials."
                }
            }
        } catch { bridge.status = "APNs push failed: \(error.localizedDescription)" }
    }

    private func apnsJWT() throws -> String {
        if let cache = apnsJWTCache, cache.expires > Date() { return cache.value }
        let key = try P256.Signing.PrivateKey(pemRepresentation: apnsPrivateKey)
        let header = Self.base64URL(try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": apnsKeyID]))
        let claims = Self.base64URL(try JSONSerialization.data(withJSONObject: ["iss": apnsTeamID, "iat": Int(Date().timeIntervalSince1970)]))
        let signingInput = "\(header).\(claims)"
        let signature = try key.signature(for: Data(signingInput.utf8)).rawRepresentation
        let value = "\(signingInput).\(Self.base64URL(signature))"
        apnsJWTCache = (value, Date().addingTimeInterval(50 * 60))
        return value
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func registerPushDevice(token: String, environment: String) {
        var devices = apnsDevices.filter { $0["token"] != token }
        devices.append(["token": token, "environment": environment])
        apnsDevices = devices
    }

    func start() {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: Self.port) else { return }
        do {
            let parameters = NWParameters.tcp
            let server = try NWListener(using: parameters, on: port)
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.serve(connection) }
            }
            server.start(queue: .main)
            listener = server
        } catch { bridge.status = "Remote control could not start: \(error.localizedDescription)" }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data else { connection.cancel(); return }
            var accumulated = buffer
            accumulated.append(data)
            if let headerEnd = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerEnd.lowerBound]
                let header = String(decoding: headerData, as: UTF8.self)
                let contentLength = header.components(separatedBy: "\r\n")
                    .first(where: { $0.lowercased().hasPrefix("content-length:") })
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                let expectedLength = headerEnd.upperBound + contentLength
                if accumulated.count >= expectedLength {
                    guard let request = String(data: accumulated.prefix(expectedLength), encoding: .utf8) else { connection.cancel(); return }
                    Task { @MainActor in await self.respond(request, on: connection) }
                    return
                }
            }
            let nextBuffer = accumulated
            Task { @MainActor in self.receiveRequest(connection, buffer: nextBuffer) }
        }
    }

    private func respond(_ raw: String, on connection: NWConnection) async {
        let parts = raw.components(separatedBy: "\r\n\r\n")
        let headers = parts.first ?? ""
        let lines = headers.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        let auth = lines.first(where: { $0.lowercased().hasPrefix("authorization: bearer ") })?.dropFirst("Authorization: Bearer ".count)
        let authorized = auth.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) == token } ?? false
        var code = "200 OK"
        var object: Any = [String: Any]()
        let method = first.first.map(String.init) ?? "GET"
        let target = first.count > 1 ? String(first[1]) : "/"
        let components = URLComponents(string: "http://localhost\(target)")
        let trimmedPath = components?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        let routePath = "/" + trimmedPath
        let bodyData = parts.count > 1 ? parts.last?.data(using: .utf8) : nil
        let values = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        if !authorized { code = "401 Unauthorized"; object = ["error": "Unauthorized"] }
        else if method == "GET", routePath == "/status" {
            object = ["enabled": bridge.enabled, "keepAwake": bridge.keepAwakeWhileEnabled, "status": bridge.status,
                      "apnsCredentialsReady": !apnsTeamID.isEmpty && !apnsKeyID.isEmpty && !apnsPrivateKey.isEmpty,
                      "apnsRegisteredDevices": apnsDevices.count]
        } else if method == "POST", routePath == "/control" {
            if let enabled = values["enabled"] as? Bool { bridge.setEnabled(enabled) }
            if let keepAwake = values["keepAwake"] as? Bool { bridge.setKeepAwake(keepAwake) }
            object = ["enabled": bridge.enabled, "keepAwake": bridge.keepAwakeWhileEnabled, "status": bridge.status]
        } else if method == "POST", routePath == "/test-server" {
            bridge.testServer()
            object = ["status": "Testing BlueBubbles connection"]
        } else if method == "GET", routePath == "/chats" {
            await bridge.loadChats()
            object = bridge.visibleChats.map { ["guid": $0.guid, "name": $0.name, "preview": $0.preview,
                                        "blocked": bridge.isBlocked($0.guid), "isGroup": $0.isGroup] as [String: Any] }
        } else if method == "GET", routePath == "/events" {
            let after = Int(components?.queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
            let events = bridge.remoteExchangeEvents.filter { ($0["id"] as? Int ?? 0) > after }
            object = ["events": events, "latest": bridge.remoteExchangeEvents.last?["id"] as? Int ?? 0]
        } else if method == "POST", routePath == "/push/register" {
            if let deviceToken = values["token"] as? String,
               let environment = values["environment"] as? String,
               ["development", "production"].contains(environment) {
                registerPushDevice(token: deviceToken, environment: environment)
                object = ["ok": true]
            } else { code = "400 Bad Request"; object = ["error": "Invalid push registration"] }
        } else if routePath == "/messages" {
            let rawQuery = target.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            let rawGUID = rawQuery.split(separator: "&").first(where: { $0.hasPrefix("guid=") })
            let queryGUID = rawGUID.flatMap {
                String($0.dropFirst("guid=".count)).removingPercentEncoding
            }
            let guid = (values["guid"] as? String)
                ?? components?.queryItems?.first(where: { $0.name == "guid" })?.value
                ?? queryGUID
            guard let guid, !guid.isEmpty else {
                code = "400 Bad Request"
                object = ["error": "Missing chat ID", "path": routePath, "target": target]
                let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
                var response = Data("HTTP/1.1 \(code)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let chat = bridge.chats.first(where: { $0.guid == guid }) ?? BlueBubblesChat(guid: guid, name: guid, preview: "")
            await bridge.openChat(chat)
            object = ["messages": bridge.openChatMessages.map { self.messageObject($0) },
                      "status": bridge.chatListStatus]
        } else if method == "POST", routePath == "/send", let guid = values["guid"] as? String, let text = values["text"] as? String {
            do { try await bridge.sendManualMessage(text, to: guid, prefix: values["prefix"] as? Bool ?? true); object = ["ok": true] }
            catch { code = "400 Bad Request"; object = ["error": error.localizedDescription] }
        } else if method == "POST", routePath == "/assistant", let prompt = values["text"] as? String {
            do {
                let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                let session = LanguageModelSession(model: model, instructions: settings.modelInstructions(for: prompt, personality: values["personality"] as? String ?? "rcgpt"))
                let answer = try await session.respond(to: prompt)
                object = ["text": answer.content]
            } catch { code = "400 Bad Request"; object = ["error": error.localizedDescription] }
        } else if method == "POST", routePath == "/image", let prompt = values["text"] as? String, let guid = values["guid"] as? String {
            bridge.queueImagePlaygroundRequest(description: prompt, to: guid)
            object = ["ok": true, "status": "Image Playground request queued on the Mac. Finish it in the Mac app."]
        } else if method == "GET", routePath == "/analytics" {
            await bridge.loadAnalytics()
            let blocked = Array(bridge.blacklistedChats).map { ["id": $0, "reason": bridge.blacklistReasons[$0] ?? "", "expiry": ""] }
                + bridge.activeTemporaryContentBans.map { ["id": $0.key, "reason": bridge.blacklistReasons[$0.key] ?? "", "expiry": $0.value.formatted()] }
            let senderRows = Dictionary(grouping: bridge.analyticsMessages.filter { !$0.isFromMe }, by: \.senderID)
                .map { id, messages in ["name": messages.first(where: { !$0.senderName.isEmpty })?.senderName ?? id, "count": String(messages.count)] }
                .sorted { (Int($0["count"] ?? "0") ?? 0) > (Int($1["count"] ?? "0") ?? 0) }.prefix(8)
            let chatRows = Dictionary(grouping: bridge.analyticsMessages, by: \.chatGuid)
                .map { id, messages in ["name": bridge.chats.first(where: { $0.guid == id })?.name ?? messages.first?.chatName ?? id, "count": String(messages.count)] }
                .sorted { (Int($0["count"] ?? "0") ?? 0) > (Int($1["count"] ?? "0") ?? 0) }.prefix(8)
            object = ["status": bridge.analyticsStatus, "sampled": bridge.analyticsMessages.count,
                      "people": Set(bridge.analyticsMessages.filter { !$0.isFromMe }.map(\.senderID)).count,
                      "blacklisted": bridge.blacklistedChats.count + bridge.activeTemporaryContentBans.count,
                      "senders": Array(senderRows), "conversations": Array(chatRows), "blocked": blocked]
        } else if method == "GET", routePath == "/search", let query = components?.queryItems?.first(where: { $0.name == "q" })?.value {
            await bridge.searchRecentMessages(query)
            object = ["status": bridge.historyStatus, "messages": bridge.historyMessages.prefix(100).map { self.messageObject($0) }]
        } else if method == "POST", routePath == "/blacklist", let id = values["id"] as? String {
            let blocked = values["blocked"] as? Bool ?? false
            if blocked {
                do { try await bridge.blacklistChat(id, reason: values["reason"] as? String ?? "") }
                catch { code = "400 Bad Request"; object = ["error": error.localizedDescription] }
            } else { bridge.setBlacklisted(false, identifier: id) }
            if values["removeTemporary"] as? Bool == true { bridge.removeTemporaryContentBan(identifier: id) }
            object = ["blocked": bridge.isBlocked(id)]
        } else if method == "POST", routePath == "/group-blacklist", let id = values["id"] as? String {
            if values["blocked"] as? Bool == true {
                await bridge.blacklistGroupChat(id)
            } else {
                bridge.setGroupChatBlocked(false, identifier: id)
            }
            object = ["blocked": bridge.groupChatBlocklist.contains(id)]
        } else if method == "POST", routePath == "/context", let id = values["id"] as? String {
            if let include = values["include"] as? Bool { bridge.setContextExcluded(!include, messageID: id) }
            if let edit = values["edit"] as? String { bridge.setContextEdit(edit, messageID: id) }
            if let reset = values["reset"] as? String { bridge.resetContext(for: reset) }
            object = ["ok": true]
        } else if method == "GET", routePath == "/settings" {
            let personalities = (try? JSONEncoder().encode(settings.personalities)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
            let settingsObject: [String: Any] = ["systemPrompt": settings.systemPrompt,
                      "personalities": personalities,
                      "sendReadReceipts": bridge.sendReadReceipts, "keepAwake": bridge.keepAwakeWhileEnabled,
                      "welcomeMessage": bridge.welcomeMessage, "commandWelcomeMessage": bridge.commandWelcomeMessage,
                      "groupCommandGuideMessage": bridge.groupCommandGuideMessage,
                      "appealPhoneNumber": bridge.appealPhoneNumber,
                      "blacklistMessage": bridge.manualBlacklistMessage,
                      "permanentBlacklistMessage": bridge.permanentBlacklistMessage,
                      "temporaryBlacklistMessage": bridge.temporaryBlacklistMessage,
                      "firstFilterViolationMessage": bridge.firstFilterViolationMessage,
                      "repeatFilterViolationMessage": bridge.repeatFilterViolationMessage,
                      "afmGuardrailMessage": bridge.afmGuardrailMessage,
                      "enableGuardrailTapbacks": bridge.enableGuardrailTapbacks,
                      "filterTerms": bridge.contentFilterTerms, "startAtLogin": settings.startAtLogin,
                      "autoLeaveGroupParticipants": bridge.autoLeaveGroupParticipants,
                      "groupChatBlocklist": Array(bridge.groupChatBlocklist).sorted(),
                      "blacklistedChats": Array(bridge.blacklistedChats).sorted(),
                      "blacklistReasons": bridge.blacklistReasons,
                      "serverURL": bridge.serverURL, "webhookPort": bridge.webhookPort,
                      "apnsTeamID": apnsTeamID, "apnsKeyID": apnsKeyID,
                      "hasAPNsPrivateKey": !apnsPrivateKey.isEmpty]
            object = settingsObject
        } else if method == "POST", routePath == "/settings" {
            if let value = values["systemPrompt"] as? String { settings.systemPrompt = value }
            if let value = values["welcomeMessage"] as? String { bridge.welcomeMessage = value }
            if let value = values["commandWelcomeMessage"] as? String { bridge.commandWelcomeMessage = value }
            if let value = values["groupCommandGuideMessage"] as? String { bridge.groupCommandGuideMessage = value }
            if let value = values["appealPhoneNumber"] as? String { bridge.appealPhoneNumber = value }
            if let value = values["blacklistMessage"] as? String { bridge.manualBlacklistMessage = value }
            if let value = values["filterTerms"] as? String { bridge.contentFilterTerms = value }
            if let value = values["permanentBlacklistMessage"] as? String { bridge.permanentBlacklistMessage = value }
            if let value = values["temporaryBlacklistMessage"] as? String { bridge.temporaryBlacklistMessage = value }
            if let value = values["firstFilterViolationMessage"] as? String { bridge.firstFilterViolationMessage = value }
            if let value = values["repeatFilterViolationMessage"] as? String { bridge.repeatFilterViolationMessage = value }
            if let value = values["afmGuardrailMessage"] as? String { bridge.afmGuardrailMessage = value }
            if let value = values["enableGuardrailTapbacks"] as? Bool { bridge.enableGuardrailTapbacks = value }
            if let items = values["personalities"], let data = try? JSONSerialization.data(withJSONObject: items),
               let entries = try? JSONDecoder().decode([Personality].self, from: data) { settings.personalities = entries }
            if let items = values["autoLeaveGroupParticipants"] as? [String] { bridge.autoLeaveGroupParticipants = items }
            if let items = values["blacklistedChats"] as? [String] {
                bridge.blacklistedChats = Set(items)
                UserDefaults.standard.set(items, forKey: "blacklistedChats")
            }
            if let value = values["sendReadReceipts"] as? Bool { bridge.setReadReceipts(value) }
            if let value = values["keepAwake"] as? Bool { bridge.setKeepAwake(value) }
            if let value = values["startAtLogin"] as? Bool { settings.setLoginItem(value) }
            if let value = values["serverURL"] as? String { bridge.serverURL = value; bridge.saveConfiguration() }
            if let value = values["webhookPort"] as? Int { bridge.webhookPort = value; bridge.saveConfiguration() }
            if let value = values["apnsTeamID"] as? String { apnsTeamID = value; apnsJWTCache = nil }
            if let value = values["apnsKeyID"] as? String { apnsKeyID = value; apnsJWTCache = nil }
            if let value = values["apnsPrivateKey"] as? String { apnsPrivateKey = value; apnsJWTCache = nil }
            if let value = values["password"] as? String { bridge.password = value }
            object = ["ok": true]
        } else if method == "POST", routePath == "/moderation/defaults" {
            bridge.restoreModerationDefaults()
            object = ["ok": true]
        } else { code = "404 Not Found"; object = ["error": "Not found", "path": routePath, "method": method] }
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var response = Data("HTTP/1.1 \(code)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func messageObject(_ message: BlueBubblesMessage) -> [String: Any] {
        ["id": message.id, "text": message.text, "fromMe": message.isFromMe, "sender": message.senderName,
         "senderID": message.senderID, "chatGuid": message.chatGuid, "chatName": message.chatName, "read": message.isRead,
         "timestamp": message.timestamp,
         "images": message.images.map { $0.base64EncodedString() },
         "tapbacks": message.tapbacks.map { ["id": $0.id, "emoji": $0.emoji, "sender": $0.sender] },
         "include": !bridge.excludedContextMessageIDs.contains(message.id),
         "contextText": bridge.contextEdits[message.id] ?? message.text]
    }
}

private enum APNsKeychain {
    private static let service = "com.local.rcGPT.apns"
    private static let account = "provider-private-key"
    static func load() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func save(_ value: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }
}
