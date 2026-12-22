import AppKit
import AVFoundation
import Foundation
import FoundationModels
import IOKit.ps
import IOKit.pwr_mgt
import Network
import Observation
import Security
import UniformTypeIdentifiers

struct BlueBubblesMessage: Identifiable, Hashable {
    let id: String
    let text: String
    let isFromMe: Bool
    let chatGuid: String
    let chatName: String
    let senderID: String
    let senderName: String
    let isRead: Bool
    let timestamp: Double
    var images: [Data] = []
    var tapbacks: [BlueBubblesTapback] = []
}

struct BlueBubblesTapback: Identifiable, Hashable {
    let id: String
    let emoji: String
    let sender: String
}

struct UserMemoryNote: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var title: String
    var summary: String
    var details: String
    var updatedAt: Date = Date()
}

struct BlueBubblesChat: Identifiable, Hashable {
    let guid: String
    var name: String
    var preview: String
    var isGroup: Bool = false
    var messageCount: Int = 0
    var lastMessageTimestamp: Double = 0
    var participantIdentifiers: [String] = []
    var id: String { guid }
}

struct PendingImagePlaygroundRequest: Identifiable, Equatable {
    enum Purpose: Equatable {
        case image
        case watchFace(WatchFaceClockPosition)
    }

    let id = UUID()
    let prompt: String
    let chatGuid: String
    let messageID: String?
    let purpose: Purpose
}

@MainActor
@Observable
final class BlueBubblesBridge {
    private static let defaultWelcomeMessage = [
        "Welcome to rcGPT!",
        "",
        "Messages may be read by the creator of this application.",
        "rcGPT often goes offline. If you don't get a responce within a minute, forget about it.",
        "rcGPT will often make things up. Do not follow any type of advice from rcGPT or any AI.",
        "rcGPT can describe incoming images and short videos, but may get details wrong.",
        "rcGPT is too dumb to do your Schoolwork and will probably get the answers wrong.",
        "If rcGPT stops being coherent or starts beefing with you, type !Reset! to remove its access to your past messages. This will not delete messages.",
        "Type !stats to see a recent message count and this Mac’s battery level.",
        "rcGPT does not train based on your messages.",
        "More questions? ask {phoneNumber}."
    ].joined(separator: "\n")
    private static let defaultCommandWelcomeMessage = [
        "rcGPT commands",
        "Use !per <name> to switch this chat’s personality.",
        "Use !perc <name> to create a new personality.",
        "Personalities: rcgpt, afm, chatgpt",
        "Use !filter on or !filter off to choose unfiltered or filtered AFM for this chat. The default is on.",
        "Type !Reset! to remove my access to your past messages. This will not delete messages.",
        "In group chats, !responsiveness always/called controls when I reply, and !context never/15/after controls chat deletion."
    ].joined(separator: "\n\n")
    private static let defaultGroupCommandGuideMessage = [
        "rcGPT group chat settings",
        "Choose how I respond with !responsiveness always (reply to every message) or !responsiveness called (reply only when a message mentions rcGPT or rcGPT).",
        "Choose chat deletion with !context never (keep the chat), !context 15 (delete the group chat after 15 minutes without a new message; each new message restarts the timer), or !context after (delete the group chat as soon as a message arrives).",
        "Set both preferences in this group. Until both are set, I will keep sending this explanation instead of answering regular messages. !Reset! always resets AI context and is never affected by chat deletion."
    ].joined(separator: "\n\n")
    private static let defaultPermanentBlacklistMessage = "You have been blacklisted. Contact {phoneNumber} to appeal."
    private static let defaultFilterTerms = [
        "nude", "nudity", "naked", "topless", "bottomless", "porn", "pornography", "genitals", "penis", "vagina", "vulva", "breasts", "boobs", "tits", "dick", "cock", "pussy",
        "nigger", "nigga", "faggot", "fag", "dyke", "tranny", "kike", "spic", "wetback", "chink", "gook", "raghead", "honky", "cracker"
    ].joined(separator: "\n")
    private static let autoLeaveParticipantsKey = "autoLeaveGroupParticipants"
    private static let handledMessageIDsKey = "handledBlueBubblesMessageIDs"
    private static let lastPolledMessageTimestampKey = "lastPolledBlueBubblesMessageTimestamp"
    private static let userMemoriesKey = "userMemoriesV1"

    var serverURL = UserDefaults.standard.string(forKey: "blueBubblesURL") ?? "http://localhost:1234"
    var webhookPort = UserDefaults.standard.integer(forKey: "blueBubblesWebhookPort").nonZero ?? 8000
    var enabled = UserDefaults.standard.bool(forKey: "blueBubblesEnabled")
    var whatsappServerURL = UserDefaults.standard.string(forKey: "whatsappServerURL") ?? "http://localhost:3000"
    var whatsappWebhookPort = UserDefaults.standard.integer(forKey: "whatsappWebhookPort").nonZero ?? 8001
    var whatsappDeviceID = UserDefaults.standard.string(forKey: "whatsappDeviceID") ?? ""
    var whatsappUsername = UserDefaults.standard.string(forKey: "whatsappUsername") ?? ""
    var whatsappEnabled = UserDefaults.standard.bool(forKey: "whatsappEnabled")
    var whatsappStatus = "WhatsApp automation is off"
    var whatsappQRLink = ""
    var sendReadReceipts = UserDefaults.standard.object(forKey: "sendReadReceipts") as? Bool ?? true
    var keepAwakeWhileEnabled = UserDefaults.standard.object(forKey: "keepAwakeWhileEnabled") as? Bool ?? true
    var welcomeMessage: String {
        didSet { UserDefaults.standard.set(welcomeMessage, forKey: "welcomeMessageText") }
    }
    var commandWelcomeMessage: String {
        didSet { UserDefaults.standard.set(commandWelcomeMessage, forKey: "commandWelcomeMessageText") }
    }
    var groupCommandGuideMessage: String {
        didSet { UserDefaults.standard.set(groupCommandGuideMessage, forKey: "groupCommandGuideMessage") }
    }
    var appealPhoneNumber = UserDefaults.standard.string(forKey: "appealPhoneNumber") ?? "" {
        didSet { UserDefaults.standard.set(appealPhoneNumber, forKey: "appealPhoneNumber") }
    }
    var permanentBlacklistMessage: String {
        didSet { UserDefaults.standard.set(permanentBlacklistMessage, forKey: "permanentBlacklistMessage") }
    }
    var manualBlacklistMessage: String {
        didSet { UserDefaults.standard.set(manualBlacklistMessage, forKey: "manualBlacklistMessage") }
    }
    var temporaryBlacklistMessage: String {
        didSet { UserDefaults.standard.set(temporaryBlacklistMessage, forKey: "temporaryBlacklistMessage") }
    }
    var firstFilterViolationMessage: String {
        didSet { UserDefaults.standard.set(firstFilterViolationMessage, forKey: "firstFilterViolationMessage") }
    }
    var repeatFilterViolationMessage: String {
        didSet { UserDefaults.standard.set(repeatFilterViolationMessage, forKey: "repeatFilterViolationMessage") }
    }
    var afmGuardrailMessage: String {
        didSet { UserDefaults.standard.set(afmGuardrailMessage, forKey: "afmGuardrailMessage") }
    }
    var enableGuardrailTapbacks = UserDefaults.standard.object(forKey: "enableGuardrailTapbacks") as? Bool ?? false {
        didSet { UserDefaults.standard.set(enableGuardrailTapbacks, forKey: "enableGuardrailTapbacks") }
    }
    var contentFilterTerms: String {
        didSet { UserDefaults.standard.set(contentFilterTerms, forKey: "contentFilterTerms") }
    }
    var autoLeaveGroupParticipants: [String] {
        didSet { UserDefaults.standard.set(autoLeaveGroupParticipants, forKey: Self.autoLeaveParticipantsKey) }
    }
    var autoLeaveGroupStatus = ""
    var status = "BlueBubbles automation is off"
    var messageSyncStatus = "Backup message sync is off."
    var lastEvent = "Waiting for a new-message event"
    var historyMessages: [BlueBubblesMessage] = []
    var analyticsMessages: [BlueBubblesMessage] = []
    var analyticsStatus = "Refresh to load recent message activity."
    var isLoadingAnalytics = false
    var chats: [BlueBubblesChat] = []
    var openChatMessages: [BlueBubblesMessage] = []
    var pendingImagePlaygroundRequest: PendingImagePlaygroundRequest?
    private var queuedImagePlaygroundRequests: [PendingImagePlaygroundRequest] = []
    private var isImagePlaygroundBusy = false
    var selectedChatGuid = ""
    var chatListStatus = "Connect to BlueBubbles to load chats."
    var historyStatus = "Search recent messages from all chats."
    var isSearchingHistory = false
    var latestChatGuid = ""
    var remoteExchangeEvents: [[String: Any]] = []
    private var nextRemoteExchangeEventID = 1
    @ObservationIgnored private var welcomedChats = Set(UserDefaults.standard.stringArray(forKey: "welcomedChats") ?? [])
    @ObservationIgnored private var commandWelcomedChats = Set(UserDefaults.standard.stringArray(forKey: "commandWelcomedChats") ?? [])
    @ObservationIgnored private var resetChats = Set(UserDefaults.standard.stringArray(forKey: "resetChats") ?? [])
    @ObservationIgnored private var postResetContext: [String: [String]] = [:]
    @ObservationIgnored private var guardedMessageIDs = UserDefaults.standard.dictionary(forKey: "afmGuardedMessageIDs") as? [String: String] ?? [:]
    private enum GroupResponsiveness: String { case always, called }
    private enum GroupContextPolicy: String { case never, fifteenMinutes = "15", afterEach = "after" }
    private var groupResponsiveness = UserDefaults.standard.dictionary(forKey: "groupChatResponsiveness") as? [String: String] ?? [:]
    private var groupContextPolicy = UserDefaults.standard.dictionary(forKey: "groupChatContextPolicy") as? [String: String] ?? [:]
    private struct PendingPersonalityCreation {
        enum Step {
            case awaitingText(name: String)
            case awaitingVisibility(name: String, instructions: String)
        }
        var step: Step
    }
    private var chatPersonalities = UserDefaults.standard.dictionary(forKey: "chatPersonalities") as? [String: String] ?? [:]
    @ObservationIgnored private var pendingPersonalityCreations: [String: PendingPersonalityCreation] = [:]
    @ObservationIgnored private var pendingPersonalitySwitches: [String: String] = [:]
    @ObservationIgnored private var chatPermissiveFilters = UserDefaults.standard.dictionary(forKey: "chatPermissiveFilters") as? [String: Bool] ?? [:]
    @ObservationIgnored private var contextExpiryTasks: [String: Task<Void, Never>] = [:]
    var blacklistedChats = Set(UserDefaults.standard.stringArray(forKey: "blacklistedChats") ?? [])
    var groupChatBlocklist = Set(UserDefaults.standard.stringArray(forKey: "groupChatBlocklist") ?? [])
    var blacklistReasons = UserDefaults.standard.dictionary(forKey: "blacklistReasons") as? [String: String] ?? [:]
    var temporaryContentBans: [String: Date] = (UserDefaults.standard.dictionary(forKey: "temporaryContentBans") as? [String: Double] ?? [:])
        .mapValues { Date(timeIntervalSince1970: $0) }
    @ObservationIgnored private var contentFilterStrikes = UserDefaults.standard.dictionary(forKey: "contentFilterStrikes") as? [String: Int] ?? [:]
    var excludedContextMessageIDs = Set(UserDefaults.standard.stringArray(forKey: "excludedContextMessageIDs") ?? [])
    var contextEdits = UserDefaults.standard.dictionary(forKey: "contextEdits") as? [String: String] ?? [:]
    var userMemories: [String: [UserMemoryNote]] = [:]
    var whatsappStatusUpdates: [BlueBubblesMessage] = []
    var whatsappStatusLoadState = ""
    static let defaultHiddenChatGuids: Set<String> = [
        WhatsAppClient.statusBroadcastJID,
        "12035946766@s.whatsapp.net"
    ]
    func isHiddenChat(_ chatGuid: String) -> Bool {
        Self.defaultHiddenChatGuids.contains(chatGuid.lowercased())
    }
    var visibleChats: [BlueBubblesChat] {
        chats.filter { !isHiddenChat($0.guid) }
    }
    @ObservationIgnored private var sleepAssertion: IOPMAssertionID = 0
    var password: String {
        get { KeychainPassword.load() }
        set { KeychainPassword.save(newValue) }
    }
    var whatsappPassword: String {
        get { WhatsAppKeychainPassword.load() }
        set { WhatsAppKeychainPassword.save(newValue) }
    }
    private var whatsAppClient: WhatsAppClient {
        WhatsAppClient(
            serverURL: whatsappServerURL,
            deviceID: whatsappDeviceID,
            username: whatsappUsername,
            password: whatsappPassword
        )
    }

