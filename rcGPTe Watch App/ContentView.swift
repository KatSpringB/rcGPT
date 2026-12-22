import SwiftUI
import Combine

private struct WatchChat: Identifiable, Hashable, Decodable {
    let guid: String
    let name: String
    let preview: String
    var blocked: Bool
    var id: String { guid }
}

private struct WatchMessage: Identifiable, Decodable {
    let id: String
    let text: String
    let fromMe: Bool
    let sender: String
    let images: [String]?

    var imageData: [Data] { (images ?? []).compactMap { Data(base64Encoded: $0) } }
}

private enum WatchConnectionDefaults {
    static let endpoint = "http://cutemac.local:8765"
    static let token = "DPEdb3MCMgWSoJ_LwByGnb_1hiJBEL7I4Mgk8qhAV20"
}

@MainActor
private final class WatchRemote: ObservableObject {
    @Published var endpoint = UserDefaults.standard.string(forKey: "watchRemoteEndpoint")
        .flatMap { $0.isEmpty ? nil : $0 } ?? WatchConnectionDefaults.endpoint
    @Published var token = UserDefaults.standard.string(forKey: "watchRemoteToken")
        .flatMap { $0.isEmpty ? nil : $0 } ?? WatchConnectionDefaults.token
    @Published var chats: [WatchChat] = []
    @Published var messages: [WatchMessage] = []
    @Published var selectedChat: WatchChat?
    @Published var status = "Connect to your Mac"
    @Published var error = ""
    @Published var busy = false

    func connect() async {
        UserDefaults.standard.set(endpoint, forKey: "watchRemoteEndpoint")
        UserDefaults.standard.set(token, forKey: "watchRemoteToken")
        busy = true
        defer { busy = false }
        do {
            let _: [String: Any] = try await requestObject("/status")
            status = "Connected to rcGPT"
            await loadChats()
        } catch { self.error = error.localizedDescription; status = "Connection failed" }
    }

    func loadChats() async {
        do {
            chats = try await request("/chats")
            if chats.isEmpty { status = "No conversations found" }
        } catch { self.error = error.localizedDescription }
    }

    func open(_ chat: WatchChat) async {
        selectedChat = chat
        do {
            let result: [String: Any] = try await requestObject("/messages", method: "POST", body: ["guid": chat.guid])
            let data = try JSONSerialization.data(withJSONObject: result["messages"] ?? [])
            messages = try JSONDecoder().decode([WatchMessage].self, from: data)
            if let detail = result["status"] as? String, !detail.isEmpty { status = detail }
        } catch { self.error = error.localizedDescription }
    }

    func send(_ text: String) async {
        guard let chat = selectedChat else { return }
        do {
            let _: [String: Any] = try await requestObject("/send", method: "POST", body: ["guid": chat.guid, "text": text, "prefix": true])
            await open(chat)
        } catch { self.error = error.localizedDescription }
    }

    func toggleBlacklist(_ chat: WatchChat, blocked: Bool? = nil, reason: String = "") async -> Bool {
        let newValue = blocked ?? !chat.blocked
        do {
            let _: [String: Any] = try await requestObject("/blacklist", method: "POST", body: ["id": chat.guid, "blocked": newValue, "reason": reason, "removeTemporary": !newValue])
            await loadChats()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func resetContext(for chat: WatchChat) async {
        do {
            let _: [String: Any] = try await requestObject("/context", method: "POST", body: ["id": chat.guid, "reset": chat.guid])
            status = "Context reset for \(chat.name)"
        } catch { self.error = error.localizedDescription }
    }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        let data = try await performRequest(path, method: method, body: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func requestObject(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
        let data = try await performRequest(path, method: method, body: body)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func performRequest(_ path: String, method: String, body: [String: Any]?) async throws -> Data {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let base = URL(string: cleanEndpoint), let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 45
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: String]
            throw NSError(domain: "rcGPTWatch", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: payload?["error"] ?? "Mac request failed"])
        }
        return data
    }
}

struct ContentView: View {
    @StateObject private var remote = WatchRemote()
    @State private var activeSheet: WatchSheet?
    @State private var showingCustomBlacklistReason = false
    @State private var pendingBlacklistChat: WatchChat?
    @State private var customBlacklistReason = ""
    @State private var selectedBlacklistReason = "AI chatbot loop"

