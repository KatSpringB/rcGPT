import SwiftUI
import Combine
import Contacts
import UserNotifications
import UIKit

@main
struct RemoteControlApp: App {
    @UIApplicationDelegateAdaptor(RemoteNotificationDelegate.self) private var notificationDelegate
    var body: some Scene {
        WindowGroup { RemoteRootView() }
    }
}

final class RemoteNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var registrationHandler: ((String) -> Void)?
    static var registrationFailureHandler: ((String) -> Void)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: "remoteAPNsDeviceToken")
        Self.registrationHandler?(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        UserDefaults.standard.removeObject(forKey: "remoteAPNsDeviceToken")
        Self.registrationFailureHandler?(error.localizedDescription)
    }
}

struct RemoteChat: Identifiable, Hashable {
    let guid: String
    let name: String
    let preview: String
    let blocked: Bool
    var isGroup: Bool = false
    var id: String { guid }
}

struct RemoteMessage: Identifiable, Hashable {
    let id: String
    let text: String
    let fromMe: Bool
    let sender: String
    let read: Bool
    let senderID: String
    let chatGuid: String
    let timestamp: Double
    var images: [Data] = []
    var tapbacks: [RemoteTapback] = []
    var include: Bool = true
    var contextText: String = ""
}

struct RemoteTapback: Identifiable, Hashable {
    let id: String
    let emoji: String
    let sender: String
}

struct RemoteImageSelection: Identifiable {
    let id = UUID()
    let data: Data
}

@MainActor
final class RemoteModel: ObservableObject {
    @Published var endpoint = UserDefaults.standard.string(forKey: "macEndpoint") ?? ""
    @Published var token = UserDefaults.standard.string(forKey: "remoteToken") ?? ""
    @Published var status = "Connect to your Mac"
    @Published var connected = false
    @Published var enabled = false
    @Published var keepAwake = false
    @Published var busy = false
    @Published var chats: [RemoteChat] = []
    @Published var selectedChat: RemoteChat?
    @Published var messages: [RemoteMessage] = []
    @Published var conversationStatus = ""
    @Published var searchText = ""
    @Published var searchStatus = ""
    @Published var searchResults: [RemoteMessage] = []
    @Published var analytics: [String: Any] = [:]
    @Published var settings: [String: Any] = [:]
    @Published var assistantPrompt = ""
    @Published var assistantPersonality = "rcgpt"
    @Published var assistantReply = ""
    @Published var draft = ""
    @Published var error = ""
    @Published var notificationPermissionStatus = "Checking notification access…"
    @Published var pushRegistrationStatus = "Waiting for notification permission"
    @Published var macPushStatus = "Mac APNs status unavailable"
    @Published var imageRequestStatus = ""
    private var contactNames: [String: String] = [:]
    func startExchangeNotifications() async {
        RemoteNotificationDelegate.registrationHandler = { [weak self] token in
            Task { @MainActor in await self?.registerPushToken(token) }
        }
        RemoteNotificationDelegate.registrationFailureHandler = { [weak self] message in
            Task { @MainActor in self?.pushRegistrationStatus = "iOS APNs registration failed: \(message)" }
        }
        await refreshNotificationPermission()
        if notificationPermissionStatus == "Not enabled yet" {
            await enableExchangeNotifications()
        } else if notificationPermissionStatus == "Allowed" || notificationPermissionStatus == "Allowed quietly" || notificationPermissionStatus == "Allowed temporarily" {
            // Re-register on every launch. Previously this happened only while asking
            // for permission, so users who had already allowed alerts could have no token.
            UIApplication.shared.registerForRemoteNotifications()
        }
        if let token = UserDefaults.standard.string(forKey: "remoteAPNsDeviceToken") {
            await registerPushToken(token)
        }
    }