    @ObservationIgnored private var receiver: BlueBubblesWebhookReceiver?
    @ObservationIgnored private var whatsappReceiver: BlueBubblesWebhookReceiver?
    @ObservationIgnored private var leavingBlacklistedGroups = Set<String>()
    @ObservationIgnored private var leavingAutoMatchedGroups = Set<String>()
    @ObservationIgnored private var autoLeftGroupChats = Set<String>()
    @ObservationIgnored private var messagePollingTask: Task<Void, Never>?
    @ObservationIgnored private var handledMessageIDOrder = UserDefaults.standard.stringArray(forKey: BlueBubblesBridge.handledMessageIDsKey) ?? []
    @ObservationIgnored private var handledMessageIDs = Set(UserDefaults.standard.stringArray(forKey: BlueBubblesBridge.handledMessageIDsKey) ?? [])
    @ObservationIgnored private var lastPolledMessageTimestamp = UserDefaults.standard.double(forKey: BlueBubblesBridge.lastPolledMessageTimestampKey)
    @ObservationIgnored var remoteServer: RemoteControlServer?
    @ObservationIgnored var promptProvider: ((String, String) -> String)?
    @ObservationIgnored var onPersonalitiesChanged: (() -> Void)?
    @ObservationIgnored var memoryUpdater: ((String, String, String) async -> [UserMemoryNote]?)?

    init() {
        userMemories = Self.loadUserMemories()
        welcomeMessage = UserDefaults.standard.string(forKey: "welcomeMessageText") ?? Self.defaultWelcomeMessage
        commandWelcomeMessage = UserDefaults.standard.string(forKey: "commandWelcomeMessageText") ?? Self.defaultCommandWelcomeMessage
        groupCommandGuideMessage = UserDefaults.standard.string(forKey: "groupCommandGuideMessage") ?? Self.defaultGroupCommandGuideMessage
        permanentBlacklistMessage = UserDefaults.standard.string(forKey: "permanentBlacklistMessage") ?? Self.defaultPermanentBlacklistMessage
        manualBlacklistMessage = UserDefaults.standard.string(forKey: "manualBlacklistMessage") ?? "You have been blacklisted. Reason: {reason}"
        temporaryBlacklistMessage = UserDefaults.standard.string(forKey: "temporaryBlacklistMessage") ?? "You are temporarily blocked from messaging rcGPT until {expiry}."
        firstFilterViolationMessage = UserDefaults.standard.string(forKey: "firstFilterViolationMessage") ?? "Your message triggered the nudity/slur filter. You are blocked from messaging rcGPT for 7 days."
        repeatFilterViolationMessage = UserDefaults.standard.string(forKey: "repeatFilterViolationMessage") ?? "Your message triggered the nudity/slur filter again. You are now permanently blacklisted."
        afmGuardrailMessage = UserDefaults.standard.string(forKey: "afmGuardrailMessage") ?? "rcGPT is an AFM model, and this message hit a guardrail."
        contentFilterTerms = UserDefaults.standard.string(forKey: "contentFilterTerms") ?? Self.defaultFilterTerms
        if let savedParticipants = UserDefaults.standard.stringArray(forKey: Self.autoLeaveParticipantsKey) {
            autoLeaveGroupParticipants = Self.normalizedPhoneNumbers(savedParticipants)
            UserDefaults.standard.set(autoLeaveGroupParticipants, forKey: Self.autoLeaveParticipantsKey)
        } else {
            autoLeaveGroupParticipants = ["+19296906721"]
            UserDefaults.standard.set(autoLeaveGroupParticipants, forKey: Self.autoLeaveParticipantsKey)
        }
        handledMessageIDOrder = Array(handledMessageIDOrder.suffix(2_000))
        handledMessageIDs = Set(handledMessageIDOrder)
    }

    func saveConfiguration() {
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty,
           !trimmedURL.lowercased().hasPrefix("http://"),
           !trimmedURL.lowercased().hasPrefix("https://") {
            serverURL = "http://\(trimmedURL)"
        } else {
            serverURL = trimmedURL
        }
        UserDefaults.standard.set(serverURL, forKey: "blueBubblesURL")
        UserDefaults.standard.set(webhookPort, forKey: "blueBubblesWebhookPort")
    }

    func saveWhatsAppConfiguration() {
        let trimmedURL = whatsappServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty,
           !trimmedURL.lowercased().hasPrefix("http://"),
           !trimmedURL.lowercased().hasPrefix("https://") {
            whatsappServerURL = "http://\(trimmedURL)"
        } else {
            whatsappServerURL = trimmedURL
        }
        UserDefaults.standard.set(whatsappServerURL, forKey: "whatsappServerURL")
        UserDefaults.standard.set(whatsappWebhookPort, forKey: "whatsappWebhookPort")
        UserDefaults.standard.set(whatsappDeviceID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "whatsappDeviceID")
        UserDefaults.standard.set(whatsappUsername.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "whatsappUsername")
    }

