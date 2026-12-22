import Foundation
import Network

enum WhatsAppKeychainPassword {
    private static let service = "com.local.rcGPT.whatsapp"
    private static let account = "server-password"

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }
}

enum WhatsAppError: LocalizedError {
    case invalidServerURL
    case invalidResponse
    case requestFailed(status: Int, reason: String?)
    case noMediaData

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            "The WhatsApp (GOWA) server URL is invalid."
        case .invalidResponse:
            "The WhatsApp (GOWA) server returned an invalid HTTP response."
        case .requestFailed(let status, let reason):
            "WhatsApp (GOWA) rejected the request (HTTP \(status)): \(reason ?? "No error details returned.")"
        case .noMediaData:
            "Could not download WhatsApp media attachment."
        }
    }
}

struct WhatsAppClient {
    var serverURL: String
    var deviceID: String
    var username: String
    var password: String

    static let statusBroadcastJID = "status@broadcast"

    static func isWhatsAppStatus(_ chatGuid: String) -> Bool {
        chatGuid.lowercased() == statusBroadcastJID
    }

    static func isWhatsAppChat(_ chatGuid: String) -> Bool {
        let lower = chatGuid.lowercased()
        return lower.hasSuffix("@s.whatsapp.net")
            || lower.hasSuffix("@g.us")
            || lower.hasSuffix("@lid")
            || lower == statusBroadcastJID
            || lower.hasPrefix("whatsapp:")
    }

    static func isWhatsAppGroup(_ chatGuid: String) -> Bool {
        chatGuid.lowercased().hasSuffix("@g.us")
    }