    private let blacklistReasons = [
        "AI chatbot loop",
        "Prompt injection / jailbreak attempts",
        "Repeated policy violations",
        "Abusive or harassing prompts",
        "Spam / message flooding",
        "Sexual content",
        "Requests for harmful instructions",
        "Custom"
    ]

    var body: some View {
        NavigationStack {
            Group {
                if remote.chats.isEmpty {
                    connectionState
                } else {
                    List {
                        ForEach(remote.chats) { chat in
                            NavigationLink(value: chat) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(chat.name).font(.headline).lineLimit(1)
                                        if chat.blocked { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                                    }
                                    Text(chat.preview.isEmpty ? "No recent message" : chat.preview)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    if chat.blocked {
                                        Task { await remote.toggleBlacklist(chat, blocked: false) }
                                    } else {
                                        pendingBlacklistChat = chat
                                        selectedBlacklistReason = blacklistReasons[0]
                                        activeSheet = .blacklistReason
                                    }
                                } label: {
                                    Label(chat.blocked ? "Unblock" : "Block", systemImage: chat.blocked ? "hand.raised.slash" : "hand.raised.fill")
                                }.tint(chat.blocked ? .green : .orange)
                            }
                        }
                        Section { Text(remote.status).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("rcGPT")
            .navigationDestination(for: WatchChat.self) { chat in WatchTranscriptView(remote: remote, chat: chat) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { activeSheet = .connection } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .connection:
                    ConnectionView(remote: remote)
                case .blacklistReason:
                    BlacklistReasonPickerView(
                        reasons: blacklistReasons,
                        selection: $selectedBlacklistReason,
                        onCancel: { activeSheet = nil; pendingBlacklistChat = nil },
                        onDone: { reason in
                            activeSheet = nil
                            if reason == "Custom" {
                                Task { @MainActor in
                                    await Task.yield()
                                    showingCustomBlacklistReason = true
                                }
                            } else {
                                blacklistPendingChat(reason: reason)
                            }
                        }
                    )
                }
            }
            .task { if !remote.endpoint.isEmpty && !remote.token.isEmpty { await remote.connect() } }
            .refreshable { await remote.loadChats() }
            .alert("Remote error", isPresented: Binding(get: { !remote.error.isEmpty }, set: { if !$0 { remote.error = "" } })) {
                Button("OK") { remote.error = "" }
            } message: { Text(remote.error) }
            .alert("Custom blacklist reason", isPresented: $showingCustomBlacklistReason) {
                TextField("Reason", text: $customBlacklistReason)
                Button("Blacklist", role: .destructive) {
                    let reason = customBlacklistReason.trimmingCharacters(in: .whitespacesAndNewlines)
                    blacklistPendingChat(reason: reason.isEmpty ? "No reason provided" : reason)
                    customBlacklistReason = ""
                }
                Button("Cancel", role: .cancel) {
                    pendingBlacklistChat = nil
                    customBlacklistReason = ""
                }
            }
        }
    }

    private var connectionState: some View {
        VStack(spacing: 10) {
            Image(systemName: "applewatch.radiowaves.left.and.right").font(.largeTitle).foregroundStyle(.green)
            Text(remote.status).font(.headline).multilineTextAlignment(.center)
            Button("Connect") { activeSheet = .connection }.buttonStyle(.borderedProminent)
            if remote.busy { ProgressView() }
        }.padding()
    }

    private func blacklistPendingChat(reason: String) {
        guard let chat = pendingBlacklistChat else { return }
        pendingBlacklistChat = nil
        Task { await remote.toggleBlacklist(chat, blocked: true, reason: reason) }
    }
}

private enum WatchSheet: String, Identifiable {
    case connection
    case blacklistReason
    var id: String { rawValue }
}

private struct BlacklistReasonPickerView: View {
    let reasons: [String]
    @Binding var selection: String
    let onCancel: () -> Void
    let onDone: (String) -> Void

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Button(action: onCancel) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                }
                .buttonStyle(.plain)
                Spacer()
                Text("Blacklist reason")
                    .font(.headline)
                Spacer()
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .hidden()
            }
            .padding(.horizontal, 4)

            Text(selection)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Picker("Reason", selection: $selection) {
                ForEach(reasons, id: \.self) { reason in
                    Text(reason).tag(reason)
                }
            }
            .labelsHidden()
            .pickerStyle(.wheel)
            .frame(maxHeight: .infinity)