    func refreshNotificationPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: notificationPermissionStatus = "Not enabled yet"
        case .denied: notificationPermissionStatus = "Disabled in iPhone Settings"
        case .authorized: notificationPermissionStatus = "Allowed"
        case .provisional: notificationPermissionStatus = "Allowed quietly"
        case .ephemeral: notificationPermissionStatus = "Allowed temporarily"
        @unknown default: notificationPermissionStatus = "Status unavailable"
        }
    }

    func enableExchangeNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if settings.authorizationStatus == .denied {
            notificationPermissionStatus = "Disabled in iPhone Settings"
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            await UIApplication.shared.open(url)
            return
        }
        if settings.authorizationStatus == .notDetermined {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
        await refreshNotificationPermission()
        if notificationPermissionStatus == "Allowed" || notificationPermissionStatus == "Allowed quietly" || notificationPermissionStatus == "Allowed temporarily" {
            UIApplication.shared.registerForRemoteNotifications()
            pushRegistrationStatus = connected ? "Requesting APNs device token…" : "Permission allowed; connect to the Mac to register this iPhone"
        }
    }

    private func registerPushToken(_ token: String) async {
        guard connected else {
            pushRegistrationStatus = "APNs token received; connect to the Mac to register this iPhone"
            return
        }
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        do {
            _ = try await request("/push/register", method: "POST", body: ["token": token, "environment": environment])
            pushRegistrationStatus = "This iPhone is registered with the Mac for APNs"
            let server = try await request("/status")
            let hasCredentials = server["apnsCredentialsReady"] as? Bool ?? false
            let registeredDevices = server["apnsRegisteredDevices"] as? Int ?? 0
            macPushStatus = hasCredentials
                ? "Mac APNs credentials ready · \(registeredDevices) registered device(s)"
                : "Mac APNs credentials are missing"
        } catch {
            pushRegistrationStatus = "Mac push registration failed: \(error.localizedDescription)"
        }
    }

    func connect() async {
        UserDefaults.standard.set(endpoint, forKey: "macEndpoint")
        UserDefaults.standard.set(token, forKey: "remoteToken")
        busy = true; defer { busy = false }
        do {
            let value = try await request("/status")
            status = value["status"] as? String ?? "Connected"
            let hasCredentials = value["apnsCredentialsReady"] as? Bool ?? false
            let registeredDevices = value["apnsRegisteredDevices"] as? Int ?? 0
            macPushStatus = hasCredentials
                ? "Mac APNs credentials ready · \(registeredDevices) registered device(s)"
                : "Mac APNs credentials are missing"
            enabled = value["enabled"] as? Bool ?? false
            keepAwake = value["keepAwake"] as? Bool ?? false
            connected = true
            await loadContactNames()
            await loadChats()
            if let deviceToken = UserDefaults.standard.string(forKey: "remoteAPNsDeviceToken") {
                await registerPushToken(deviceToken)
            }
        } catch { connected = false; status = error.localizedDescription }
    }

    func loadChats() async {
        do {
            let rows = try await requestArray("/chats")
            chats = rows.compactMap { row in
                guard let guid = row["guid"] as? String else { return nil }
                let serverName = row["name"] as? String ?? guid
                return RemoteChat(guid: guid, name: contactName(serverName, guid: guid) ?? serverName,
                                  preview: row["preview"] as? String ?? "", blocked: row["blocked"] as? Bool ?? false,
                                  isGroup: row["isGroup"] as? Bool ?? false)
            }
        } catch { status = error.localizedDescription }
    }

    private func loadContactNames() async {
        let store = CNContactStore()
        let status = CNContactStore.authorizationStatus(for: .contacts)
        var allowed = status == .authorized
        if status == .notDetermined {
            allowed = await withCheckedContinuation { continuation in
                store.requestAccess(for: .contacts) { granted, _ in continuation.resume(returning: granted) }
            }
        }
        guard allowed else { return }
        contactNames = await Task.detached(priority: .utility) { () -> [String: String] in
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [CNContactGivenNameKey as CNKeyDescriptor, CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor]
            let request = CNContactFetchRequest(keysToFetch: keys)
            var result: [String: String] = [:]
            try? store.enumerateContacts(with: request) { contact, _ in
                let name = CNContactFormatter.string(from: contact, style: .fullName)
                guard let name, !name.isEmpty else { return }
                for phone in contact.phoneNumbers { result[Self.phoneKey(phone.value.stringValue)] = name }
                for email in contact.emailAddresses { result[(email.value as String).lowercased()] = name }
            }
            return result
        }.value
    }

    private func contactName(_ name: String, guid: String) -> String? {
        for candidate in [name, guid] + guid.split(separator: ";").map(String.init) {
            let value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.contains("@"), let match = contactNames[value.lowercased()] { return match }
            let key = Self.phoneKey(value)
            if !key.isEmpty, let match = contactNames[key] { return match }
        }
        return nil
    }

    nonisolated private static func phoneKey(_ value: String) -> String {
        let digits = value.filter(\.isNumber)
        return digits.count > 10 ? String(digits.suffix(10)) : digits
    }

    func open(_ chat: RemoteChat) async {
        selectedChat = chat
        do {
            let result = try await request("/messages", method: "POST", body: ["guid": chat.guid])
            let rows = result["messages"] as? [[String: Any]] ?? []
            messages = rows.compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                return RemoteMessage(id: id, text: row["text"] as? String ?? "", fromMe: row["fromMe"] as? Bool ?? false,
                                     sender: row["sender"] as? String ?? "", read: row["read"] as? Bool ?? false,
                                     senderID: row["senderID"] as? String ?? "", chatGuid: row["chatGuid"] as? String ?? "",
                                     timestamp: row["timestamp"] as? Double ?? 0,
                                     images: (row["images"] as? [String] ?? []).compactMap { Data(base64Encoded: $0) },
                                     tapbacks: (row["tapbacks"] as? [[String: Any]] ?? []).compactMap { value in
                                         guard let id = value["id"] as? String, let emoji = value["emoji"] as? String else { return nil }
                                         return RemoteTapback(id: id, emoji: emoji, sender: value["sender"] as? String ?? "")
                                     },
                                     include: row["include"] as? Bool ?? true, contextText: row["contextText"] as? String ?? row["text"] as? String ?? "")
            }
            conversationStatus = result["status"] as? String ?? ""
            if messages.isEmpty && conversationStatus.isEmpty { conversationStatus = "BlueBubbles returned no messages for this conversation." }
        } catch { conversationStatus = error.localizedDescription }
    }

    func send(_ text: String, prefix: Bool = true) async {
        guard let chat = selectedChat else { return }
        do {
            _ = try await request("/send", method: "POST", body: ["guid": chat.guid, "text": text, "prefix": prefix])
            await open(chat)
        } catch { errorMessage(error) }
    }

    func generateReply() async {
        do {
            let value = try await request("/assistant", method: "POST", body: ["text": assistantPrompt, "personality": assistantPersonality])
            assistantReply = value["text"] as? String ?? ""
        } catch { errorMessage(error) }
    }

    func search() async {
        do {
            let value = try await request("/search?q=\(searchText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? searchText)")
            searchStatus = value["status"] as? String ?? ""
            searchResults = (value["messages"] as? [[String: Any]] ?? []).compactMap(Self.message)
        } catch { searchStatus = error.localizedDescription }
    }

    func loadAnalytics() async {
        do { analytics = try await request("/analytics") }
        catch { status = error.localizedDescription }
    }

    func loadSettings() async {
        do { settings = try await request("/settings"); keepAwake = settings["keepAwake"] as? Bool ?? keepAwake }
        catch { status = error.localizedDescription }
    }

    func saveSettings(_ values: [String: Any]) async {
        do {
            _ = try await request("/settings", method: "POST", body: values)
            await loadSettings()
            await loadChats()
            status = "Settings saved on Mac"
        }
        catch { errorMessage(error) }
    }

    func setControl(_ key: String, _ value: Bool) async {
        do {
            let result = try await request("/control", method: "POST", body: [key: value])
            enabled = result["enabled"] as? Bool ?? enabled
            keepAwake = result["keepAwake"] as? Bool ?? keepAwake
            status = result["status"] as? String ?? "Connected"
        } catch { errorMessage(error) }
    }

    func blacklist(_ chat: RemoteChat, reason: String? = nil) async {
        do { _ = try await request("/blacklist", method: "POST", body: ["id": chat.guid, "blocked": !chat.blocked, "reason": reason ?? "", "removeTemporary": chat.blocked]); await loadChats() }
        catch { errorMessage(error) }
    }

    func setGroupBlocked(_ guid: String, blocked: Bool) async {
        do {
            _ = try await request("/group-blacklist", method: "POST", body: ["id": guid, "blocked": blocked])
            await loadSettings()
            await loadChats()
        } catch { errorMessage(error) }
    }

    func resetContext() async {
        guard let selectedChat else { return }
        do { _ = try await request("/context", method: "POST", body: ["id": selectedChat.guid, "reset": selectedChat.guid]) }
        catch { errorMessage(error) }
    }

    func generateImage(_ prompt: String) async {
        guard let selectedChat else { return }
        imageRequestStatus = "Sending image request to the Mac…"
        do {
            let result = try await request("/image", method: "POST", body: ["guid": selectedChat.guid, "text": prompt])
            imageRequestStatus = result["status"] as? String ?? "Request sent. Finish creating the image in Image Playground on the Mac."
        } catch {
            imageRequestStatus = "Image request failed: \(error.localizedDescription)"
        }
    }

    func updateContext(message: RemoteMessage, include: Bool) async {
        do {
            _ = try await request("/context", method: "POST", body: ["id": message.id, "include": include])
            if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index].include = include }
        }
        catch { errorMessage(error) }
    }

    func editContext(message: RemoteMessage, text: String) async {
        do {
            _ = try await request("/context", method: "POST", body: ["id": message.id, "edit": text])
            if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index].contextText = text }
        } catch { errorMessage(error) }
    }

    private func requestArray(_ path: String) async throws -> [[String: Any]] {
        let data = try await raw(path)
        return try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
    }

    func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let data = try await raw(path, method: method, body: body)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func raw(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        guard let base = URL(string: endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))) else { throw URLError(.badURL) }
        var request = URLRequest(url: base.appendingPathComponent(String(path.split(separator: "?").first ?? "")).appending(query: path.contains("?") ? String(path.split(separator: "?", maxSplits: 1).last ?? "") : nil))
        request.timeoutInterval = 90
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: String]
            let detail = [payload?["error"], payload?["method"], payload?["path"], payload?["target"]]
                .compactMap { $0 }.joined(separator: " · ")
            throw NSError(domain: "rcGPTRemote", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: detail.isEmpty ? "Mac request failed" : detail])
        }
        return data
    }

    private static func message(_ row: [String: Any]) -> RemoteMessage? {
        guard let id = row["id"] as? String else { return nil }
        return RemoteMessage(id: id, text: row["text"] as? String ?? "", fromMe: row["fromMe"] as? Bool ?? false,
                            sender: row["sender"] as? String ?? "", read: row["read"] as? Bool ?? false,
                            senderID: row["senderID"] as? String ?? "", chatGuid: row["chatGuid"] as? String ?? "",
                            timestamp: row["timestamp"] as? Double ?? 0,
                            images: (row["images"] as? [String] ?? []).compactMap { Data(base64Encoded: $0) },
                            tapbacks: (row["tapbacks"] as? [[String: Any]] ?? []).compactMap { value in
                                guard let id = value["id"] as? String, let emoji = value["emoji"] as? String else { return nil }
                                return RemoteTapback(id: id, emoji: emoji, sender: value["sender"] as? String ?? "")
                            },
                            include: row["include"] as? Bool ?? true, contextText: row["contextText"] as? String ?? row["text"] as? String ?? "")
    }
    private func errorMessage(_ error: Error) { self.error = error.localizedDescription }
}