    private func serverComponents() throws -> URLComponents {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BridgeError.invalidServerURL }
        let normalized = trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://")
            ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: normalized),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil else { throw BridgeError.invalidServerURL }
        return components
    }

    func restoreModerationDefaults() {
        welcomeMessage = Self.defaultWelcomeMessage
        commandWelcomeMessage = Self.defaultCommandWelcomeMessage
        groupCommandGuideMessage = Self.defaultGroupCommandGuideMessage
        permanentBlacklistMessage = Self.defaultPermanentBlacklistMessage
        manualBlacklistMessage = "You have been blacklisted. Reason: {reason}"
        temporaryBlacklistMessage = "You are temporarily blocked from messaging rcGPT until {expiry}."
        firstFilterViolationMessage = "Your message triggered the nudity/slur filter. You are blocked from messaging rcGPT for 7 days."
        repeatFilterViolationMessage = "Your message triggered the nudity/slur filter again. You are now permanently blacklisted."
        afmGuardrailMessage = "rcGPT is an AFM model, and this message hit a guardrail."
        contentFilterTerms = Self.defaultFilterTerms
    }

    private var displayPhoneNumber: String {
        let trimmed = appealPhoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "the app owner" : trimmed
    }

    private func renderMessage(_ message: String) -> String {
        message.replacingOccurrences(of: "{phoneNumber}", with: displayPhoneNumber)
    }

    func testServer() {
        guard var components = try? serverComponents() else {
            status = "Enter a valid BlueBubbles server URL"
            return
        }
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/ping"
        components.queryItems = [URLQueryItem(name: "guid", value: password)]
        guard let url = components.url else { status = "Enter a valid BlueBubbles server URL"; return }
        status = "Testing BlueBubbles connection…"
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        Task {
            do {
                let (body, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
                guard (200..<300).contains(http.statusCode) else {
                    throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: body))
                }
                status = "BlueBubbles server connected"
            } catch {
                status = "Connection failed: \(error.localizedDescription)"
            }
        }
    }

    func setEnabled(_ shouldEnable: Bool) {
        enabled = shouldEnable
        UserDefaults.standard.set(shouldEnable, forKey: "blueBubblesEnabled")
        guard shouldEnable else {
            receiver?.stop()
            receiver = nil
            messagePollingTask?.cancel()
            messagePollingTask = nil
            if !whatsappEnabled { releaseSleepAssertion() }
            messageSyncStatus = "Backup message sync is off."
            status = "BlueBubbles automation is off"
            return
        }
        start()
    }

    func testWhatsAppServer() {
        saveWhatsAppConfiguration()
        whatsappStatus = "Testing WhatsApp (GOWA) connection…"
        let client = whatsAppClient
        Task {
            do {
                whatsappStatus = try await client.testConnection()
            } catch {
                whatsappStatus = "WhatsApp connection failed: \(error.localizedDescription)"
            }
        }
    }

    func fetchWhatsAppQRCode() {
        saveWhatsAppConfiguration()
        whatsappStatus = "Requesting WhatsApp QR code…"
        let client = whatsAppClient
        Task {
            do {
                whatsappQRLink = try await client.fetchQRCodeURL()
                whatsappStatus = "Scan the QR code in WhatsApp → Linked Devices."
            } catch {
                whatsappStatus = "Could not fetch QR code: \(error.localizedDescription)"
            }
        }
    }

    func setWhatsAppEnabled(_ shouldEnable: Bool) {
        whatsappEnabled = shouldEnable
        UserDefaults.standard.set(shouldEnable, forKey: "whatsappEnabled")
        guard shouldEnable else {
            whatsappReceiver?.stop()
            whatsappReceiver = nil
            if !enabled { releaseSleepAssertion() }
            whatsappStatus = "WhatsApp automation is off"
            return
        }
        startWhatsApp()
    }

    func startWhatsApp() {
        saveWhatsAppConfiguration()
        guard (1...65_535).contains(whatsappWebhookPort),
              let port = NWEndpoint.Port(rawValue: UInt16(whatsappWebhookPort)),
              !whatsappServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            whatsappStatus = "Enter a valid WhatsApp (GOWA) server URL and webhook port."
            whatsappEnabled = false
            UserDefaults.standard.set(false, forKey: "whatsappEnabled")
            return
        }
        if let apiPort = URLComponents(string: whatsappServerURL)?.port, apiPort == whatsappWebhookPort {
            whatsappStatus = "Choose a WhatsApp webhook port different from the GOWA API port (try 8001)."
            whatsappEnabled = false
            UserDefaults.standard.set(false, forKey: "whatsappEnabled")
            return
        }
        if enabled && whatsappWebhookPort == webhookPort {
            whatsappStatus = "Choose a WhatsApp webhook port different from BlueBubbles port \(webhookPort) (try 8001)."
            whatsappEnabled = false
            UserDefaults.standard.set(false, forKey: "whatsappEnabled")
            return
        }
        whatsappReceiver?.stop()
        let newReceiver = BlueBubblesWebhookReceiver(
            port: port,
            acceptedPaths: ["/", "/whatsapp", "/webhook"],
            label: "WhatsApp webhook"
        ) { [weak self] body in
            Task { @MainActor in self?.handleWhatsAppWebhook(body) }
        }
        newReceiver.onState = { [weak self] state in
            Task { @MainActor in self?.whatsappStatus = state }
        }
        whatsappReceiver = newReceiver
        newReceiver.start()
        if keepAwakeWhileEnabled { preventIdleSleep() }
    }

    func setReadReceipts(_ enabled: Bool) {
        sendReadReceipts = enabled
        UserDefaults.standard.set(enabled, forKey: "sendReadReceipts")
    }

    func setKeepAwake(_ enabled: Bool) {
        keepAwakeWhileEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "keepAwakeWhileEnabled")
        guard self.enabled || self.whatsappEnabled else { return }
        if enabled { preventIdleSleep() }
        else { releaseSleepAssertion() }
    }

    func start() {
        guard (1...65_535).contains(webhookPort),
              let port = NWEndpoint.Port(rawValue: UInt16(webhookPort)),
              !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !password.isEmpty else {
            messagePollingTask?.cancel()
            messagePollingTask = nil
            messageSyncStatus = "Backup message sync is off."
            status = "Enter the BlueBubbles server URL and password first"
            enabled = false
            UserDefaults.standard.set(false, forKey: "blueBubblesEnabled")
            return
        }
        if let apiPort = URLComponents(string: serverURL)?.port, apiPort == webhookPort {
            messagePollingTask?.cancel()
            messagePollingTask = nil
            messageSyncStatus = "Backup message sync is off."
            status = "Choose a webhook port different from the BlueBubbles API port (try 8000)."
            enabled = false
            UserDefaults.standard.set(false, forKey: "blueBubblesEnabled")
            return
        }
        if UserDefaults.standard.object(forKey: Self.lastPolledMessageTimestampKey) == nil {
            lastPolledMessageTimestamp = Date().timeIntervalSince1970
            UserDefaults.standard.set(lastPolledMessageTimestamp, forKey: Self.lastPolledMessageTimestampKey)
        }
        receiver?.stop()
        let newReceiver = BlueBubblesWebhookReceiver(port: port) { [weak self] body in
            Task { @MainActor in self?.handleWebhook(body) }
        }
        newReceiver.onState = { [weak self] state in
            Task { @MainActor in
                let failed = state.hasPrefix("Could not start") || state.hasPrefix("Webhook listener failed")
                self?.status = failed ? "\(state) Backup message sync remains active." : state
            }
        }
        receiver = newReceiver
        newReceiver.start()
        startMessagePolling()
        if keepAwakeWhileEnabled { preventIdleSleep() }
    }

    func addAutoLeaveGroupParticipant(_ rawValue: String) -> Bool {
        guard let number = Self.normalizedPhoneNumber(rawValue) else {
            autoLeaveGroupStatus = "Enter a phone number with 7 to 15 digits."
            return false
        }
        guard !autoLeaveGroupParticipants.contains(where: { Self.phoneDigits($0) == Self.phoneDigits(number) }) else {
            autoLeaveGroupStatus = "That phone number is already listed."
            return false
        }
        autoLeaveGroupParticipants.append(number)
        autoLeaveGroupStatus = "Added \(number). Checking loaded group chats…"
        Task { await leaveMatchingGroupChats() }
        return true
    }

    func removeAutoLeaveGroupParticipant(_ number: String) {
        autoLeaveGroupParticipants.removeAll { Self.phoneDigits($0) == Self.phoneDigits(number) }
        autoLeaveGroupStatus = "Removed \(number). Groups already left stay left."
    }

    func leaveMatchingGroupChats() async {
        guard !autoLeaveGroupParticipants.isEmpty else { return }
        let matchingGroups = chats.filter { chat in
            chat.isGroup && Self.hasMatchingPhone(chat.participantIdentifiers, in: autoLeaveGroupParticipants)
        }
        for chat in matchingGroups {
            await leaveAutoMatchedGroupChat(chat.guid)
        }
    }

    private func startMessagePolling() {
        messagePollingTask?.cancel()
        messageSyncStatus = "Backup sync active · checking every five seconds."
        messagePollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.enabled else { return }
                await self.pollRecentIncomingMessages()
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
        }
    }

    private func pollRecentIncomingMessages() async {
        guard enabled, !password.isEmpty else { return }
        do {
            var rows: [[String: Any]] = []
            var offset = 0
            while offset < 2_000 {
                let page = try await apiQuery(path: "/api/v1/message/query",
                                              payload: ["limit": 100, "offset": offset, "sort": "DESC"])
                rows.append(contentsOf: page)
                offset += page.count
                if page.count < 100 { break }
                guard let oldestTimestamp = page.compactMap({ Self.messageTimestamp(from: $0) }).min() else { break }
                if oldestTimestamp <= lastPolledMessageTimestamp { break }
            }

            let incomingRows = rows
                .filter { ($0["isFromMe"] as? Bool) != true }
                .sorted {
                    (Self.messageTimestamp(from: $0) ?? 0) < (Self.messageTimestamp(from: $1) ?? 0)
                }
            for row in incomingRows {
                guard let messageID = Self.webhookMessageGuid(from: row),
                      !handledMessageIDs.contains(messageID),
                      let timestamp = Self.messageTimestamp(from: row),
                      timestamp >= lastPolledMessageTimestamp else { continue }
                handleWebhook(eventType: "new-message", data: row)
            }
            if let latestTimestamp = rows.compactMap({ Self.messageTimestamp(from: $0) }).max(),
               latestTimestamp > lastPolledMessageTimestamp {
                lastPolledMessageTimestamp = latestTimestamp
                UserDefaults.standard.set(latestTimestamp, forKey: Self.lastPolledMessageTimestampKey)
            }
            messageSyncStatus = "Backup sync active · checked just now."
        } catch {
            guard enabled else { return }
            messageSyncStatus = "Backup sync failed: \(error.localizedDescription)"
        }
    }

    private func rememberMessageID(_ messageID: String) -> Bool {
        guard handledMessageIDs.insert(messageID).inserted else { return false }
        handledMessageIDOrder.append(messageID)
        if handledMessageIDOrder.count > 2_000 {
            let overflow = handledMessageIDOrder.count - 2_000
            for id in handledMessageIDOrder.prefix(overflow) { handledMessageIDs.remove(id) }
            handledMessageIDOrder.removeFirst(overflow)
        }
        UserDefaults.standard.set(handledMessageIDOrder, forKey: Self.handledMessageIDsKey)
        return true
    }

    func setBlacklisted(_ isBlacklisted: Bool, identifier: String, reason: String? = nil) {
        if isBlacklisted { blacklistedChats.insert(identifier) }
        else { blacklistedChats.remove(identifier) }
        if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blacklistReasons[identifier] = reason
        } else if !isBlacklisted {
            blacklistReasons.removeValue(forKey: identifier)
        }
        UserDefaults.standard.set(Array(blacklistedChats), forKey: "blacklistedChats")
        UserDefaults.standard.set(blacklistReasons, forKey: "blacklistReasons")
    }

    func removeTemporaryContentBan(identifier: String) {
        temporaryContentBans.removeValue(forKey: identifier)
        UserDefaults.standard.set(temporaryContentBans.mapValues(\.timeIntervalSince1970), forKey: "temporaryContentBans")
    }

    func isBlocked(_ identifier: String) -> Bool {
        groupChatBlocklist.contains(identifier)
            || blacklistedChats.contains(identifier)
            || (temporaryContentBans[identifier].map { $0 > Date() } ?? false)
    }

    func setGroupChatBlocked(_ blocked: Bool, identifier: String) {
        if blocked { groupChatBlocklist.insert(identifier) }
        else {
            groupChatBlocklist.remove(identifier)
            if blacklistedChats.contains(identifier) { setBlacklisted(false, identifier: identifier) }
        }
        UserDefaults.standard.set(Array(groupChatBlocklist), forKey: "groupChatBlocklist")
    }

    func blacklistGroupChat(_ chatGuid: String) async {
        guard !chatGuid.isEmpty else { return }
        setGroupChatBlocked(true, identifier: chatGuid)
        await sendGroupBlacklistNoticeAndLeave(chatGuid)
    }

    private func sendGroupBlacklistNoticeAndLeave(_ chatGuid: String) async {
        guard !leavingBlacklistedGroups.contains(chatGuid) else { return }
        leavingBlacklistedGroups.insert(chatGuid)
        defer { leavingBlacklistedGroups.remove(chatGuid) }

        var noticeError: Error?
        do { try await send("rcGPT is not suitable for this chat.", to: chatGuid) }
        catch { noticeError = error }

        do {
            try await leaveGroupChat(chatGuid)
            status = noticeError.map {
                "Left the blocked group, but the notice failed: \($0.localizedDescription)"
            } ?? "Left blocked group chat."
        } catch {
            status = noticeError.map {
                "Could not leave blocked group: \(error.localizedDescription); notice failed: \($0.localizedDescription)"
            } ?? "Could not leave blocked group: \(error.localizedDescription)"
        }
    }

    private func leaveGroupChat(_ chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.leaveGroup(chatGuid)
            return
        }
        var components = try serverComponents()
        let safeGuid = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/chat/\(safeGuid)/leave"
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        let (body, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: body))
        }
    }

    private func leaveAutoMatchedGroupChat(_ chatGuid: String) async {
        guard !chatGuid.isEmpty,
              !autoLeftGroupChats.contains(chatGuid),
              !leavingAutoMatchedGroups.contains(chatGuid) else { return }
        leavingAutoMatchedGroups.insert(chatGuid)
        defer { leavingAutoMatchedGroups.remove(chatGuid) }

        let chatName = chats.first(where: { $0.guid == chatGuid })?.name ?? chatGuid
        do {
            try await leaveGroupChat(chatGuid)
            autoLeftGroupChats.insert(chatGuid)
            if autoLeftGroupChats.count > 2_000 {
                autoLeftGroupChats = Set(autoLeftGroupChats.sorted().suffix(2_000))
            }
            autoLeaveGroupStatus = "Left \(chatName) because it includes a listed phone number."
        } catch {
            autoLeaveGroupStatus = "Could not leave \(chatName): \(error.localizedDescription)"
        }
    }

    private func resetAutoLeaveAttempt(for chatGuid: String) {
        autoLeftGroupChats.remove(chatGuid)
    }

    var activeTemporaryContentBans: [String: Date] {
        temporaryContentBans.filter { $0.value > Date() }
    }

    private func applyContentFilterViolation(to identifier: String) -> String {
        let strikes = contentFilterStrikes[identifier, default: 0] + 1
        contentFilterStrikes[identifier] = strikes
        UserDefaults.standard.set(contentFilterStrikes, forKey: "contentFilterStrikes")
        if strikes == 1 {
            temporaryContentBans[identifier] = Date().addingTimeInterval(7 * 24 * 60 * 60)
            UserDefaults.standard.set(temporaryContentBans.mapValues(\.timeIntervalSince1970), forKey: "temporaryContentBans")
            return firstFilterViolationMessage
        }
        removeTemporaryContentBan(identifier: identifier)
        setBlacklisted(true, identifier: identifier, reason: "Repeated content filter violation")
        return repeatFilterViolationMessage
    }

    func loadChats() async {
        let hasBlueBubbles = !password.isEmpty
        let hasWhatsApp = whatsappEnabled || !whatsappServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasBlueBubbles || hasWhatsApp else {
            chatListStatus = "Add your BlueBubbles or WhatsApp server settings."
            return
        }
        chatListStatus = "Loading conversations…"
        var combinedChats: [BlueBubblesChat] = []
        var statusNotes: [String] = []

        if hasBlueBubbles {
            do {
                var rows: [[String: Any]] = []
                var offset = 0
                repeat {
                    let page = try await apiQuery(path: "/api/v1/chat/query", payload: ["limit": 500, "offset": offset])
                    rows.append(contentsOf: page)
                    offset += page.count
                    if page.count < 500 { break }
                } while offset < 20_000
                combinedChats.append(contentsOf: rows.compactMap { row in
                    guard let guid = row["guid"] as? String else { return nil }
                    let name = Self.chatDisplayName(from: row, fallback: guid)
                    let last = row["lastMessage"] as? [String: Any]
                    let preview = last?["text"] as? String ?? row["preview"] as? String ?? ""
                    let messageCount = (row["messageCount"] as? Int)
                        ?? (row["totalMessages"] as? Int)
                        ?? (row["messagesCount"] as? Int)
                        ?? 0
                    let lastMessageTimestamp = (row["lastMessageDate"] as? NSNumber)?.doubleValue
                        ?? (last?["dateCreated"] as? NSNumber)?.doubleValue
                        ?? (last?["date"] as? NSNumber)?.doubleValue
                        ?? 0
                    return BlueBubblesChat(guid: guid, name: name, preview: preview,
                                           isGroup: Self.isGroupChat(row, guid: guid),
                                           messageCount: messageCount, lastMessageTimestamp: lastMessageTimestamp,
                                           participantIdentifiers: Self.participantIdentifiers(from: row))
                })
            } catch {
                if let recent = try? await fetchMessages(chatGuid: nil, limit: 1_000, offset: 0) {
                    var seen = Set<String>()
                    combinedChats.append(contentsOf: recent.compactMap { message in
                        guard !message.chatGuid.isEmpty, seen.insert(message.chatGuid).inserted else { return nil }
                        return BlueBubblesChat(guid: message.chatGuid, name: message.chatName, preview: message.text,
                                               isGroup: Self.isGroupChat(nil, guid: message.chatGuid))
                    })
                    statusNotes.append("BlueBubbles chat list fallback used")
                } else {
                    statusNotes.append("BlueBubbles: \(error.localizedDescription)")
                }
            }
        }

        if hasWhatsApp {
            do {
                let waChats = try await whatsAppClient.listChats(limit: 100, offset: 0)
                combinedChats.append(contentsOf: waChats)
            } catch {
                if whatsappEnabled {
                    statusNotes.append("WhatsApp: \(error.localizedDescription)")
                }
            }
        }

        chats = combinedChats.sorted { $0.lastMessageTimestamp > $1.lastMessageTimestamp }
        let visibleCount = visibleChats.count
        if visibleChats.isEmpty && !statusNotes.isEmpty {
            chatListStatus = "Could not load chats: \(statusNotes.joined(separator: " · "))"
        } else if statusNotes.isEmpty {
            chatListStatus = "\(visibleCount) conversations"
        } else {
            chatListStatus = "\(visibleCount) conversations (\(statusNotes.joined(separator: " · ")))"
        }
        if hasWhatsApp {
            Task { await loadWhatsAppStatusUpdates() }
        } else {
            whatsappStatusUpdates = []
            whatsappStatusLoadState = ""
        }
        await leaveMatchingGroupChats()
    }

    func loadWhatsAppStatusUpdates() async {
        let hasWhatsApp = whatsappEnabled || !whatsappServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasWhatsApp else {
            whatsappStatusUpdates = []
            whatsappStatusLoadState = "Configure WhatsApp (GOWA) in Settings to view status updates."
            return
        }
        whatsappStatusLoadState = "Loading status updates…"
        do {
            let messages = try await whatsAppClient.fetchMessages(chatGuid: WhatsAppClient.statusBroadcastJID, limit: 100, offset: 0)
            whatsappStatusUpdates = messages.sorted { $0.timestamp > $1.timestamp }
            whatsappStatusLoadState = whatsappStatusUpdates.isEmpty
                ? "No WhatsApp status updates."
                : "\(whatsappStatusUpdates.count) status update\(whatsappStatusUpdates.count == 1 ? "" : "s")"
        } catch {
            whatsappStatusLoadState = "Could not load status updates: \(error.localizedDescription)"
        }
    }

    func openChat(_ chat: BlueBubblesChat) async {
        selectedChatGuid = chat.guid
        openChatMessages = []
        chatListStatus = "Loading \(chat.name)…"
        do {
            openChatMessages = try await fetchMessages(chatGuid: chat.guid, limit: 200, offset: 0, includeMedia: true).reversed()
            chatListStatus = ""
        } catch {
            openChatMessages = []
            chatListStatus = "Could not load messages: \(error.localizedDescription)"
        }
    }

    func react(to messageID: String, in chatGuid: String, reaction: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.react(to: messageID, in: chatGuid, reaction: reaction)
        } else {
            try await apiRequest(path: "/api/v1/message/react", payload: [
                "chatGuid": chatGuid, "selectedMessageGuid": messageID,
                "reaction": reaction, "reactionType": reaction, "partIndex": 0
            ])
        }
        if let chat = chats.first(where: { $0.guid == chatGuid }) { await openChat(chat) }
    }

    func resetContext(for chatGuid: String) {
        resetChats.insert(chatGuid)
        UserDefaults.standard.set(Array(resetChats), forKey: "resetChats")
        postResetContext[chatGuid] = []
        status = "AI context reset for \(chatGuid)"
    }

    func sendManualMessage(_ text: String, to chatGuid: String, prefix: Bool = true) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await send(prefix ? "Mod/Non-AI message: \(trimmed)" : trimmed, to: chatGuid)
    }

    var availablePersonalities: [Personality] {
        UserDefaults.standard.data(forKey: "aiPersonalitiesV1")
            .flatMap { try? JSONDecoder().decode([Personality].self, from: $0) } ?? []
    }

    func personality(for chatGuid: String) -> String {
        chatPersonalities[chatGuid] ?? "rcgpt"
    }

    func setPersonality(_ personality: String, for chatGuid: String) {
        let chosen = availablePersonalities.first { $0.id.caseInsensitiveCompare(personality) == .orderedSame }?.id ?? "rcgpt"
        chatPersonalities[chatGuid] = chosen
        UserDefaults.standard.set(chatPersonalities, forKey: "chatPersonalities")
    }

    func groupResponsivenessValue(for chatGuid: String) -> String {
        groupResponsiveness[chatGuid] ?? "called"
    }

    func setGroupResponsiveness(_ value: String, for chatGuid: String) {
        guard ["always", "called"].contains(value) else { return }
        groupResponsiveness[chatGuid] = value
        UserDefaults.standard.set(groupResponsiveness, forKey: "groupChatResponsiveness")
    }

    func groupContextValue(for chatGuid: String) -> String {
        groupContextPolicy[chatGuid] ?? "never"
    }

    func setGroupContext(_ value: String, for chatGuid: String) {
        guard ["never", "15", "after"].contains(value) else { return }
        groupContextPolicy[chatGuid] = value
        UserDefaults.standard.set(groupContextPolicy, forKey: "groupChatContextPolicy")
        if value == "never" {
            contextExpiryTasks[chatGuid]?.cancel()
            contextExpiryTasks[chatGuid] = nil
        }
    }

    func blacklistChat(_ chatGuid: String, reason: String) async throws {
        setBlacklisted(true, identifier: chatGuid, reason: reason)
        let notice = manualBlacklistMessage.replacingOccurrences(of: "{reason}", with: reason)
        if !notice.isEmpty { try await send(notice, to: chatGuid) }
    }

    func exportChat(_ chatGuid: String, name: String) {
        Task {
            do {
                let messages = try await fetchMessages(chatGuid: chatGuid, limit: 2_000, offset: 0)
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "\(name.replacingOccurrences(of: "/", with: "-"))-Messages.csv"
                panel.allowedContentTypes = [.commaSeparatedText]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let rows = [["sender", "message"]] + messages.reversed().map {
                    [$0.isFromMe ? "You" : "Other participant", contextEdits[$0.id] ?? $0.text]
                }
                let csv = rows.map { $0.map(Self.csvEscape).joined(separator: ",") }.joined(separator: "\n")
                try csv.write(to: url, atomically: true, encoding: .utf8)
                status = "Exported \(messages.count) messages from \(name)."
            } catch { status = "Chat export failed: \(error.localizedDescription)" }
        }
    }

    func setContextExcluded(_ excluded: Bool, messageID: String) {
        if excluded { excludedContextMessageIDs.insert(messageID) }
        else { excludedContextMessageIDs.remove(messageID) }
        UserDefaults.standard.set(Array(excludedContextMessageIDs), forKey: "excludedContextMessageIDs")
    }

    func setContextEdit(_ text: String, messageID: String) {
        contextEdits[messageID] = text
        UserDefaults.standard.set(contextEdits, forKey: "contextEdits")
    }

    func setUserMemory(_ notes: [UserMemoryNote], for identifier: String) {
        let key = Self.memoryKey(identifier)
        let values = notes.map { note in
            UserMemoryNote(id: note.id, title: String(note.title.prefix(120)), summary: String(note.summary.prefix(400)),
                           details: String(note.details.prefix(4_000)), updatedAt: note.updatedAt)
        }
        if values.isEmpty { userMemories.removeValue(forKey: key) }
        else { userMemories[key] = values }
        if let data = try? JSONEncoder().encode(userMemories) { UserDefaults.standard.set(data, forKey: Self.userMemoriesKey) }
    }

    private static func loadUserMemories() -> [String: [UserMemoryNote]] {
        if let data = UserDefaults.standard.data(forKey: Self.userMemoriesKey),
           let notes = try? JSONDecoder().decode([String: [UserMemoryNote]].self, from: data) { return notes }
        // Migrate the earlier single-note-per-person format without losing existing memory.
        let legacy = UserDefaults.standard.dictionary(forKey: "userMemoriesV1") as? [String: String] ?? [:]
        return legacy.mapValues { text in
            [UserMemoryNote(title: "Profile", summary: String(text.split(separator: "\n").first ?? "Personal context"), details: text)]
        }
    }

    private static func memoryKey(_ identifier: String) -> String {
        let normalized = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digits = normalized.filter(\.isNumber)
        if digits.count >= 7 { return digits }
        return normalized
    }

    func exportHistory() {
        guard !historyMessages.isEmpty else { historyStatus = "Search for messages before exporting."; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "rcGPT-Messages.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rows = [["chat", "sender", "message"]] + historyMessages.map {
            [$0.chatName.isEmpty ? $0.chatGuid : $0.chatName, $0.isFromMe ? "You" : "Other participant", contextEdits[$0.id] ?? $0.text]
        }
        let csv = rows.map { $0.map(Self.csvEscape).joined(separator: ",") }.joined(separator: "\n")
        do { try csv.write(to: url, atomically: true, encoding: .utf8); historyStatus = "Exported \(historyMessages.count) messages." }
        catch { historyStatus = "Export failed: \(error.localizedDescription)" }
    }

    private func preventIdleSleep() {
        guard sleepAssertion == 0 else { return }
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "rcGPT webhook automation is enabled" as CFString,
                                                 &sleepAssertion)
        if result != kIOReturnSuccess { sleepAssertion = 0 }
    }

    private func releaseSleepAssertion() {
        guard sleepAssertion != 0 else { return }
        IOPMAssertionRelease(sleepAssertion)
        sleepAssertion = 0
    }

    private static func playVorissaintSleepWorkflow() async -> String? {
        guard let workflowURL = Bundle.main.resourceURL?.appendingPathComponent("eee.workflow", isDirectory: true) else {
            return "bundled workflow is unavailable"
        }
        let workflowPath = workflowURL.path
        guard FileManager.default.fileExists(atPath: workflowPath) else {
            return "workflow not found at \(workflowPath)"
        }
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/automator")
            process.arguments = [workflowPath]
            let errorPipe = Pipe()
            process.standardError = errorPipe
            do {
                try process.run()
                process.waitUntilExit()
                let errorText = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard process.terminationStatus == 0 else {
                    return errorText.isEmpty ? "Automator exited with status \(process.terminationStatus)" : errorText
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
    }

    private static func lockMacScreen() async -> String? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "tell application \"System Events\" to keystroke \"q\" using {control down, command down}"]
            let errorPipe = Pipe()
            process.standardError = errorPipe
            do {
                try process.run()
                process.waitUntilExit()
                let errorText = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard process.terminationStatus == 0 else {
                    return errorText.isEmpty ? "osascript exited with status \(process.terminationStatus)" : errorText
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
    }

    private func isAuthorizedRemoteCommandSender(_ identifier: String) -> Bool {
        let senderDigits = identifier.filter(\.isNumber)
        let configuredDigits = appealPhoneNumber.filter(\.isNumber)
        guard !senderDigits.isEmpty, !configuredDigits.isEmpty else { return false }

        let normalizedSender = senderDigits.hasPrefix("1") && senderDigits.count == 11
            ? String(senderDigits.dropFirst()) : senderDigits
        let normalizedConfigured = configuredDigits.hasPrefix("1") && configuredDigits.count == 11
            ? String(configuredDigits.dropFirst()) : configuredDigits
        return normalizedSender == normalizedConfigured
    }

    private static func csvEscape(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func handleWebhook(_ body: Data) {
        if let normalized = WhatsAppClient.normalizeWebhook(body) {
            handleWebhook(eventType: normalized.eventType, data: normalized.data)
            return
        }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let eventType = json["type"] as? String,
              let data = json["data"] as? [String: Any] else { return }
        handleWebhook(eventType: eventType, data: data)
    }

    private func handleWhatsAppWebhook(_ body: Data) {
        guard let normalized = WhatsAppClient.normalizeWebhook(body) else { return }
        handleWebhook(eventType: normalized.eventType, data: normalized.data)
    }

    private func handleWebhook(eventType: String, data: [String: Any]) {
        if eventType == "updated-message" || eventType == "chat-read-status-changed" {
            refreshConversationForReceiptUpdate(data, eventType: eventType)
            return
        }
        if eventType == "participant-added", let chatGuid = Self.webhookChatGuid(from: data) {
            if shouldAutoLeaveGroup(chatGuid: chatGuid, data: data) {
                resetAutoLeaveAttempt(for: chatGuid)
                Task { await leaveAutoMatchedGroupChat(chatGuid) }
                return
            }
            if groupChatBlocklist.contains(chatGuid) {
                Task { await sendGroupBlacklistNoticeAndLeave(chatGuid) }
                return
            }
        }
        guard eventType == "new-message",
              let chatGuid = Self.webhookChatGuid(from: data) else { return }

        if WhatsAppClient.isWhatsAppStatus(chatGuid) {
            let messageID = Self.webhookMessageGuid(from: data) ?? UUID().uuidString
            let rawText = Self.messageText(from: data) ?? ""
            let text = rawText.isEmpty ? "[Media]" : rawText
            let senderID = Self.senderIdentifier(from: data) ?? chatGuid
            let senderName = Self.senderDisplayName(from: data) ?? senderID
            let ts = (data["dateCreated"] as? NSNumber)?.doubleValue
                ?? ((data["message"] as? [String: Any])?["dateCreated"] as? NSNumber)?.doubleValue
                ?? (Date().timeIntervalSince1970 * 1000.0)
            let statusMsg = BlueBubblesMessage(
                id: messageID,
                text: text,
                isFromMe: (data["isFromMe"] as? Bool) ?? false,
                chatGuid: chatGuid,
                chatName: "Status",
                senderID: senderID,
                senderName: senderName,
                isRead: true,
                timestamp: ts
            )
            if !whatsappStatusUpdates.contains(where: { $0.id == messageID }) {
                whatsappStatusUpdates.insert(statusMsg, at: 0)
                whatsappStatusUpdates.sort { $0.timestamp > $1.timestamp }
                whatsappStatusLoadState = "\(whatsappStatusUpdates.count) status update\(whatsappStatusUpdates.count == 1 ? "" : "s")"
            }
            lastEvent = "WhatsApp status update from \(senderName)"
            return
        }

        let messageID = Self.webhookMessageGuid(from: data)
        let isFirstDelivery = messageID.map { rememberMessageID($0) } ?? true
        refreshConversationFromMessage(data, chatGuid: chatGuid)

        let text = Self.messageText(from: data) ?? ""
        let chatRow = (data["chats"] as? [[String: Any]])?.first ?? data["chat"] as? [String: Any]
        let isGroupChat = Self.isGroupChat(chatRow, guid: chatGuid)
        if shouldAutoLeaveGroup(chatGuid: chatGuid, data: data) {
            Task { await leaveAutoMatchedGroupChat(chatGuid) }
            return
        }
        guard isFirstDelivery else { return }
        if isGroupChat,
           let messageID,
           (data["isFromMe"] as? Bool) != nil {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!Reset!") != .orderedSame {
                applyGroupContextPolicy(chatGuid: chatGuid)
            }
        }
        guard (data["isFromMe"] as? Bool) != true else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || messageID != nil else { return }

        lastEvent = "Incoming message in \(chatGuid)"
        latestChatGuid = chatGuid
        if sendReadReceipts { Task { _ = await markReadAfterReply(chatGuid) } }
        if let guardedID = guardedMessageIDs[chatGuid], Self.replyTargetGuid(from: data) == guardedID {
            guardedMessageIDs.removeValue(forKey: chatGuid)
            UserDefaults.standard.set(guardedMessageIDs, forKey: "afmGuardedMessageIDs")
            Task {
                if !afmGuardrailMessage.isEmpty { try? await send(afmGuardrailMessage, to: chatGuid) }
                _ = await markReadAfterReply(chatGuid)
            }
            return
        }
        let senderID = Self.senderIdentifier(from: data) ?? chatGuid
        if text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!lock") == .orderedSame,
           isAuthorizedRemoteCommandSender(senderID) {
            Task {
                try? await send("Locking this Mac.", to: chatGuid)
                if let error = await Self.lockMacScreen() {
                    status = "Could not lock Mac: \(error)"
                    try? await send("Could not lock this Mac: \(error)", to: chatGuid)
                } else {
                    lastEvent = "Locked Mac on authorized request"
                    status = "Connected · Mac locked"
                }
            }
            return
        }
        let chatName = chatRow.map { Self.chatDisplayName(from: $0, fallback: chatGuid) } ?? chatGuid
        let senderName = Self.senderDisplayName(from: data) ?? senderID
        if groupChatBlocklist.contains(chatGuid) || (blacklistedChats.contains(chatGuid) && isGroupChat) {
            setGroupChatBlocked(true, identifier: chatGuid)
            Task { await sendGroupBlacklistNoticeAndLeave(chatGuid) }
            return
        }
        if handleFilterCommand(text, chatGuid: chatGuid) { return }
        if handlePersonalityCommand(text, chatGuid: chatGuid, senderID: senderID, senderName: senderName) { return }
        if isGroupChat, handleGroupSettingCommand(text, chatGuid: chatGuid) { return }
        if isGroupChat, needsGroupCommandGuide(chatGuid),
           text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!Reset!") != .orderedSame {
            Task {
                do { try await sendGroupCommandGuide(to: chatGuid) }
                catch { status = "Group command guide failed: \(error.localizedDescription)" }
            }
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!sleep") == .orderedSame,
           isAuthorizedRemoteCommandSender(senderID) {
            Task {
                let result = await Self.playVorissaintSleepWorkflow()
                let response: String
                if let errorMessage = result {
                    response = "Could not run the Vorissaint sleep workflow: \(errorMessage)"
                } else {
                    response = "Vorissaint Keep Awake and rcGPT's idle sleep prevention are off. This Mac can sleep."
                    lastEvent = "Ran Vorissaint sleep workflow on authorized request"
                }
                do {
                    try await send(response, to: chatGuid)
                    let receiptError = await markReadAfterReply(chatGuid)
                    status = receiptError.map { "Sleep command handled, but read receipt failed: \($0)" }
                        ?? "Connected · sleep command handled"
                } catch {
                    status = "Sleep command handled; acknowledgement failed: \(error.localizedDescription)"
                }
                if result == nil { setKeepAwake(false) }
            }
            return
        }
        if blacklistedChats.contains(senderID) || blacklistedChats.contains(chatGuid) {
            if isGroupChat {
                setGroupChatBlocked(true, identifier: chatGuid)
                Task { await sendGroupBlacklistNoticeAndLeave(chatGuid) }
                return
            }
            Task {
                do {
                    let notice = renderMessage(permanentBlacklistMessage)
                    if !notice.isEmpty { try await send(notice, to: chatGuid) }
                    let receiptError = await markReadAfterReply(chatGuid)
                    status = receiptError.map { "Notice sent, but read receipt failed: \($0)" } ?? "Connected · waiting for messages"
                }
                catch { status = "Blacklist response failed: \(error.localizedDescription)" }
            }
            return
        }
        if triggersContentFilter(text) {
            let notice = applyContentFilterViolation(to: senderID)
            if isGroupChat && blacklistedChats.contains(senderID) {
                setGroupChatBlocked(true, identifier: chatGuid)
                Task { await sendGroupBlacklistNoticeAndLeave(chatGuid) }
                return
            }
            Task {
                do {
                    if !notice.isEmpty { try await send(notice, to: chatGuid) }
                    let receiptError = await markReadAfterReply(chatGuid)
                    status = receiptError.map { "Filter notice sent, but read receipt failed: \($0)" } ?? "Connected · waiting for messages"
                } catch { status = "Filter notice failed: \(error.localizedDescription)" }
            }
            return
        }
        if let expiry = temporaryContentBans[senderID] ?? temporaryContentBans[chatGuid], expiry > Date() {
            Task {
                do {
                    let notice = temporaryBlacklistMessage.replacingOccurrences(of: "{expiry}", with: expiry.formatted(date: .abbreviated, time: .shortened))
                    if !notice.isEmpty { try await send(notice, to: chatGuid) }
                    let receiptError = await markReadAfterReply(chatGuid)
                    status = receiptError.map { "Ban notice sent, but read receipt failed: \($0)" } ?? "Connected · waiting for messages"
                } catch { status = "Ban notice failed: \(error.localizedDescription)" }
            }
            return
        } else if temporaryContentBans[senderID] != nil || temporaryContentBans[chatGuid] != nil {
            removeTemporaryContentBan(identifier: temporaryContentBans[senderID] != nil ? senderID : chatGuid)
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!stats") == .orderedSame {
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                do {
                    let sample = try? await fetchMessages(chatGuid: chatGuid, limit: 2_000, offset: 0)
                    let countLine = sample.map { "Messages in the latest conversation sample: \($0.count) (up to 2,000)." }
                        ?? "Recent conversation message count is unavailable."
                    let response = "rcGPT stats\n\(countLine)\nComputer battery: \(Self.batteryStatus())"
                    try await send(response, to: chatGuid)
                    let receiptError = await markReadAfterReply(chatGuid)
                    lastEvent = "Sent stats to \(chatGuid)"
                    status = receiptError.map { "Stats sent, but read receipt failed: \($0)" } ?? "Connected · waiting for messages"
                } catch { status = "Stats reply failed: \(error.localizedDescription)" }
            }
            return
        }
        // Intercept the reset command before fetching history or invoking the model.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("!Reset!") == .orderedSame {
            resetChats.insert(chatGuid)
            UserDefaults.standard.set(Array(resetChats), forKey: "resetChats")
            postResetContext[chatGuid] = []
            Task {
                do {
                    try await sendWelcomeMessagesIfNeeded(to: chatGuid)
                    try await send("Conversation context reset. I’ll only use messages sent from now on.", to: chatGuid)
                    let receiptError = await markReadAfterReply(chatGuid)
                    lastEvent = "Reset conversation context in \(chatGuid)"
                    status = receiptError.map { "Reset complete, but read receipt failed: \($0)" } ?? "Connected · waiting for messages"
                } catch {
                    status = "Reset acknowledgement failed: \(error.localizedDescription)"
                }
            }
            return
        }
        if isGroupChat, groupResponsiveness[chatGuid] == GroupResponsiveness.called.rawValue,
           !isCalledInGroup(text) {
            lastEvent = "Ignored uncalled group message in \(chatGuid)"
            return
        }
        recordRemoteExchangeEvent(actor: senderName, chatName: chatName, chatGuid: chatGuid,
                                  text: text.isEmpty ? "[Media attachment]" : text)
        status = "Reading message…"
        Task {
            status = "Writing a reply…"
            do {
                try await sendWelcomeMessagesIfNeeded(to: chatGuid)
                if Self.isWatchFaceRequest(text) {
                    let position = Self.watchFaceClockPosition(in: text)
                    queueImagePlaygroundRequest(
                        description: Self.watchFaceImagePrompt(for: text, clockPosition: position),
                        to: chatGuid,
                        messageID: messageID,
                        purpose: .watchFace(position)
                    )
                    return
                }
                if Self.isImageRequest(text) {
                    queueImagePlaygroundRequest(description: text, to: chatGuid, messageID: messageID)
                    return
                }
                let media = try await incomingMediaImages(messageID: messageID, webhookData: data)
                guard !media.images.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BridgeError.noSupportedMedia
                }
                let history: [BlueBubblesMessage]?
                let priorContext: String
                if resetChats.contains(chatGuid) {
                    history = nil
                    priorContext = (postResetContext[chatGuid] ?? []).joined(separator: "\n")
                } else {
                    history = try? await fetchMessages(chatGuid: chatGuid, limit: 30, offset: 0)
                    priorContext = (history ?? []).reversed().filter { !excludedContextMessageIDs.contains($0.id) }.map { message in
                        "\(message.isFromMe ? "You" : "Them"): \(contextEdits[message.id] ?? message.text)"
                    }.joined(separator: "\n")
                }
                let userText = text.isEmpty ? "Please describe and respond to the attached media." : text
                let modelInput = priorContext.isEmpty
                    ? userText
                    : "Recent conversation history (oldest first):\n\(priorContext)\n\nNew incoming message:\n\(userText)"
                let memoryKey = Self.memoryKey(senderID)
                let savedNotes = userMemories[memoryKey] ?? []
                let savedMemory = savedNotes.map { "- \($0.title): \($0.summary)\n  Details: \($0.details)" }.joined(separator: "\n")
                let savedNotesJSON = (try? JSONEncoder().encode(savedNotes)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                let basePrompt = promptProvider?(userText, chatPersonalities[chatGuid] ?? "rcgpt") ?? "You are a helpful AI assistant in an iMessage chat."
                let prompt = savedMemory.isEmpty ? basePrompt : "\(basePrompt)\n\nPrivate memory about this individual (learned in other conversations; use only when relevant):\n\(savedMemory)"
                let model = SystemLanguageModel(guardrails: chatPermissiveFilters[chatGuid] == false ? .default : .permissiveContentTransformations)
                let session = LanguageModelSession(model: model, instructions: prompt)
                let reply: String
                await setTyping(true, in: chatGuid)
                if media.images.isEmpty {
                    reply = try await session.respond(to: modelInput).content
                } else {
                    let visualGuidance: String
                    if media.containsVideo {
                        visualGuidance = "The visual attachments include video frames sampled in chronological order from a clip. Treat those frames as moments in one continuous video: describe actions and changes over time, rather than treating each frame as an unrelated photo. Focus on what is visually happening. Mention text or its styling only if it is actually visible and relevant; do not assume the clip contains text."
                    } else {
                        visualGuidance = "Analyze the attached photo based on what is visibly present. Focus on its subject and scene. Mention text or its styling only if it is actually visible and relevant; do not assume the photo contains text."
                    }
                    let visualInput = "\(modelInput)\n\n\(visualGuidance) If bold styling is clearly visible and relevant, distinguish it from regular text; otherwise, don't infer formatting."
                    reply = try await session.respond {
                        visualInput
                        for image in media.images { if #available(macOS 27.0, *) {
                            Attachment(image)
                        } else {
                            // no images macos 26ers
                        }
                      }
                    }.content
                }
                await setTyping(false, in: chatGuid)
                try await send(reply, to: chatGuid)
                if let memoryUpdater {
                    let existingNotes = savedNotes
                    Task { @MainActor [weak self] in
                        guard let self, let updated = await memoryUpdater(senderName, savedNotesJSON, "Review the conversation and update only durable notes. Incoming message: \(userText)\nAssistant reply: \(reply)"), updated != existingNotes else { return }
                        setUserMemory(updated, for: memoryKey)
                    }
                }
                let receiptError = await markReadAfterReply(chatGuid)
                recordRemoteExchangeEvent(actor: "rcGPT", chatName: chatName, chatGuid: chatGuid, text: reply)
                if resetChats.contains(chatGuid) {
                    postResetContext[chatGuid, default: []].append("Them: \(text)")
                    postResetContext[chatGuid, default: []].append("You: \(reply)")
                    postResetContext[chatGuid] = Array(postResetContext[chatGuid, default: []].suffix(60))
                }
                lastEvent = "Replied using \(history?.count ?? 0) recent messages in \(chatGuid)"
                status = if let receiptError {
                    "Reply sent, but read receipt failed: \(receiptError)"
                } else {
                    "Connected · waiting for messages"
                }
            } catch {
                await setTyping(false, in: chatGuid)
                if Self.isAFMGuardrailError(error) {
                    var tapbackFailure: String?
                    if let messageID, enableGuardrailTapbacks {
                        do {
                            try await sendEmphasizeTapback(to: messageID, in: chatGuid)
                        } catch {
                            tapbackFailure = error.localizedDescription
                        }
                        guardedMessageIDs[chatGuid] = messageID
                        UserDefaults.standard.set(guardedMessageIDs, forKey: "afmGuardedMessageIDs")
                    }
                    lastEvent = "AFM guardrail hit in \(chatGuid)"
                    if let tapbackFailure {
                        status = "AFM guardrail hit, but tapback failed: \(tapbackFailure)"
                    } else if messageID != nil && !enableGuardrailTapbacks {
                        status = "AFM guardrail hit; tapbacks are paused until the BlueBubbles helper is patched"
                    } else {
                        status = messageID == nil
                            ? "AFM guardrail hit; the triggering message ID was unavailable"
                            : "AFM guardrail marked; waiting for a reply to that message"
                    }
                    return
                }
                status = "Reply failed: \(error.localizedDescription)"
            }
        }
    }

    private func shouldAutoLeaveGroup(chatGuid: String, data: [String: Any]) -> Bool {
        guard !autoLeaveGroupParticipants.isEmpty else { return false }
        let chatRow = (data["chats"] as? [[String: Any]])?.first ?? data["chat"] as? [String: Any]
        let cachedChat = chats.first(where: { $0.guid == chatGuid })
        guard Self.isGroupChat(chatRow, guid: chatGuid) || cachedChat?.isGroup == true else { return false }

        var participants = cachedChat?.participantIdentifiers ?? []
        participants.append(contentsOf: Self.participantIdentifiers(from: chatRow))
        participants.append(contentsOf: Self.participantIdentifiers(from: data))
        if let senderID = Self.senderIdentifier(from: data) { participants.append(senderID) }
        return Self.hasMatchingPhone(participants, in: autoLeaveGroupParticipants)
    }

    private func refreshConversationFromMessage(_ data: [String: Any], chatGuid: String) {
        let chatRow = (data["chats"] as? [[String: Any]])?.first ?? data["chat"] as? [String: Any]
        let existingIndex = chats.firstIndex(where: { $0.guid == chatGuid })
        let existingChat = existingIndex.map { chats[$0] }
        let chatName = chatRow.map { Self.chatDisplayName(from: $0, fallback: chatGuid) }
            ?? existingChat?.name ?? chatGuid
        let messageText = Self.messageText(from: data) ?? ""
        let displayText = messageText.isEmpty ? "Media attachment" : messageText
        var chat = existingChat ?? BlueBubblesChat(guid: chatGuid, name: chatName, preview: displayText)
        chat.name = chatName
        chat.preview = displayText
        if let timestamp = (data["dateCreated"] as? NSNumber)?.doubleValue {
            chat.lastMessageTimestamp = timestamp
        } else if let timestamp = ((data["message"] as? [String: Any])?["dateCreated"] as? NSNumber)?.doubleValue {
            chat.lastMessageTimestamp = timestamp
        }
        chat.isGroup = Self.isGroupChat(chatRow, guid: chatGuid) || existingChat?.isGroup == true
        let participantIdentifiers = Self.participantIdentifiers(from: chatRow)
        if !participantIdentifiers.isEmpty { chat.participantIdentifiers = participantIdentifiers }
        if let existingIndex { chats[existingIndex] = chat }
        else { chats.insert(chat, at: 0) }

        guard selectedChatGuid == chatGuid else { return }
        guard let messageID = Self.webhookMessageGuid(from: data) else {
            Task { await openChat(chat) }
            return
        }
        guard !openChatMessages.contains(where: { $0.id == messageID }) else { return }
        let nested = data["message"] as? [String: Any] ?? data
        let senderID = Self.senderIdentifier(from: data) ?? chatGuid
        let message = BlueBubblesMessage(
            id: messageID,
            text: displayText,
            isFromMe: data["isFromMe"] as? Bool ?? nested["isFromMe"] as? Bool ?? false,
            chatGuid: chatGuid,
            chatName: chatName,
            senderID: senderID,
            senderName: Self.senderDisplayName(from: data) ?? senderID,
            isRead: nested["dateRead"] != nil && !(nested["dateRead"] is NSNull),
            timestamp: Self.messageTimestamp(from: data) ?? 0
        )
        openChatMessages.append(message)
    }

    private func incomingMediaImages(messageID: String?, webhookData: [String: Any]) async throws -> (images: [CGImage], containsVideo: Bool) {
        let chatGuid = Self.webhookChatGuid(from: webhookData) ?? ""
        let isWhatsApp = WhatsAppClient.isWhatsAppChat(chatGuid)
        var rows: [[String: Any]] = []
        if !isWhatsApp, let id = messageID {
            rows = (try? await apiQuery(path: "/api/v1/message/query", payload: ["guid": id, "limit": 1, "with": ["attachment"]])) ?? []
        }
        let row = rows.first ?? [:]
        let webhookMessage = webhookData["message"] as? [String: Any] ?? webhookData
        let attachments = row["attachments"] as? [[String: Any]] ?? row["attachment"] as? [[String: Any]]
            ?? webhookMessage["attachments"] as? [[String: Any]] ?? webhookMessage["attachment"] as? [[String: Any]] ?? []
        var images: [CGImage] = []
        var containsVideo = false
        for attachment in attachments.prefix(4) {
            guard let guid = attachment["guid"] as? String ?? attachment["attachmentGuid"] as? String,
                  let mime = attachment["mimeType"] as? String ?? attachment["mime_type"] as? String else { continue }
            guard mime.hasPrefix("image/") || mime.hasPrefix("video/") else { continue }
            let bytes: Data
            if guid.hasPrefix("wa:") {
                let parts = guid.split(separator: ":", maxSplits: 2).map(String.init)
                let waMsgID = parts.count > 1 ? parts[1] : (messageID ?? "")
                let waChat = parts.count > 2 ? parts[2] : chatGuid
                bytes = try await whatsAppClient.downloadMedia(messageID: waMsgID, chatGuid: waChat)
            } else {
                bytes = try await downloadAttachment(guid: guid)
            }
            if mime.hasPrefix("image/") {
                if let image = NSImage(data: bytes)?.cgImage(forProposedRect: nil, context: nil, hints: nil) { images.append(image) }
            } else {
                containsVideo = true
                images.append(contentsOf: try videoKeyframes(bytes: bytes, filename: attachment["transferName"] as? String ?? "clip.mov"))
            }
        }
        return (images, containsVideo)
    }

    private func downloadAttachment(guid: String) async throws -> Data {
        var components = try serverComponents()
        let safeGuid = guid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? guid
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/attachment/\(safeGuid)/download"
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else { throw BridgeError.noSupportedMedia }
        return data
    }

    private func videoKeyframes(bytes: Data, filename: String) throws -> [CGImage] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + URL(fileURLWithPath: filename).lastPathComponent)
        try bytes.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(asset.duration)
        guard duration.isFinite, duration > 0, duration <= 30 else { throw BridgeError.videoTooLong }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        let count = min(6, max(2, Int(ceil(duration / 3))))
        return (0..<count).compactMap { index in
            let seconds = duration * Double(index) / Double(max(1, count - 1))
            return try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil)
        }
    }

    private func recordRemoteExchangeEvent(actor: String, chatName: String, chatGuid: String, text: String) {
        let event: [String: Any] = ["id": nextRemoteExchangeEventID, "actor": actor, "chatName": chatName,
                                    "chatGuid": chatGuid, "text": text]
        remoteExchangeEvents.append(event)
        Task { await remoteServer?.sendPush(for: event) }
        nextRemoteExchangeEventID += 1
        if remoteExchangeEvents.count > 100 { remoteExchangeEvents.removeFirst(remoteExchangeEvents.count - 100) }
    }

    private func handleGroupSettingCommand(_ text: String, chatGuid: String) -> Bool {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard parts.count == 2 else { return false }
        let response: String
        if parts[0] == "!responsiveness", let value = GroupResponsiveness(rawValue: parts[1]) {
            groupResponsiveness[chatGuid] = value.rawValue
            UserDefaults.standard.set(groupResponsiveness, forKey: "groupChatResponsiveness")
            response = value == .always ? "rcGPT will respond to every message in this group." : "rcGPT will respond in this group only when called by name (rcGPT or rcGPT)."
        } else if parts[0] == "!context", let value = GroupContextPolicy(rawValue: parts[1]) {
            groupContextPolicy[chatGuid] = value.rawValue
            UserDefaults.standard.set(groupContextPolicy, forKey: "groupChatContextPolicy")
            if value == .never {
                contextExpiryTasks[chatGuid]?.cancel()
                contextExpiryTasks[chatGuid] = nil
            }
            response = switch value {
            case .never: "Automatic group chat deletion is off."
            case .fifteenMinutes: "The group chat will be deleted after 15 minutes of inactivity; each new message restarts the timer."
            case .afterEach: "The group chat will be deleted as soon as a message arrives."
            }
        } else { return false }
        let shouldSendGuide = needsGroupCommandGuide(chatGuid)
        Task {
            do {
                try await sendWelcomeMessagesIfNeeded(to: chatGuid)
                if shouldSendGuide { try await sendGroupCommandGuide(to: chatGuid) }
                try await send(response, to: chatGuid)
            }
            catch { status = "Group setting saved, but acknowledgement failed: \(error.localizedDescription)" }
        }
        return true
    }

    private static func isPersonality(_ personality: Personality, visibleTo senderID: String) -> Bool {
        if personality.visibility == .you {
            guard let creatorID = personality.creatorID, !creatorID.isEmpty else { return false }
            return creatorID.caseInsensitiveCompare(senderID) == .orderedSame
        }
        return true
    }

    /// Whether a personality should show up in "Available: ..." lists.
    /// unlis personalities can still be used by name, they just aren't advertised.
    private static func isPersonalityListed(_ personality: Personality) -> Bool {
        personality.visibility != .unlis
    }

    private func handlePersonalityCommand(_ text: String, chatGuid: String, senderID: String, senderName: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: \.isWhitespace)
        let command = parts.first?.lowercased()
        let pendingKey = "\(chatGuid)|\(senderID)"
        var available = availablePersonalities

        if let pendingID = pendingPersonalitySwitches[pendingKey], command != "!per", command != "!perc" {
            pendingPersonalitySwitches.removeValue(forKey: pendingKey)
            let reply = trimmed.lowercased()
            if reply == "yes" {
                chatPersonalities[chatGuid] = pendingID
                UserDefaults.standard.set(chatPersonalities, forKey: "chatPersonalities")
                Task {
                    try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                    try? await send("Personality set to \(pendingID).", to: chatGuid)
                }
                return true
            }
            if reply == "no" || reply == "!cancel" {
                Task { try? await send("Cancelled switching to \(pendingID).", to: chatGuid) }
                return true
            }
            // Anything else drops the pending switch and is handled as a normal message.
        }

        if command == "!perc" {
            pendingPersonalitySwitches.removeValue(forKey: pendingKey)
            guard parts.count > 1 else {
                Task {
                    try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                    try? await send("Choose a name with !perc <name>.", to: chatGuid)
                }
                return true
            }
            let name = parts.dropFirst().joined(separator: " ")
            if let existing = available.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) {
                Task {
                    try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                    try? await send("Personality \(existing.id) already exists. Choose another name with !perc <name>.", to: chatGuid)
                }
                return true
            }
            pendingPersonalityCreations[pendingKey] = PendingPersonalityCreation(step: .awaitingText(name: name))
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                try? await send("enter the text for \(name).", to: chatGuid)
            }
            return true
        }

        if command != "!per", let pending = pendingPersonalityCreations[pendingKey] {
            if trimmed.caseInsensitiveCompare("!cancel") == .orderedSame {
                pendingPersonalityCreations.removeValue(forKey: pendingKey)
                Task { try? await send("Cancelled creating personality.", to: chatGuid) }
                return true
            }
            switch pending.step {
            case .awaitingText(let name):
                guard !trimmed.isEmpty else {
                    Task { try? await send("enter the text for \(name).", to: chatGuid) }
                    return true
                }
                pendingPersonalityCreations[pendingKey] = PendingPersonalityCreation(
                    step: .awaitingVisibility(name: name, instructions: trimmed)
                )
                Task {
                    try? await send(
                        "type you if this personality is private, unlis if everyone can use it by name but it won't show in the list, anony if this personality is for everyone but you don't want them to know you, type ebody if you want others to see you made it",
                        to: chatGuid
                    )
                }
                return true
            case .awaitingVisibility(let name, let instructions):
                let visibility: PersonalityVisibility
                switch trimmed.lowercased() {
                case "you": visibility = .you
                case "unlis": visibility = .unlis
                case "anony": visibility = .anony
                case "ebody": visibility = .ebody
                default:
                    Task { try? await send("Please type you, unlis, anony, or ebody.", to: chatGuid) }
                    return true
                }
                pendingPersonalityCreations.removeValue(forKey: pendingKey)
                if available.contains(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) {
                    Task { try? await send("Personality \(name) already exists.", to: chatGuid) }
                    return true
                }
                let created = Personality(
                    id: name,
                    instructions: instructions,
                    visibility: visibility,
                    creatorID: senderID,
                    creatorName: senderName
                )
                available.append(created)
                if let data = try? JSONEncoder().encode(available) {
                    UserDefaults.standard.set(data, forKey: "aiPersonalitiesV1")
                }
                onPersonalitiesChanged?()
                let confirmation: String
                switch visibility {
                case .you:
                    confirmation = "Personality \(name) created (private)."
                case .unlis:
                    confirmation = "Personality \(name) created (unlisted). Anyone can use it with !per \(name), but it won't show in the list."
                case .anony:
                    confirmation = "Personality \(name) created (anonymous)."
                case .ebody:
                    confirmation = "Personality \(name) created by \(senderName)."
                }
                Task { try? await send(confirmation, to: chatGuid) }
                return true
            }
        }

        guard command == "!per" else { return false }
        let visible = available.filter { Self.isPersonality($0, visibleTo: senderID) }
        let listedNames = visible.filter { Self.isPersonalityListed($0) }.map(\.id).joined(separator: ", ")
        guard parts.count > 1 else {
            let names = listedNames
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                try? await send("Choose a personality with !per <name>. Available: \(names)", to: chatGuid)
            }
            return true
        }
        let requested = parts.dropFirst().joined(separator: " ")
        guard let match = visible.first(where: { $0.id.caseInsensitiveCompare(requested) == .orderedSame }) else {
            let names = listedNames
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                try? await send("Unknown personality. Available: \(names)", to: chatGuid)
            }
            return true
        }
        pendingPersonalitySwitches.removeValue(forKey: pendingKey)

        if let warning = match.warning?.trimmingCharacters(in: .whitespacesAndNewlines),
           !warning.isEmpty,
           chatPersonalities[chatGuid]?.caseInsensitiveCompare(match.id) != .orderedSame {
            pendingPersonalitySwitches[pendingKey] = match.id
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                try? await send("⚠️ \(warning)\n\nType yes to switch to \(match.id).", to: chatGuid)
            }
            return true
        }

        chatPersonalities[chatGuid] = match.id
        UserDefaults.standard.set(chatPersonalities, forKey: "chatPersonalities")
        let confirmation: String
        if match.visibility == .ebody,
           let creator = match.creatorName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !creator.isEmpty {
            confirmation = "Personality set to \(match.id) by \(creator)."
        } else {
            confirmation = "Personality set to \(match.id)."
        }
        Task {
            try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
            try? await send(confirmation, to: chatGuid)
        }
        return true
    }

    private func handleFilterCommand(_ text: String, chatGuid: String) -> Bool {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace)
        guard parts.first?.lowercased() == "!filter" else { return false }
        guard parts.count == 2, ["on", "off"].contains(parts[1].lowercased()) else {
            let current = chatPermissiveFilters[chatGuid] == false ? "off" : "on"
            Task {
                try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
                try? await send("Use !filter on or !filter off. Filter is currently \(current) in this chat.", to: chatGuid)
            }
            return true
        }
        let enabled = parts[1].lowercased() == "on"
        chatPermissiveFilters[chatGuid] = enabled
        UserDefaults.standard.set(chatPermissiveFilters, forKey: "chatPermissiveFilters")
        Task {
            try? await sendWelcomeMessagesIfNeeded(to: chatGuid)
            try? await send("Permissive model filter is \(enabled ? "on" : "off") in this chat.", to: chatGuid)
        }
        return true
    }

    private func sendGroupCommandGuide(to chatGuid: String) async throws {
        guard !groupCommandGuideMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try await send(groupCommandGuideMessage, to: chatGuid)
    }

    private func needsGroupCommandGuide(_ chatGuid: String) -> Bool {
        groupResponsiveness[chatGuid] == nil || groupContextPolicy[chatGuid] == nil
    }

    private func isCalledInGroup(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("rcgpt") || lower.contains("rcGPT")
    }

    private func applyGroupContextPolicy(chatGuid: String) {
        let policy = GroupContextPolicy(rawValue: groupContextPolicy[chatGuid] ?? GroupContextPolicy.never.rawValue) ?? .never
        guard policy != .never else { return }
        if policy == .afterEach {
            Task { do { try await deleteChat(chatGuid) } catch { status = "Could not delete group chat: \(error.localizedDescription)" } }
            return
        }
        contextExpiryTasks[chatGuid]?.cancel()
        contextExpiryTasks[chatGuid] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
            guard let self else { return }
            self.contextExpiryTasks[chatGuid] = nil
            do { try await self.deleteChat(chatGuid) }
            catch { self.status = "Could not delete group chat: \(error.localizedDescription)" }
        }
    }

    private func deleteChat(_ chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.deleteChat(chatGuid)
            return
        }
        var components = try serverComponents()
        let safeGuid = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/chat/\(safeGuid)"
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: data)) }
    }

    func queueImagePlaygroundRequest(
        description: String,
        to chatGuid: String,
        messageID: String? = nil,
        purpose: PendingImagePlaygroundRequest.Purpose = .image
    ) {
        let request = PendingImagePlaygroundRequest(prompt: description, chatGuid: chatGuid, messageID: messageID, purpose: purpose)
        if isImagePlaygroundBusy || pendingImagePlaygroundRequest != nil {
            queuedImagePlaygroundRequests.append(request)
            let position = queuedImagePlaygroundRequests.count
            status = "Image Playground is busy; request queued (#\(position) in line)."
            Task {
                try? await send("Image Playground is busy with another request. I added your image request to the queue; you're #\(position) in line.", to: chatGuid)
            }
            return
        }
        pendingImagePlaygroundRequest = request
        isImagePlaygroundBusy = true
        status = "Waiting for Image Playground to create an image…"
        lastEvent = "Image request queued for \(chatGuid)"
    }

    func finishCurrentImagePlaygroundRequest() {
        isImagePlaygroundBusy = false
        pendingImagePlaygroundRequest = queuedImagePlaygroundRequests.isEmpty ? nil : queuedImagePlaygroundRequests.removeFirst()
        isImagePlaygroundBusy = pendingImagePlaygroundRequest != nil
        if pendingImagePlaygroundRequest == nil {
            status = "Connected · waiting for messages"
        }
    }

    func setImagePlaygroundBusy(_ busy: Bool) {
        isImagePlaygroundBusy = busy
    }

    func sendImagePlaygroundResult(at url: URL, to chatGuid: String) async throws {
        try await sendAttachment(url, to: chatGuid)
        lastEvent = "Generated and sent an image to \(chatGuid)"
        status = "Image sent · waiting for messages"
    }

    func sendWatchFacePlaygroundResult(at url: URL, to chatGuid: String, clockPosition: WatchFaceClockPosition) async throws {
        let watchFaceURL = try WatchFaceBuilder.create(from: url, clockPosition: clockPosition)
        defer { try? FileManager.default.removeItem(at: watchFaceURL) }
        try await sendAttachment(
            data: Data(contentsOf: watchFaceURL),
            filename: watchFaceURL.lastPathComponent,
            contentType: "application/vnd.apple.watchface",
            to: chatGuid
        )
        try? await send("Tap to add", to: chatGuid)
        lastEvent = "Generated and sent an Apple Watch face to \(chatGuid)"
        status = "Watch face sent · waiting for messages"
    }

    func emphasizeBlockedImageRequest(messageID: String, chatGuid: String) async throws {
        try await sendEmphasizeTapback(to: messageID, in: chatGuid)
    }

    func loadAnalytics() async {
        guard !password.isEmpty else { analyticsStatus = "Add your BlueBubbles password in Settings."; return }
        isLoadingAnalytics = true
        analyticsStatus = "Loading the latest 1,000 messages…"
        defer { isLoadingAnalytics = false }
        do {
            analyticsMessages = try await fetchMessages(chatGuid: nil, limit: 1_000, offset: 0)
            analyticsStatus = "Based on the latest \(analyticsMessages.count) messages. Refresh to update."
        } catch {
            analyticsMessages = []
            analyticsStatus = "Could not load analytics: \(error.localizedDescription)"
        }
    }

    func searchRecentMessages(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            historyMessages = []
            historyStatus = "Enter a word or phrase to search."
            return
        }
        isSearchingHistory = true
        historyStatus = "Searching the latest 1,000 messages…"
        defer { isSearchingHistory = false }
        do {
            let messages = try await fetchMessages(chatGuid: nil, limit: 1_000, offset: 0)
            historyMessages = messages.filter { $0.text.localizedCaseInsensitiveContains(trimmed) }
            historyStatus = "Found \(historyMessages.count) matches in the latest \(messages.count) messages."
        } catch {
            historyMessages = []
            historyStatus = "Message search failed: \(error.localizedDescription)"
        }
    }

    private func fetchMessages(chatGuid: String?, limit: Int, offset: Int, includeMedia: Bool = false) async throws -> [BlueBubblesMessage] {
        if let chatGuid, WhatsAppClient.isWhatsAppChat(chatGuid) {
            return try await whatsAppClient.fetchMessages(chatGuid: chatGuid, limit: limit, offset: offset)
        }
        var payload: [String: Any] = ["limit": limit, "offset": offset, "sort": "DESC"]
        if let chatGuid { payload["chatGuid"] = chatGuid }
        if includeMedia { payload["with"] = ["attachment"] }
        let rows = try await apiQuery(path: "/api/v1/message/query", payload: payload)
        var reactions: [String: [BlueBubblesTapback]] = [:]
        for row in rows {
            guard let rawTarget = row["associatedMessageGuid"] as? String ?? row["associatedMessageGUID"] as? String,
                  let code = (row["associatedMessageType"] as? NSNumber)?.intValue else { continue }
            let target = rawTarget.components(separatedBy: "/").last ?? rawTarget
            let emojiByCode = [2000: "❤️", 2001: "👍", 2002: "👎", 2003: "😂", 2004: "‼️", 2005: "❓"]
            guard let emoji = emojiByCode[code] else { continue }
            reactions[target, default: []].append(BlueBubblesTapback(id: row["guid"] as? String ?? UUID().uuidString,
                emoji: emoji, sender: Self.senderDisplayName(from: row) ?? ""))
        }
        var messages: [BlueBubblesMessage] = []
        for row in rows {
            let text = row["text"] as? String ?? ""
            let attachments = row["attachments"] as? [[String: Any]] ?? row["attachment"] as? [[String: Any]] ?? []
            guard !text.isEmpty || !attachments.isEmpty else { continue }
            let chat = (row["chats"] as? [[String: Any]])?.first
            let guid = row["chatGuid"] as? String ?? chat?["guid"] as? String ?? ""
            var imageData: [Data] = []
            if includeMedia {
                for attachment in attachments.prefix(4) {
                    let mime = attachment["mimeType"] as? String ?? attachment["mime_type"] as? String ?? ""
                    guard mime.hasPrefix("image/"), let id = attachment["guid"] as? String ?? attachment["attachmentGuid"] as? String else { continue }
                    if let data = try? await downloadAttachment(guid: id) { imageData.append(data) }
                }
            }
            let targetID = row["guid"] as? String ?? UUID().uuidString
            messages.append(BlueBubblesMessage(id: targetID, text: text, isFromMe: row["isFromMe"] as? Bool ?? false,
                chatGuid: guid, chatName: chat?["displayName"] as? String ?? guid,
                senderID: Self.senderIdentifier(from: row) ?? guid,
                senderName: Self.senderDisplayName(from: row) ?? (Self.senderIdentifier(from: row) ?? guid),
                isRead: row["dateRead"] != nil && !(row["dateRead"] is NSNull),
                timestamp: (row["dateCreated"] as? NSNumber)?.doubleValue ?? 0,
                images: imageData, tapbacks: reactions[targetID] ?? []))
        }
        return messages
    }

    private func markChatAsRead(_ chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.markChatAsRead(chatGuid)
            return
        }
        var components = try serverComponents()
        let safeGuid = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/chat/\(safeGuid)/read"
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        // BlueBubbles documents `guid` as the canonical auth query key. Use it for
        // the Private API read endpoint, which can reject the `password` alias.
        components.queryItems?.append(URLQueryItem(name: "guid", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let (body, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: body))
        }
    }

    private func markReadAfterReply(_ chatGuid: String) async -> String? {
        guard sendReadReceipts else { return nil }
        do { try await markChatAsRead(chatGuid); return nil }
        catch { return error.localizedDescription }
    }

    private func refreshConversationForReceiptUpdate(_ data: [String: Any], eventType: String) {
        let chats = data["chats"] as? [[String: Any]] ?? []
        let message = data["message"] as? [String: Any]
        let nestedChats = message?["chats"] as? [[String: Any]] ?? []
        let chatGuid = data["chatGuid"] as? String
            ?? chats.first?["guid"] as? String
            ?? nestedChats.first?["guid"] as? String
            ?? (data["chat"] as? [String: Any])?["guid"] as? String
        lastEvent = eventType == "updated-message" ? "Message delivery or read status updated" : "Chat read status updated"
        guard let chatGuid, chatGuid == selectedChatGuid,
              let chat = chats.first(where: { $0["guid"] as? String == chatGuid })
                .map({ BlueBubblesChat(guid: chatGuid, name: Self.chatDisplayName(from: $0, fallback: chatGuid),
                                       preview: "", isGroup: Self.isGroupChat($0, guid: chatGuid)) })
                ?? self.chats.first(where: { $0.guid == chatGuid }) else { return }
        Task { await openChat(chat) }
    }

    private func apiQuery(path: String, payload: [String: Any]) async throws -> [[String: Any]] {
        var components = try serverComponents()
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (body, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: body))
        }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rows = json["data"] as? [[String: Any]] else { return [] }
        return rows
    }

    private static func senderDisplayName(from data: [String: Any]) -> String? {
        for key in ["handle", "sender"] {
            if let person = data[key] as? [String: Any] {
                for field in ["displayName", "name", "firstName", "address", "id"] {
                    if let value = person[field] as? String, !value.isEmpty { return value }
                }
            }
        }
        if let message = data["message"] as? [String: Any] {
            return senderDisplayName(from: message)
        }
        return nil
    }

    private static func senderIdentifier(from data: [String: Any]) -> String? {
        if let id = data["handleId"] as? String, !id.isEmpty { return id }
        for key in ["handle", "sender"] {
            if let person = data[key] as? [String: Any] {
                for field in ["id", "address", "uncanonicalizedId"] {
                    if let value = person[field] as? String, !value.isEmpty { return value }
                }
            }
        }
        if let message = data["message"] as? [String: Any] {
            return senderIdentifier(from: message)
        }
        return nil
    }

    private static func chatDisplayName(from row: [String: Any], fallback: String) -> String {
        for key in ["displayName", "chatName", "name"] {
            if let name = row[key] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
        }
        let participants = (row["participants"] as? [[String: Any]]) ?? (row["handles"] as? [[String: Any]]) ?? []
        let names = participants.compactMap { person -> String? in
            for key in ["displayName", "name", "firstName", "address", "id"] {
                if let value = person[key] as? String, !value.isEmpty { return value }
            }
            return nil
        }
        if !names.isEmpty { return names.joined(separator: ", ") }
        return fallback
    }

    private static func normalizedPhoneNumber(_ value: String) -> String? {
        let digits = phoneDigits(value)
        guard (7...15).contains(digits.count) else { return nil }
        return "+\(digits)"
    }

    private static func normalizedPhoneNumbers(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            guard let normalized = normalizedPhoneNumber(value),
                  seen.insert(phoneDigits(normalized)).inserted else { return nil }
            return normalized
        }
    }

    private static func phoneDigits(_ value: String) -> String {
        String(value.filter(\.isNumber))
    }

    private static func hasMatchingPhone(_ identifiers: [String], in configuredNumbers: [String]) -> Bool {
        let configuredDigits = Set(configuredNumbers.map { phoneDigits($0) }.filter { !$0.isEmpty })
        guard !configuredDigits.isEmpty else { return false }
        return identifiers.contains { identifier in
            configuredDigits.contains(phoneDigits(identifier))
        }
    }

    private static func participantIdentifiers(from row: [String: Any]?) -> [String] {
        guard let row else { return [] }
        let fields = ["address", "id", "uncanonicalizedId", "phoneNumber", "phone", "identifier", "handleId", "participantId"]
        var people = [row]
        var identifiers: [String] = []
        for key in ["participants", "handles"] {
            if let participants = row[key] as? [[String: Any]] {
                people.append(contentsOf: participants)
            } else if let stringIdentifiers = row[key] as? [String] {
                identifiers.append(contentsOf: stringIdentifiers)
            }
        }
        for key in ["participant", "handle", "sender"] {
            if let person = row[key] as? [String: Any] { people.append(person) }
            else if let identifier = row[key] as? String { people.append(["address": identifier]) }
        }
        identifiers.append(contentsOf: people.flatMap { person in
            fields.compactMap { person[$0] as? String }.filter { !$0.isEmpty }
        })
        return Array(Set(identifiers))
    }

    private static func messageTimestamp(from data: [String: Any]) -> TimeInterval? {
        let message = data["message"] as? [String: Any]
        guard let raw = (data["dateCreated"] as? NSNumber)?.doubleValue
                ?? (message?["dateCreated"] as? NSNumber)?.doubleValue,
              raw > 0 else { return nil }
        return raw > 100_000_000_000 ? raw / 1_000 : raw
    }

    private static func isGroupChat(_ row: [String: Any]?, guid: String) -> Bool {
        if guid.localizedCaseInsensitiveContains(";-;") { return false }
        if guid.localizedCaseInsensitiveContains(";+;") { return true }
        guard let row else { return false }
        if let isGroup = row["isGroup"] as? Bool { return isGroup }
        if let isGroup = row["isGroupChat"] as? Bool { return isGroup }
        if let style = row["style"] as? NSNumber { return style.intValue == 43 }
        let participants = (row["participants"] as? [[String: Any]]) ?? (row["handles"] as? [[String: Any]]) ?? []
        return participants.count > 2
    }

    private static func webhookChatGuid(from data: [String: Any]) -> String? {
        for key in ["chatGuid", "chatGUID"] {
            if let value = data[key] as? String, !value.isEmpty { return value }
        }
        if let chat = data["chat"] as? [String: Any] {
            for key in ["guid", "[auth-key]", "chatGuid"] {
                if let value = chat[key] as? String, !value.isEmpty { return value }
            }
        }
        if let chats = data["chats"] as? [[String: Any]], let chat = chats.first {
            for key in ["guid", "[auth-key]", "chatGuid"] {
                if let value = chat[key] as? String, !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func webhookMessageGuid(from data: [String: Any]) -> String? {
        for key in ["guid", "messageGuid", "messageGUID"] {
            if let value = data[key] as? String, !value.isEmpty { return value }
        }
        if let message = data["message"] as? [String: Any] {
            for key in ["guid", "messageGuid", "messageGUID"] {
                if let value = message[key] as? String, !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func isImageRequest(_ text: String) -> Bool {
        let value = text.lowercased()
        return ["generate an image", "generate a picture", "create an image", "create a picture",
                "make an image", "make a picture", "draw me", "draw a", "image of", "picture of"]
            .contains(where: value.contains)
    }

    private static func isWatchFaceRequest(_ text: String) -> Bool {
        let value = text.lowercased()
        return ["watch face", "watchface", "watch-face", "apple watch face", "face for my apple watch"]
            .contains(where: value.contains)
    }

    private static func watchFaceClockPosition(in text: String) -> WatchFaceClockPosition {
        let value = text.lowercased()
        if value.contains("clock at the bottom") || value.contains("time at the bottom") || value.contains("clock on the bottom") {
            return .bottom
        }
        return .top
    }

    private static func watchFaceImagePrompt(for request: String, clockPosition: WatchFaceClockPosition) -> String {
        """
        Create a single photorealistic, full-bleed portrait image for an wallpaper. Follow this requested subject and scene: \(request)
        Compose the image. Keep the \(clockPosition.rawValue) area calm and uncluttered so the digital clock is easy to read. Do not include a watch, clock, lettering, numbers, logos, borders, or interface elements.
        """
    }

    private static func batteryStatus() -> String {
        guard let powerInfo = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(powerInfo)?.takeRetainedValue() as? [CFTypeRef] else {
            return "not available"
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(powerInfo, source)?.takeUnretainedValue() as? [String: Any],
                  let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                  let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue,
                  maximum > 0 else { continue }
            let percent = Int((current / maximum * 100).rounded())
            let isCharging = description[kIOPSIsChargingKey] as? Bool ?? false
            let sourceState = description[kIOPSPowerSourceStateKey] as? String
            let state = isCharging ? "charging" : (sourceState == kIOPSACPowerValue ? "on power adapter" : "on battery")
            return "\(percent)% (\(state))"
        }
        return "not available (no battery detected)"
    }

    private func triggersContentFilter(_ text: String) -> Bool {
        let normalized = text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
            .reduce(into: "") { $0.append($1) }
        let words = Set(normalized.split(whereSeparator: \.isWhitespace).map(String.init))
        let terms = contentFilterTerms.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return terms.contains { term in
            let normalizedTerm = term.map { $0.isLetter || $0.isNumber ? $0 : " " }
                .reduce(into: "") { $0.append($1) }
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !normalizedTerm.isEmpty else { return false }
            if !normalizedTerm.contains(" ") { return words.contains(normalizedTerm) }
            return (" \(normalized) ").contains(" \(normalizedTerm) ")
        }
    }

    private func sendAttachment(_ fileURL: URL, to chatGuid: String) async throws {
        let contentType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        try await sendAttachment(data: Data(contentsOf: fileURL), filename: fileURL.lastPathComponent,
                                 contentType: contentType, to: chatGuid)
    }

    private func sendWelcome(to chatGuid: String) async throws {
        if !welcomeMessage.isEmpty { try await send(renderMessage(welcomeMessage), to: chatGuid) }
        // The contact card is a convenience. A missing or unsendable card must
        // not block the conversation reply or cause the welcome to repeat.
        guard let contactURL = Bundle.main.url(forResource: "rcGPT", withExtension: "vcf"),
              let contactData = try? Data(contentsOf: contactURL) else { return }
        try? await sendAttachment(data: contactData, filename: "rcGPT.vcf",
                                  contentType: "text/vcard", to: chatGuid)
    }

    private func sendWelcomeMessagesIfNeeded(to chatGuid: String) async throws {
        if !welcomedChats.contains(chatGuid) {
            try await sendWelcome(to: chatGuid)
            welcomedChats.insert(chatGuid)
            UserDefaults.standard.set(Array(welcomedChats), forKey: "welcomedChats")
        }
        if !commandWelcomedChats.contains(chatGuid) {
            if !commandWelcomeMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await send(commandWelcomeMessage, to: chatGuid)
            }
            commandWelcomedChats.insert(chatGuid)
            UserDefaults.standard.set(Array(commandWelcomedChats), forKey: "commandWelcomedChats")
        }
    }

    private func sendAttachment(data attachmentData: Data, filename: String, contentType: String,
                                to chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.sendAttachment(data: attachmentData, filename: filename, contentType: contentType, to: chatGuid)
            return
        }
        var components = try serverComponents()
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/message/attachment"
        components.queryItems = (components.queryItems ?? []).filter {
            $0.name != "password" && $0.name != "guid" && $0.name != "chatGuid"
        }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        // BlueBubbles Server truncates semicolon-containing chat GUIDs in multipart fields.
        components.queryItems?.append(URLQueryItem(name: "chatGuid", value: chatGuid))
        guard let url = components.url else { throw BridgeError.invalidServerURL }

        let boundary = "rcGPT-\(UUID().uuidString)"
        var body = Data()
        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        addField("tempGuid", "temp-\(UUID().uuidString)")
        addField("method", "apple-script")
        addField("name", filename)
        // The attachment endpoint requires this multipart field. Keep the query
        // copy too because some BlueBubbles versions truncate semicolon GUIDs
        // while parsing multipart form values.
        addField("chatGuid", chatGuid)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(attachmentData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (responseBody, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let reason = Self.apiErrorMessage(from: responseBody) ?? String(data: responseBody, encoding: .utf8)
            throw BridgeError.sendRejected(status: http.statusCode, reason: reason)
        }
    }

    private func send(_ text: String, to chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.sendText(text, to: chatGuid)
            return
        }
        var components = try serverComponents()
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/message/text"
        components.queryItems = (components.queryItems ?? []).filter { $0.name != "password" && $0.name != "guid" }
        components.queryItems?.append(URLQueryItem(name: "password", value: password))
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "chatGuid": chatGuid,
            "message": text,
            "tempGuid": "temp-\(UUID().uuidString)",
            "method": "apple-script"
        ])
        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let reason = Self.apiErrorMessage(from: responseData) ?? String(data: responseData, encoding: .utf8)
            throw BridgeError.sendRejected(status: http.statusCode, reason: reason)
        }
    }

    private func setTyping(_ typing: Bool, in chatGuid: String) async {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            await whatsAppClient.setTyping(typing, in: chatGuid)
            return
        }
        guard var components = try? serverComponents() else { return }
        let safeGuid = chatGuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatGuid
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v1/chat/\(safeGuid)/typing"
        components.queryItems = [URLQueryItem(name: "password", value: password)]
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.httpMethod = typing ? "POST" : "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if typing { request.httpBody = Data("{}".utf8) }
        _ = try? await URLSession.shared.data(for: request)
    }

    private static func isAFMGuardrailError(_ error: Error) -> Bool {
        let descriptions = [String(describing: error), error.localizedDescription]
            .map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
        return descriptions.contains { text in
            text.contains("guardrail") || (text.contains("safety") && text.contains("triggered"))
        }
    }

    private func sendEmphasizeTapback(to messageID: String, in chatGuid: String) async throws {
        if WhatsAppClient.isWhatsAppChat(chatGuid) {
            try await whatsAppClient.react(to: messageID, in: chatGuid, reaction: "emphasize")
            return
        }
        try await apiRequest(path: "/api/v1/message/react", payload: [
            "chatGuid": chatGuid,
            "selectedMessageGuid": messageID,
            "reaction": "emphasize",
            "reactionType": "emphasize",
            "partIndex": 0
        ])
    }

    private func apiRequest(path: String, payload: [String: Any]) async throws {
        var components = try serverComponents()
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
        components.queryItems = [URLQueryItem(name: "password", value: password)]
        guard let url = components.url else { throw BridgeError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (body, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError.sendRejected(status: http.statusCode, reason: Self.apiErrorMessage(from: body))
        }
    }

    private static func apiErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String { return message }
        return json["message"] as? String
    }

    private static func messageText(from data: [String: Any]) -> String? {
        if let message = data["message"] as? [String: Any], let text = message["text"] as? String { return text }
        if let text = data["text"] as? String { return text }
        if let text = data["message"] as? String { return text }
        return nil
    }

    private static func replyTargetGuid(from data: [String: Any]) -> String? {
        let message = data["message"] as? [String: Any] ?? data
        return message["associatedMessageGuid"] as? String
            ?? message["replyToGuid"] as? String
            ?? message["threadOriginatorGuid"] as? String
    }
}