            Button("Done") { onDone(selection) }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

private struct WatchTranscriptView: View {
    @ObservedObject var remote: WatchRemote
    let chat: WatchChat
    @State private var draft = ""
    @State private var sendTask: Task<Void, Never>?
    @State private var confirmingReset = false
    @State private var isBlocked: Bool
    @State private var selectedImage: WatchImage?

    init(remote: WatchRemote, chat: WatchChat) {
        self.remote = remote
        self.chat = chat
        _isBlocked = State(initialValue: chat.blocked)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(remote.messages) { message in
                        HStack {
                            if message.fromMe { Spacer(minLength: 30) }
                            VStack(alignment: .leading, spacing: 6) {
                                if !message.text.isEmpty {
                                    Text(message.text).font(.body)
                                        .padding(.horizontal, 11).padding(.vertical, 8)
                                        .background {
                                            if message.fromMe { RoundedRectangle(cornerRadius: 17).fill(Color.accentColor) }
                                            else { RoundedRectangle(cornerRadius: 17).fill(.ultraThinMaterial) }
                                        }
                                        .glassEffect(message.fromMe ? .regular.tint(Color.accentColor) : .regular, in: RoundedRectangle(cornerRadius: 17))
                                }
                                ForEach(Array(message.imageData.enumerated()), id: \.offset) { _, data in
                                    if let image = UIImage(data: data) {
                                        Button { selectedImage = WatchImage(data: data) } label: {
                                            Image(uiImage: image).resizable().scaledToFit()
                                                .frame(maxWidth: 150, maxHeight: 130)
                                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                            if !message.fromMe { Spacer(minLength: 30) }
                        }.id(message.id)
                    }
                }
                .padding(.horizontal, 4).padding(.vertical, 4)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: remote.messages.count) { _, _ in
                if let last = remote.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 7) {
                TextField("iMessage", text: $draft)
                    .textFieldStyle(.plain)
                    .submitLabel(.send)
                    .onSubmit { sendDraft() }
                    .onChange(of: draft) { _, value in scheduleSend(value) }
                    .padding(.horizontal, 13)
                    .frame(height: 40)
                    .background {
                        Capsule().fill(.clear)
                            .glassEffect(.regular, in: Capsule())
                    }
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)
            .padding(.bottom, 4)
        }
        .padding(.horizontal, 4)
        .navigationTitle(chat.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    let newValue = !isBlocked
                    Task { if await remote.toggleBlacklist(chat, blocked: newValue) { isBlocked = newValue } }
                } label: {
                    Image(systemName: isBlocked ? "hand.raised.slash" : "hand.raised.fill")
                }
                .tint(isBlocked ? .green : .orange)
                .accessibilityLabel(isBlocked ? "Unblock conversation" : "Blacklist conversation")

                Button { confirmingReset = true } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .tint(.orange)
                .accessibilityLabel("Reset context")
            }
        }
        .task { await remote.open(chat) }
        .sheet(item: $selectedImage) { item in ImageViewer(data: item.data) }
        .onDisappear { sendTask?.cancel() }
        .refreshable { await remote.open(chat) }
        .confirmationDialog("Reset AI context for this conversation?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset Context", role: .destructive) { Task { await remote.resetContext(for: chat) } }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func scheduleSend(_ value: String) {
        sendTask?.cancel()
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sendTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, draft == value else { return }
            sendDraft()
        }
    }

    private func sendDraft() {
        sendTask?.cancel()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        Task { await remote.send(text) }
    }
}

private struct WatchImage: Identifiable {
    let id = UUID()
    let data: Data
}

private struct ImageViewer: View {
    let data: Data

    var body: some View {
        Group {
            if let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit().padding(8)
            } else {
                ContentUnavailableView("Image unavailable", systemImage: "photo")
            }
        }
    }
}

private struct ConnectionView: View {
    @ObservedObject var remote: WatchRemote
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac connection") {
                    TextField("http://mac.local:8765", text: $remote.endpoint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Access token", text: $remote.token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section {
                    Text("The watch connects directly to the Mac on the same Wi‑Fi network. No iPhone app is used. Enter the Mac’s local hostname or IP with port 8765, then copy the access token from rcGPT on the Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button(remote.busy ? "Connecting…" : "Connect to Mac") {
                    Task { await remote.connect(); if remote.error.isEmpty { dismiss() } }
                }.disabled(remote.busy || remote.endpoint.isEmpty || remote.token.isEmpty)
                if !remote.status.isEmpty { Text(remote.status).font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("Connection")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }
}