    private func buildURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed), components.host != nil else {
            throw WhatsAppError.invalidServerURL
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.hasPrefix("/") ? path : "/\(path)"
        components.path = (basePath.isEmpty ? "" : "/\(basePath)") + suffix
        if !queryItems.isEmpty {
            var existing = components.queryItems ?? []
            existing.append(contentsOf: queryItems)
            components.queryItems = existing
        }
        guard let url = components.url else { throw WhatsAppError.invalidServerURL }
        return url
    }

    private func makeRequest(path: String, method: String = "GET", queryItems: [URLQueryItem] = [], jsonBody: Any? = nil) throws -> URLRequest {
        let url = try buildURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        applyAuth(to: &request)
        if let jsonBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return request
    }

    private func applyAuth(to request: inout URLRequest) {
        let trimmedDevice = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDevice.isEmpty {
            request.setValue(trimmedDevice, forHTTPHeaderField: "X-Device-Id")
        }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty || !password.isEmpty {
            let token = Data("\(trimmedUser):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WhatsAppError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw WhatsAppError.requestFailed(status: http.statusCode, reason: Self.errorMessage(from: data))
        }
        return data
    }

    private static func errorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data, encoding: .utf8)
        }
        return json["message"] as? String ?? json["error"] as? String ?? json["code"] as? String
    }

    func testConnection() async throws -> String {
        let request = try makeRequest(path: "/devices")
        let data = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Connected to GOWA."
        }
        let rows = (json["results"] as? [[String: Any]])
            ?? (json["data"] as? [[String: Any]])
            ?? ((json["results"] as? [String: Any])?["devices"] as? [[String: Any]])
            ?? []
        if rows.isEmpty {
            return "Connected to GOWA (no paired devices yet)."
        }
        let connectedCount = rows.filter { ($0["connected"] as? Bool == true) || ($0["is_connected"] as? Bool == true) || ($0["state"] as? String == "connected") }.count
        return "Connected to GOWA · \(connectedCount)/\(rows.count) device(s) online."
    }

    func fetchQRCodeURL() async throws -> String {
        var resolvedDeviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedDeviceID.isEmpty {
            let devicesReq = try makeRequest(path: "/devices")
            let devicesData = try await perform(devicesReq)
            if let json = try? JSONSerialization.jsonObject(with: devicesData) as? [String: Any] {
                let rows = Self.extractArray(from: json)
                if let existing = rows.first?["id"] as? String ?? rows.first?["device_id"] as? String, !existing.isEmpty {
                    resolvedDeviceID = existing
                }
            }
            if resolvedDeviceID.isEmpty {
                resolvedDeviceID = "default"
                let createReq = try makeRequest(path: "/devices", method: "POST", jsonBody: ["device_id": resolvedDeviceID])
                _ = try? await perform(createReq)
            }
        }
        let encodedID = resolvedDeviceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? resolvedDeviceID
        let request = try makeRequest(path: "/devices/\(encodedID)/login")
        let data = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any] ?? json["data"] as? [String: Any],
              let qrLink = results["qr_link"] as? String ?? results["qr_code"] as? String else {
            throw WhatsAppError.invalidResponse
        }
        return qrLink
    }

    func listChats(limit: Int = 50, offset: Int = 0) async throws -> [BlueBubblesChat] {
        let request = try makeRequest(path: "/chats", queryItems: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
        let data = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let rows = Self.extractArray(from: json)
        return rows.compactMap { row in
            guard let jid = row["jid"] as? String ?? row["chat_id"] as? String ?? row["id"] as? String,
                  !jid.isEmpty else { return nil }
            let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.shortJID(jid)
            let lastMsg = row["last_message"] as? [String: Any]
            let preview = (lastMsg?["content"] as? String)
                ?? (lastMsg?["text"] as? String)
                ?? (row["last_message_text"] as? String)
                ?? ""
            let ts = Self.parseTimestampMs(row["last_message_time"] ?? row["updated_at"] ?? lastMsg?["timestamp"])
            return BlueBubblesChat(
                guid: jid,
                name: name,
                preview: preview,
                isGroup: Self.isWhatsAppGroup(jid),
                messageCount: row["unread_count"] as? Int ?? 0,
                lastMessageTimestamp: ts,
                participantIdentifiers: []
            )
        }
    }

    func fetchMessages(chatGuid: String, limit: Int = 30, offset: Int = 0) async throws -> [BlueBubblesMessage] {
        let safeJID = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        let request = try makeRequest(path: "/chat/\(safeJID)/messages", queryItems: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
        let data = try await perform(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let rows = Self.extractArray(from: json)
        return rows.compactMap { row in
            let id = row["id"] as? String ?? row["message_id"] as? String ?? UUID().uuidString
            let text = (row["content"] as? String)
                ?? (row["text"] as? String)
                ?? (row["body"] as? String)
                ?? (row["caption"] as? String)
                ?? ""
            let mediaType = row["media_type"] as? String ?? ""
            guard !text.isEmpty || !mediaType.isEmpty else { return nil }
            let senderID = row["sender_jid"] as? String ?? row["from"] as? String ?? chatGuid
            let senderName = (row["sender_name"] as? String)
                ?? (row["push_name"] as? String)
                ?? Self.shortJID(senderID)
            let isFromMe = (row["is_from_me"] as? Bool) ?? false
            let ts = Self.parseTimestampMs(row["timestamp"] ?? row["created_at"])
            return BlueBubblesMessage(
                id: id,
                text: text.isEmpty ? "[\(mediaType.isEmpty ? "Media" : mediaType)]" : text,
                isFromMe: isFromMe,
                chatGuid: chatGuid,
                chatName: Self.shortJID(chatGuid),
                senderID: senderID,
                senderName: senderName,
                isRead: true,
                timestamp: ts
            )
        }
    }

    func sendText(_ text: String, to chatGuid: String) async throws {
        let request = try makeRequest(path: "/send/message", method: "POST", jsonBody: [
            "phone": chatGuid,
            "message": text
        ])
        _ = try await perform(request)
    }

    func sendAttachment(data attachmentData: Data, filename: String, contentType: String, to chatGuid: String) async throws {
        let isImage = contentType.lowercased().hasPrefix("image/")
        let endpoint = isImage ? "/send/image" : "/send/file"
        let fieldName = isImage ? "image" : "file"
        let url = try buildURL(path: endpoint)

        let boundary = "rcGPT-WA-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        addField("phone", chatGuid)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(attachmentData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        applyAuth(to: &request)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        _ = try await perform(request)
    }

    func setTyping(_ typing: Bool, in chatGuid: String) async {
        guard let request = try? makeRequest(path: "/send/chat-presence", method: "POST", jsonBody: [
            "phone": chatGuid,
            "action": typing ? "start" : "stop"
        ]) else { return }
        _ = try? await URLSession.shared.data(for: request)
    }

    func markChatAsRead(_ chatGuid: String) async throws {
        let safeJID = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        let request = try makeRequest(path: "/chat/\(safeJID)/read", method: "POST", jsonBody: ["read": true])
        _ = try await perform(request)
    }

    func react(to messageID: String, in chatGuid: String, reaction: String) async throws {
        let emojiMap = [
            "love": "❤️",
            "like": "👍",
            "dislike": "👎",
            "laugh": "😂",
            "emphasize": "‼️",
            "question": "❓"
        ]
        let emoji = emojiMap[reaction.lowercased()] ?? reaction
        let safeID = messageID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageID
        let request = try makeRequest(path: "/message/\(safeID)/reaction", method: "POST", jsonBody: [
            "phone": chatGuid,
            "emoji": emoji
        ])
        _ = try await perform(request)
    }

    func leaveGroup(_ chatGuid: String) async throws {
        let request = try makeRequest(path: "/group/leave", method: "POST", jsonBody: [
            "group_id": chatGuid
        ])
        _ = try await perform(request)
    }

    func deleteChat(_ chatGuid: String) async throws {
        let safeJID = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        let request = try makeRequest(path: "/chat/\(safeJID)/delete", method: "POST", jsonBody: [:])
        _ = try await perform(request)
    }

    func downloadMedia(messageID: String, chatGuid: String) async throws -> Data {
        let safeID = messageID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageID
        let request = try makeRequest(path: "/message/\(safeID)/download", queryItems: [
            URLQueryItem(name: "phone", value: chatGuid)
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
            throw WhatsAppError.noMediaData
        }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("application/json"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let results = json["results"] as? [String: Any] ?? json["data"] as? [String: Any] ?? json
            if let filePath = results["file_path"] as? String,
               let fileData = try? Data(contentsOf: URL(fileURLWithPath: filePath)), !fileData.isEmpty {
                return fileData
            }
            if let urlString = results["url"] as? String ?? results["file_url"] as? String {
                let mediaURL: URL?
                if urlString.lowercased().hasPrefix("http") {
                    mediaURL = URL(string: urlString)
                } else {
                    mediaURL = try? buildURL(path: urlString)
                }
                if let mediaURL {
                    var mediaReq = URLRequest(url: mediaURL)
                    applyAuth(to: &mediaReq)
                    let (mediaBytes, mediaResp) = try await URLSession.shared.data(for: mediaReq)
                    if let mediaHTTP = mediaResp as? HTTPURLResponse, (200..<300).contains(mediaHTTP.statusCode), !mediaBytes.isEmpty {
                        return mediaBytes
                    }
                }
            }
            throw WhatsAppError.noMediaData
        }
        return data
    }

    // MARK: - Webhook Normalization

    static func normalizeWebhook(_ body: Data) -> (eventType: String, data: [String: Any])? {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let event = json["event"] as? String,
              let payload = json["payload"] as? [String: Any] else { return nil }

        switch event {
        case "message":
            guard let chatGuid = payload["chat_id"] as? String ?? payload["from"] as? String, !chatGuid.isEmpty else {
                return nil
            }
            let messageID = payload["id"] as? String ?? UUID().uuidString
            let rawFrom = payload["from"] as? String
            let senderID = (rawFrom != nil && rawFrom != chatGuid ? rawFrom : nil)
                ?? (payload["sender_jid"] as? String)
                ?? (payload["participant"] as? String)
                ?? rawFrom
                ?? chatGuid
            let senderName = (payload["sender_display_name"] as? String)
                ?? (payload["from_name"] as? String)
                ?? shortJID(senderID)
            let isFromMe = (payload["is_from_me"] as? Bool) ?? false
            let isGroup = isWhatsAppGroup(chatGuid)

            var text = (payload["body"] as? String)
                ?? (payload["text"] as? String)
                ?? (payload["caption"] as? String)
                ?? ""
            if text.isEmpty, let msg = payload["message"] as? [String: Any] {
                text = (msg["conversation"] as? String)
                    ?? ((msg["extendedTextMessage"] as? [String: Any])?["text"] as? String)
                    ?? ((msg["imageMessage"] as? [String: Any])?["caption"] as? String)
                    ?? ((msg["videoMessage"] as? [String: Any])?["caption"] as? String)
                    ?? ""
            }

            var attachments: [[String: Any]] = []
            if let image = payload["image"] as? [String: Any] {
                let mime = image["mime_type"] as? String ?? image["mimetype"] as? String ?? "image/jpeg"
                attachments.append([
                    "guid": "wa:\(messageID):\(chatGuid)",
                    "mimeType": mime,
                    "transferName": "image.jpg"
                ])
                if text.isEmpty, let cap = image["caption"] as? String { text = cap }
            } else if let video = payload["video"] as? [String: Any] {
                let mime = video["mime_type"] as? String ?? video["mimetype"] as? String ?? "video/mp4"
                attachments.append([
                    "guid": "wa:\(messageID):\(chatGuid)",
                    "mimeType": mime,
                    "transferName": "video.mp4"
                ])
                if text.isEmpty, let cap = video["caption"] as? String { text = cap }
            }

            let timestampMs = parseTimestampMs(payload["timestamp"] ?? json["timestamp"])
            let chatRow: [String: Any] = [
                "guid": chatGuid,
                "displayName": isGroup ? shortJID(chatGuid) : senderName,
                "style": isGroup ? 43 : 45
            ]
            var normalized: [String: Any] = [
                "guid": messageID,
                "chatGuid": chatGuid,
                "text": text,
                "isFromMe": isFromMe,
                "dateCreated": timestampMs,
                "chats": [chatRow],
                "handle": [
                    "id": senderID,
                    "displayName": senderName
                ]
            ]
            if !attachments.isEmpty {
                normalized["attachments"] = attachments
            }
            return ("new-message", normalized)

        case "message.ack":
            guard let chatGuid = payload["chat_id"] as? String ?? payload["from"] as? String else { return nil }
            return ("updated-message", [
                "chatGuid": chatGuid,
                "chats": [["guid": chatGuid, "displayName": shortJID(chatGuid), "style": isWhatsAppGroup(chatGuid) ? 43 : 45]]
            ])

        case "group.joined", "group.participants":
            guard let chatGuid = payload["group_jid"] as? String ?? payload["chat_id"] as? String else { return nil }
            var participants: [[String: Any]] = []
            if let joined = payload["joined"] as? [String] {
                participants = joined.map { ["id": $0, "address": $0] }
            } else if let raw = payload["participants"] as? [String] {
                participants = raw.map { ["id": $0, "address": $0] }
            }
            return ("participant-added", [
                "chatGuid": chatGuid,
                "chats": [[
                    "guid": chatGuid,
                    "displayName": payload["name"] as? String ?? shortJID(chatGuid),
                    "style": 43,
                    "participants": participants
                ]]
            ])

        default:
            return nil
        }
    }

    // MARK: - Helpers

    private static func extractArray(from json: [String: Any]) -> [[String: Any]] {
        if let arr = json["results"] as? [[String: Any]] { return arr }
        if let res = json["results"] as? [String: Any], let arr = res["data"] as? [[String: Any]] { return arr }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        return []
    }

    private static func shortJID(_ jid: String) -> String {
        jid.components(separatedBy: "@").first ?? jid
    }

    private static func parseTimestampMs(_ value: Any?) -> Double {
        if let num = value as? NSNumber {
            let v = num.doubleValue
            return v > 1_000_000_000_000 ? v : v * 1000.0
        }
        if let str = value as? String {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: str) { return date.timeIntervalSince1970 * 1000.0 }
            iso.formatOptions = [.withInternetDateTime]
            if let date = iso.date(from: str) { return date.timeIntervalSince1970 * 1000.0 }
        }
        return Date().timeIntervalSince1970 * 1000.0
    }
}