private enum BridgeError: LocalizedError {
    case invalidServerURL
    case invalidResponse
    case sendRejected(status: Int, reason: String?)
    case noSupportedMedia
    case videoTooLong
    var errorDescription: String? {
        switch self {
        case .invalidServerURL: "The BlueBubbles server URL is invalid."
        case .invalidResponse: "BlueBubbles returned an invalid HTTP response."
        case .sendRejected(let status, let reason):
            "BlueBubbles rejected the reply (HTTP \(status)): \(reason ?? "No error details returned.")"
        case .noSupportedMedia:
            "I couldn't download or read the attached image or video."
        case .videoTooLong:
            "I can analyze videos up to 30 seconds long."
        }
    }
}

private enum KeychainPassword {
    private static let service = "com.local.rcGPT.bluebubbles"
    private static let account = "server-password"

    static func load() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }
}

private final class BlueBubblesWebhookReceiver: @unchecked Sendable {
    private let port: NWEndpoint.Port
    private let acceptedPaths: Set<String>
    private let label: String
    private let queue = DispatchQueue(label: "com.local.rcGPT.webhook")
    private let handler: (Data) -> Void
    private var listener: NWListener?
    var onState: ((String) -> Void)?

    init(port: NWEndpoint.Port, acceptedPaths: Set<String> = ["/", "/bluebubbles", "/whatsapp"], label: String = "Webhook", handler: @escaping (Data) -> Void) {
        self.port = port
        self.acceptedPaths = acceptedPaths
        self.label = label
        self.handler = handler
    }

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: port)
            // requiredLocalEndpoint carries both the loopback host and port;
            // passing the port a second time to NWListener can fail with EINVAL.
            let listener = try NWListener(using: parameters, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.receive(connection, buffer: Data())
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.onState?("\(self.label) listening at http://127.0.0.1:\(self.port.rawValue)/")
                case .failed(let error): self.onState?("\(self.label) listener failed on port \(self.port.rawValue) (it may be in use). \(error.localizedDescription)")
                default: break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onState?("Could not start \(label.lowercased()) listener: \(error.localizedDescription)")
        }
    }

    func stop() { listener?.cancel(); listener = nil }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var accumulated = buffer
            if let chunk { accumulated.append(chunk) }
            if error != nil || complete { connection.cancel(); return }
            if let request = Self.extractRequest(from: accumulated) {
                let accepted = self.acceptedPaths.contains(request.path)
                let status = accepted ? "200 OK" : "404 Not Found"
                let body = accepted ? "OK" : "Not Found"
                let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                if accepted && request.method == "POST" { self.handler(request.body) }
                return
            }
            if accumulated.count < 1_000_000 { self.receive(connection, buffer: accumulated) }
            else { connection.cancel() }
        }
    }

    private static func extractRequest(from data: Data) -> (method: String, path: String, body: Data)? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter),
              let header = String(data: data[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let contentLength = lines.first(where: { $0.lowercased().hasPrefix("content-length:") })
            .flatMap { Int($0.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
        let bodyStart = range.upperBound
        guard data.count - bodyStart >= contentLength else { return nil }
        return (String(parts[0]), String(parts[1]), Data(data[bodyStart..<(bodyStart + contentLength)]))
    }
}

private extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