private extension URL {
    func appending(query: String?) -> URL {
        guard let query, var parts = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        parts.percentEncodedQuery = query
        return parts.url ?? self
    }
}

struct RemoteRootView: View {
    @StateObject private var model = RemoteModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TabView {
            conversations.tabItem { Label("Messages", systemImage: "message.fill") }
            assistant.tabItem { Label("Assistant", systemImage: "sparkles") }
            search.tabItem { Label("Search", systemImage: "magnifyingglass") }
            analyticsView.tabItem { Label("Activity", systemImage: "chart.bar") }
            settingsView.tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .alert("Remote error", isPresented: Binding(get: { !model.error.isEmpty }, set: { if !$0 { model.error = "" } })) {
            Button("OK") { model.error = "" }
        } message: { Text(model.error) }
        .task { await model.startExchangeNotifications() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.refreshNotificationPermission() } }
        }
    }

    private var conversations: some View {
        NavigationStack {
            List(model.chats) { chat in
                NavigationLink(value: chat) {
                    HStack(spacing: 12) {
                        Avatar(name: chat.name)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(chat.name).font(.headline); Spacer(); Text("iMessage").font(.caption2).foregroundStyle(.secondary) }
                            Text(chat.preview.isEmpty ? " " : chat.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .listStyle(.plain)
            .navigationTitle("Messages")
            .navigationDestination(for: RemoteChat.self) { chat in RemoteConversationView(model: model, chat: chat) }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { Task { await model.loadChats() } } label: { Image(systemName: "square.and.pencil") } } }
            .overlay { if model.chats.isEmpty { RemoteEmptyState(title: "No conversations", subtitle: model.status, icon: "message") } }
            .refreshable { await model.loadChats() }
        }
    }

    private var assistant: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    if !model.assistantReply.isEmpty {
                        HStack { Text(model.assistantReply).foregroundStyle(.white).padding(14).background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18)); Spacer(minLength: 48) }.padding()
                    } else {
                        RemoteEmptyState(title: "Ask rcGPT", subtitle: "Preview a response using the Mac’s assistant.", icon: "sparkles")
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Message", text: $model.assistantPrompt, axis: .vertical).lineLimit(1...5).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                    Button { Task { await model.generateReply() } } label: { Image(systemName: "arrow.up").fontWeight(.bold).foregroundStyle(.white).padding(11).background(Color.green, in: Circle()) }
                }.padding()
            }.navigationTitle("Assistant")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Picker("Personality", selection: $model.assistantPersonality) {
                            ForEach(assistantPersonalities, id: \.self) { name in Text(name).tag(name) }
                        }
                        .pickerStyle(.menu)
                    }
                }
                .task { await model.loadSettings() }
        }
    }

    private var assistantPersonalities: [String] {
        let names = (model.settings["personalities"] as? [[String: Any]] ?? [])
            .compactMap { $0["id"] as? String }
        return names.isEmpty ? ["rcgpt"] : names
    }

    private var search: some View {
        NavigationStack {
            List {
                Section { TextField("Search messages", text: $model.searchText).onSubmit { Task { await model.search() } }
                    Button("Search recent messages") { Task { await model.search() } }
                    Text(model.searchStatus).font(.caption).foregroundStyle(.secondary) }
                Section("Results") {
                    if !model.searchResults.isEmpty {
                        ShareLink(item: model.searchResults.map { ($0.fromMe ? "You" : $0.sender) + ": " + $0.text }.joined(separator: "\n")) {
                            Label("Export search results", systemImage: "square.and.arrow.up")
                        }
                    }
                    ForEach(model.searchResults) { message in
                        Button {
                            if let chat = model.chats.first(where: { $0.guid == message.chatGuid }) { Task { await model.open(chat) } }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack { Text(message.fromMe ? "You" : (message.sender.isEmpty ? message.chatGuid : message.sender)).font(.caption.weight(.semibold)); Spacer(); Text(message.chatGuid).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                                Text(message.text).font(.body).foregroundStyle(.primary)
                            }.padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain).contextMenu {
                            Toggle("Include in AI context", isOn: Binding(get: { message.include }, set: { value in Task { await model.updateContext(message: message, include: value) } }))
                            if !message.senderID.isEmpty {
                                Button("Blacklist sender") {
                                    Task { _ = try? await model.request("/blacklist", method: "POST", body: ["id": message.senderID, "blocked": true, "reason": ""]); await model.loadAnalytics() }
                                }
                            }
                        }
                    }
                }
            }.navigationTitle("Search")
        }
    }

    private var analyticsView: some View {
        NavigationStack {
            List {
                LabeledContent("Messages sampled", value: "\(model.analytics["sampled"] as? Int ?? 0)")
                LabeledContent("People engaging", value: "\(model.analytics["people"] as? Int ?? 0)")
                LabeledContent("Blocked users and chats", value: "\(model.analytics["blacklisted"] as? Int ?? 0)")
                Section("Most active senders") {
                    ForEach(Array((model.analytics["senders"] as? [[String: String]] ?? []).enumerated()), id: \.offset) { _, row in
                        LabeledContent(row["name"] ?? "", value: row["count"] ?? "0")
                    }
                }
                Section("Busiest conversations") {
                    ForEach(Array((model.analytics["conversations"] as? [[String: String]] ?? []).enumerated()), id: \.offset) { _, row in
                        LabeledContent(row["name"] ?? "", value: row["count"] ?? "0")
                    }
                }
                Section("Blacklist and temporary blocks") {
                    ForEach(Array((model.analytics["blocked"] as? [[String: String]] ?? []).enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading) {
                            Text(item["id"] ?? "").font(.headline)
                            if !(item["reason"] ?? "").isEmpty { Text(item["reason"] ?? "").font(.caption).foregroundStyle(.secondary) }
                            if !(item["expiry"] ?? "").isEmpty { Text("Until " + (item["expiry"] ?? "")).font(.caption2).foregroundStyle(.secondary) }
                            Button("Unblock") { Task { _ = try? await model.request("/blacklist", method: "POST", body: ["id": item["id"] ?? "", "blocked": false, "removeTemporary": true]); await model.loadAnalytics() } }
                        }
                    }
                }
            }.navigationTitle("Activity").toolbar { ToolbarItem(placement: .topBarTrailing) { Button { Task { await model.loadAnalytics() } } label: { Image(systemName: "arrow.clockwise") } } }
                .task { await model.loadAnalytics() }
        }
    }

    private var settingsView: some View {
        NavigationStack {
            Form {
                Section("Mac connection") {
                    TextField("https://your-mac.ts.net", text: $model.endpoint).textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                    SecureField("Access token", text: $model.token)
                    Button("Connect") { Task { await model.connect(); await model.loadSettings() } }
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                }
                Section("Exchange notifications") {
                    LabeledContent("Permission", value: model.notificationPermissionStatus)
                    Text(model.pushRegistrationStatus).font(.caption).foregroundStyle(.secondary)
                    Text(model.macPushStatus).font(.caption).foregroundStyle(.secondary)
                    Button(model.notificationPermissionStatus == "Disabled in iPhone Settings" ? "Open Notification Settings" : "Enable notifications") {
                        Task { await model.enableExchangeNotifications() }
                    }
                    Text("Get an alert when someone messages and when rcGPT replies. If permission was denied earlier, enable it on the next screen.")
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Apple Developer Team", value: model.settings["apnsTeamID"] as? String ?? "Not configured")
                    LabeledContent("APNs key ID", value: model.settings["apnsKeyID"] as? String ?? "Not configured")
                }
                
                Section("Automation") {
                    Toggle("Automation enabled", isOn: Binding(get: { model.enabled }, set: { value in Task { await model.setControl("enabled", value) } }))
                    Toggle("Keep Mac awake", isOn: Binding(get: { model.keepAwake }, set: { value in Task { await model.setControl("keepAwake", value) } }))
                    Toggle("Send read receipts", isOn: settingToggle("sendReadReceipts"))
                    Toggle("Open Mac app at login", isOn: settingToggle("startAtLogin"))
                }
                Section("BlueBubbles connection") {
                    TextField("Server URL", text: settingString("serverURL")).textInputAutocapitalization(.never).keyboardType(.URL)
                    SecureField("Set BlueBubbles password", text: settingString("password"))
                    TextField("Webhook port", text: settingString("webhookPort")).keyboardType(.numberPad)
                    Button("Test BlueBubbles server") { Task { _ = try? await model.request("/test-server", method: "POST"); try? await Task.sleep(for: .seconds(2)); await model.connect() } }
                }
                Section("Group chat controls") {
                    Text("Phone numbers listed here are automatically removed from new group chats.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: settingString("autoLeaveGroupParticipantsText"))
                        .frame(minHeight: 80).overlay(alignment: .topLeading) {
                            if settingString("autoLeaveGroupParticipantsText").wrappedValue.isEmpty {
                                Text("One phone number per line").foregroundStyle(.tertiary).padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                            }
                        }
                    Toggle("Add an emphasize Tapback when a reply is blocked by Apple’s guardrails", isOn: settingToggle("enableGuardrailTapbacks"))
                    TextEditor(text: settingString("afmGuardrailMessage")).frame(minHeight: 70)
                    Text("Group blocklist").font(.headline)
                    let blockedGroups = Set(model.settings["groupChatBlocklist"] as? [String] ?? [])
                    ForEach(model.chats.filter(\.isGroup)) { chat in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(chat.name)
                                Text(chat.guid).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button(blockedGroups.contains(chat.guid) ? "Unblock" : "Block and leave") {
                                Task { await model.setGroupBlocked(chat.guid, blocked: !blockedGroups.contains(chat.guid)) }
                            }
                        }
                    }
                    if model.chats.filter(\.isGroup).isEmpty {
                        Text("Connect and load chats to manage the group blocklist.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Personalities") {
                    Text("Edit each personality as JSON with id and instructions fields.").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: settingString("personalitiesJSON"))
                        .font(.system(.caption, design: .monospaced)).frame(minHeight: 130)
                }
                Section("Assistant prompt") {
                    TextEditor(text: settingString("systemPrompt")).frame(minHeight: 180)
                }
                Section("Moderation messages") {
                    TextField("Welcome message", text: settingString("welcomeMessage"), axis: .vertical).lineLimit(2...6)
                    TextField("Command welcome message", text: settingString("commandWelcomeMessage"), axis: .vertical).lineLimit(2...6)
                    TextField("Group chat command guide", text: settingString("groupCommandGuideMessage"), axis: .vertical).lineLimit(2...6)
                    TextField("Appeal & remote-command phone number", text: settingString("appealPhoneNumber"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.phonePad)
                    Text("Used at {phoneNumber} in default messages and to authorize !lock and !sleep.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Permanent blacklist notice", text: settingString("permanentBlacklistMessage"), axis: .vertical).lineLimit(2...4)
                    TextField("Manual blacklist notice ({reason})", text: settingString("blacklistMessage"), axis: .vertical).lineLimit(2...4)
                    TextField("Temporary ban notice ({expiry})", text: settingString("temporaryBlacklistMessage"), axis: .vertical).lineLimit(2...4)
                    TextField("First filter violation notice", text: settingString("firstFilterViolationMessage"), axis: .vertical).lineLimit(2...4)
                    TextField("Repeat violation notice", text: settingString("repeatFilterViolationMessage"), axis: .vertical).lineLimit(2...4)
                    TextEditor(text: settingString("filterTerms")).frame(minHeight: 130)
                    Button("Restore moderation defaults", role: .destructive) { Task { _ = try? await model.request("/moderation/defaults", method: "POST"); await model.loadSettings() } }
                }
                Section("People and one-to-one blacklist") {
                    Text("Enter one phone number, email, or chat ID per line.").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: settingString("blacklistedChatsText")).frame(minHeight: 90)
                }
                Button("Save Mac settings") {
                    var values = model.settings
                    if let json = values["personalitiesJSON"] as? String, let data = json.data(using: .utf8),
                       let personalities = try? JSONSerialization.jsonObject(with: data) { values["personalities"] = personalities }
                    values["autoLeaveGroupParticipants"] = Self.settingLines(values["autoLeaveGroupParticipantsText"] as? String
                        ?? (values["autoLeaveGroupParticipants"] as? [String] ?? []).joined(separator: "\n"))
                    values["blacklistedChats"] = Self.settingLines(values["blacklistedChatsText"] as? String
                        ?? (values["blacklistedChats"] as? [String] ?? []).joined(separator: "\n"))
                    if let port = values["webhookPort"] as? String { values["webhookPort"] = Int(port) ?? 8000 }
                    Task { await model.saveSettings(values) }
                }
            }.navigationTitle("Settings").task { await model.loadSettings() }
        }
    }

    private func settingToggle(_ key: String) -> Binding<Bool> {
        Binding(get: { model.settings[key] as? Bool ?? false }, set: { model.settings[key] = $0 })
    }
    private func settingString(_ key: String) -> Binding<String> {
        Binding(get: {
            if key == "personalitiesJSON", let personalities = model.settings["personalities"],
               let data = try? JSONSerialization.data(withJSONObject: personalities, options: [.prettyPrinted, .sortedKeys]) {
                return String(data: data, encoding: .utf8) ?? "[]"
            }
            if key == "autoLeaveGroupParticipantsText" {
                return (model.settings["autoLeaveGroupParticipants"] as? [String] ?? []).joined(separator: "\n")
            }
            if key == "blacklistedChatsText" {
                return (model.settings["blacklistedChats"] as? [String] ?? []).joined(separator: "\n")
            }
            if key == "password" { return "" }
            if let string = model.settings[key] as? String { return string }
            if let number = model.settings[key] as? Int { return String(number) }
            return ""
        }, set: { model.settings[key] = $0 })
    }

    private static func settingLines(_ text: String) -> [String] {
        Array(Set(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
    }
}

struct RemoteConversationView: View {
    @ObservedObject var model: RemoteModel
    let chat: RemoteChat
    @StateObject private var ui = ConversationUIState()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.messages) { message in
                                HStack {
                                    if message.fromMe { Spacer(minLength: 54) }
                                    VStack(alignment: .leading, spacing: 4) {
                                        if !message.text.isEmpty { Text(message.text).font(.body) }
                                        ForEach(Array(message.images.enumerated()), id: \.offset) { _, data in
                                            if let image = UIImage(data: data) {
                                                Button { ui.selectedImage = RemoteImageSelection(data: data) } label: {
                                                    Image(uiImage: image).resizable().scaledToFit()
                                                        .frame(maxWidth: 250, maxHeight: 260)
                                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                                }.buttonStyle(.plain)
                                            }
                                        }
                                        if !message.tapbacks.isEmpty {
                                            HStack(spacing: 5) {
                                                ForEach(message.tapbacks) { tapback in
                                                    Text(tapback.emoji).font(.caption).padding(.horizontal, 7).padding(.vertical, 4)
                                                        .background(.thinMaterial, in: Capsule())
                                                        .help(tapback.sender.isEmpty ? "Tapback" : "Tapback from \(tapback.sender)")
                                                }
                                            }
                                        }
                                        if message.fromMe && message.read { Text("Read").font(.caption2).foregroundStyle(.white.opacity(0.75)).frame(maxWidth: .infinity, alignment: .trailing) }
                                        if message.timestamp > 0 {
                                            Text(Self.messageTime(message.timestamp))
                                                .font(.caption2)
                                                .foregroundStyle(message.fromMe ? .white.opacity(0.75) : .secondary)
                                                .frame(maxWidth: .infinity, alignment: message.fromMe ? .trailing : .leading)
                                        }
                                    }
                                    .padding(.horizontal, 13).padding(.vertical, 9)
                                    .foregroundStyle(message.fromMe ? .white : .primary)
                                    .background(message.fromMe ? Color.accentColor : Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 19))
                                    .contextMenu {
                                        Toggle("Include in AI context", isOn: Binding(get: { message.include }, set: { value in Task { await model.updateContext(message: message, include: value) } }))
                                        Button("Edit AI context") { ui.editingMessage = message; ui.contextDraft = message.contextText; ui.showEditContext = true }
                                    }
                                    if !message.fromMe { Spacer(minLength: 54) }
                                }.id(message.id)
                            }
                            if model.messages.isEmpty {
                                Text(model.conversationStatus.isEmpty ? "Loading messages…" : model.conversationStatus)
                                    .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 28)
                            }
                        }.padding(.horizontal, 12).padding(.vertical, 16)
                    }.background(Color(uiColor: .systemBackground))
                        .onChange(of: model.messages.count) { _ in if let last = model.messages.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                if !model.imageRequestStatus.isEmpty {
                    Text(model.imageRequestStatus).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 6)
                }
                HStack(spacing: 8) {
                    Menu {
                        Toggle("Prefix as manual / non-AI", isOn: $ui.prefix)
                        Button("Ask assistant for a reply") { model.assistantPrompt = ""; ui.showAssistantReply = true }
                        Button("Generate and send image") { ui.showImageSheet = true }
                        Button(chat.blocked ? "Unblock conversation" : "Blacklist conversation") { ui.showBlacklist = true }
                        Button("Reset AI context") { Task { await model.resetContext() } }
                        Button("Refresh conversation") { Task { await model.open(chat) } }
                    } label: { Image(systemName: "plus").font(.system(size: 18, weight: .medium)).frame(width: 34, height: 34).background(Color(uiColor: .secondarySystemBackground), in: Circle()) }
                    TextField("iMessage", text: $model.draft, axis: .vertical).lineLimit(1...5)
                        .padding(.horizontal, 13).padding(.vertical, 9).background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                    Button { let text = model.draft; model.draft = ""; Task { await model.send(text, prefix: ui.prefix) } } label: {
                        Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(.white).frame(width: 32, height: 32).background(model.draft.isEmpty ? Color.gray : Color.accentColor, in: Circle())
                    }.disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(.horizontal, 10).padding(.vertical, 8).background(.regularMaterial)
            }
            .navigationTitle(chat.name).navigationBarTitleDisplayMode(.inline).navigationBarBackButtonHidden(true)
            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                let horizontal = value.translation.width
                guard horizontal > 90, horizontal > abs(value.translation.height) * 1.4 else { return }
                dismiss()
            })
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down").fontWeight(.semibold) }
                        .accessibilityLabel("Minimize conversation")
                }
                ToolbarItem(placement: .topBarTrailing) { Button { Task { await model.open(chat) } } label: { Image(systemName: "arrow.clockwise") } }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: model.messages.map { ($0.fromMe ? "You" : chat.name) + ": " + $0.text }.joined(separator: "\n")) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .task { await model.open(chat) }
            .sheet(isPresented: $ui.showImageSheet) {
                NavigationStack { Form { TextField("Describe the image", text: $ui.imagePrompt, axis: .vertical).lineLimit(3...7)
                    Button(ui.generatingImage ? "Sending…" : "Generate and send") { Task { ui.generatingImage = true; await model.generateImage(ui.imagePrompt); ui.generatingImage = false; ui.showImageSheet = false } }.disabled(ui.imagePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ui.generatingImage) }
                    .navigationTitle("Image").toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { ui.showImageSheet = false } } }
                }
            }
            .sheet(item: $ui.selectedImage) { selection in
                NavigationStack {
                    Group {
                        if let image = UIImage(data: selection.data) {
                            Image(uiImage: image).resizable().scaledToFit().padding()
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
                                Text("Image unavailable").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .navigationTitle("Image")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { ui.selectedImage = nil } } }
                }
            }
            .sheet(isPresented: $ui.showAssistantReply) {
                NavigationStack { VStack(spacing: 12) {
                    TextField("What should rcGPT reply to?", text: $model.assistantPrompt, axis: .vertical).textFieldStyle(.roundedBorder).padding()
                    Button("Generate reply") { Task { await model.generateReply(); ui.replyDraft = model.assistantReply } }.buttonStyle(.borderedProminent)
                    TextEditor(text: $ui.replyDraft).padding(8).overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary)).padding(.horizontal)
                    Button("Send in this conversation") { Task { await model.send(ui.replyDraft, prefix: false); ui.showAssistantReply = false } }.buttonStyle(.borderedProminent).disabled(ui.replyDraft.isEmpty)
                    Spacer()
                }.navigationTitle("Assistant reply").toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { ui.showAssistantReply = false } } } }
            }
            .alert(chat.blocked ? "Unblock conversation?" : "Blacklist conversation?", isPresented: $ui.showBlacklist) {
                if !chat.blocked { TextField("Reason", text: $ui.blacklistReason) }
                Button("Cancel", role: .cancel) {}
                Button(chat.blocked ? "Unblock" : "Blacklist", role: chat.blocked ? nil : .destructive) { Task { await model.blacklist(chat, reason: ui.blacklistReason) } }
            }
            .alert("Edit AI context", isPresented: $ui.showEditContext) {
                TextField("Message context", text: $ui.contextDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") { if let editingMessage = ui.editingMessage { Task { await model.editContext(message: editingMessage, text: ui.contextDraft) } } }
            } message: { Text("This changes the text the assistant uses as conversation context.") }
    }

    private static func messageTime(_ timestamp: Double) -> String {
        // BlueBubbles dates are commonly Unix milliseconds; tolerate seconds too.
        let seconds = timestamp > 10_000_000_000 ? timestamp / 1_000 : timestamp
        return Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .shortened)
    }
}

@MainActor
final class ConversationUIState: ObservableObject {
    @Published var prefix = true
    @Published var imagePrompt = ""
    @Published var showImageSheet = false
    @Published var generatingImage = false
    @Published var replyDraft = ""
    @Published var showAssistantReply = false
    @Published var blacklistReason = ""
    @Published var showBlacklist = false
    @Published var editingMessage: RemoteMessage?
    @Published var contextDraft = ""
    @Published var showEditContext = false
    @Published var selectedImage: RemoteImageSelection?
}

struct Avatar: View {
    let name: String
    var body: some View {
        Circle().fill(Color.green.opacity(0.17)).frame(width: 42, height: 42)
            .overlay(Text(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()).font(.headline).foregroundStyle(.green))
    }
}

struct RemoteEmptyState: View {
    let title: String
    let subtitle: String
    let icon: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 34)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
