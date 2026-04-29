//
//  CompanionManager.swift
//  gerer-buddy
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AVFoundation
import Combine
import CoreGraphics
import Foundation
import PostHog
import ScreenCaptureKit
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
    case silentInput
}

enum BuddyAgentTaskState: Equatable {
    case planning
    case running
    case completed
    case failed
    case cancelled
}

enum BuddyRequestIntent: Equatable {
    case conversationalQuestion
    case guidedTutorial
    case backgroundSystemTask
    case singleTurnAction
}

struct BuddyAgentTask: Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    var title: String
    var statusText: String
    var state: BuddyAgentTaskState
    var stepIndex: Int
    var maxStepCount: Int
}

/// Connection status for an MCP server.
enum MCPServerStatus: Equatable {
    case connecting
    case connected
    case offline
    case error(String)
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false
    @Published var streamingResponseText: String = ""
    @Published var displayResponseText: String = ""
    @Published var silentInputText: String = ""
    private var lastStreamingDisplayUpdateAt: Date = .distantPast
    private let streamingDisplayUpdateMinimumInterval: TimeInterval = 1.0 / 20.0

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from Grok's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?

    // MARK: - Onboarding Video State (shared across all screen overlays)

    @Published var onboardingVideoPlayer: AVPlayer?
    @Published var showOnboardingVideo: Bool = false
    @Published var onboardingVideoOpacity: Double = 0.0
    private var onboardingVideoEndObserver: NSObjectProtocol?
    private var onboardingDemoTimeObserver: Any?

    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the onboarding video ends.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    // MARK: - Onboarding Music

    private var onboardingMusicPlayer: AVAudioPlayer?
    private var onboardingMusicFadeTimer: Timer?

    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager = OverlayWindowManager()
    /// Discovery and activation state for Model Context Protocol servers
    /// configured on the user's machine. Reads Claude Desktop's config file
    /// and lets the user toggle which ones the buddy is allowed to reference.
    let mcpRegistry = MCPRegistry()

    /// Active clients for currently enabled MCP servers.
    private var mcpClients: [String: MCPClient] = [:]
    /// All tools discovered across all activated MCP servers.
    /// Updated whenever a server is toggled or rescanned.
    @Published private(set) var availableMCPTools: [String: [MCPTool]] = [:]
    /// Connection status for each activated server.
    @Published private(set) var mcpServerStatuses: [String: MCPServerStatus] = [:]
    /// The last connect or tool-call error message per server, surfaced
    /// inline in the panel so the user can see *why* a server is offline
    /// without having to dig through the Xcode console.
    @Published private(set) var mcpServerLastErrors: [String: String] = [:]

    /// Short, funny thoughts the buddy displays while wandering during idle periods.
    /// Updated dynamically based on user conversations to give the buddy personality.
    @Published var personalityPhrases: [String] = [
        "I'm just lookin' around...",
        "This screen is huge!",
        "Found a dusty pixel right here.",
        "What does this button do?",
        "Cloudy with a chance of buddy.",
        "Just vibing.",
        "Are we still working?",
        "I like this spot.",
        "Nice view from up here.",
        "Is it 5 PM yet?",
        "Nice wallpaper!",
        "Are you still there?",
        "So many windows...",
        "Just taking a stroll."
    ]

    /// Base URL for the Cloudflare Worker proxy. All API requests route
    /// through this so keys never ship in the app binary.
    private static let workerBaseURL = AppBundleConfiguration.stringValue(forKey: "GererBuddyWorkerBaseURL")
        ?? "http://127.0.0.1:8787"
    private static let workerProxyToken = AppBundleConfiguration.stringValue(forKey: "GererBuddyWorkerProxyToken")

    private lazy var grokAPI: GrokAPI = {
        return GrokAPI(
            proxyURL: "\(Self.workerBaseURL)/chat",
            model: selectedModel,
            proxyAuthorizationToken: Self.workerProxyToken
        )
    }()

    private lazy var elevenLabsTTSClient: ElevenLabsTTSClient = {
        return ElevenLabsTTSClient(
            proxyURL: "\(Self.workerBaseURL)/tts",
            proxyAuthorizationToken: Self.workerProxyToken
        )
    }()

    /// Persistent log of past sessions. Replaces the previous
    /// in-memory `conversationHistory` array — the current session's
    /// most recent turns still feed back into the API call (capped at
    /// `BuddySessionStore.maxReplayedTurns`), and the panel's Sessions
    /// tab reads this to render history across launches.
    let sessionStore = BuddySessionStore()

    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately.
    private var currentResponseTask: Task<Void, Never>?
    /// Background worker task for system actions. Kept separate from normal
    /// responses so the main buddy can still answer while the worker runs.
    private var currentWorkerAgentTask: Task<Void, Never>?

    private var shortcutTransitionCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var mcpRegistryCancellable: AnyCancellable?
    private var mcpRetryTimer: Timer?
    private var isRefreshingMCPTools = false
    private var notifiedConnectedMCPServerIds: Set<String> = []
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?

    @Published private(set) var isTutorialSequenceRunning: Bool = false
    @Published private(set) var currentTutorialStep: Int = 0
    @Published private(set) var currentTutorialTotalSteps: Int = 0
    @Published private(set) var isPanelTextInputActive: Bool = false

    var shouldAllowIdleWandering: Bool {
        Self.shouldAllowIdleWandering(
            voiceState: voiceState,
            isPanelTextInputActive: isPanelTextInputActive,
            hasResponseTask: currentResponseTask != nil,
            hasWorkerAgentTask: currentWorkerAgentTask != nil,
            isAgentLoopRunning: isAgentLoopRunning,
            isTutorialSequenceRunning: isTutorialSequenceRunning,
            hasDetectedElement: detectedElementScreenLocation != nil
        )
    }

    func setPanelTextInputActive(_ active: Bool) {
        isPanelTextInputActive = active
    }

    static func shouldAllowIdleWandering(
        voiceState: CompanionVoiceState,
        isPanelTextInputActive: Bool,
        hasResponseTask: Bool,
        hasWorkerAgentTask: Bool,
        isAgentLoopRunning: Bool,
        isTutorialSequenceRunning: Bool,
        hasDetectedElement: Bool
    ) -> Bool {
        voiceState == .idle
            && !isPanelTextInputActive
            && !hasResponseTask
            && !hasWorkerAgentTask
            && !isAgentLoopRunning
            && !isTutorialSequenceRunning
            && !hasDetectedElement
    }

    /// True when all three required permissions (accessibility, screen recording,
    /// microphone) are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// The Grok model used for voice responses. Only meaningful when
    /// `selectedProvider == .grok`. Persisted to UserDefaults under the
    /// historical `selectedClaudeModel` key for backwards compatibility.
    @Published var selectedModel: String = UserDefaults.standard.string(forKey: "selectedClaudeModel") ?? "grok-4.20"

    func setSelectedModel(_ model: String) {
        selectedModel = model
        UserDefaults.standard.set(model, forKey: "selectedClaudeModel")
        // Only push the model id into grokAPI if we're actually pointed
        // at xAI right now; otherwise the local-server config owns that.
        if selectedProvider == .grok {
            grokAPI.model = model
            applyProviderToAPIClient()
        }
    }

    // MARK: - LLM Provider (Grok vs Local)

    /// Which backend the buddy is currently calling. `grok` routes
    /// through the Cloudflare Worker proxy as before; `local` points
    /// the same OpenAI-compatible client at a user-configured local
    /// server (e.g. LM Studio at http://127.0.0.1:1234).
    enum BuddyLLMProvider: String, Codable, CaseIterable {
        case grok
        case local
    }

    /// One user-configured local OpenAI-compatible endpoint. We persist
    /// a list so the user can have several servers (LM Studio on this
    /// Mac, ollama on another, etc.) and switch between them.
    struct LocalModelConfig: Codable, Identifiable, Equatable {
        let id: String
        var displayName: String
        /// Host portion only, e.g. "127.0.0.1" or "192.168.1.50".
        var host: String
        /// Port number, e.g. 1234 for LM Studio's default.
        var port: Int
        /// The model id to send in the request body. For LM Studio this
        /// matches the model identifier shown in its server panel
        /// (e.g. "qwen/qwen3.5-9b").
        var modelID: String

        /// Resolved chat-completions URL, OpenAI-style.
        var chatCompletionsURL: String {
            "http://\(host):\(port)/v1/chat/completions"
        }
    }

    @Published var selectedProvider: BuddyLLMProvider = {
        if let raw = UserDefaults.standard.string(forKey: "selectedLLMProvider"),
           let provider = BuddyLLMProvider(rawValue: raw) {
            return provider
        }
        return .grok
    }()

    @Published var localModels: [LocalModelConfig] = {
        guard let data = UserDefaults.standard.data(forKey: "localModelConfigs"),
              let decoded = try? JSONDecoder().decode([LocalModelConfig].self, from: data) else {
            return []
        }
        return decoded
    }()

    @Published var selectedLocalModelId: String? = UserDefaults.standard.string(forKey: "selectedLocalModelId")

    func setSelectedProvider(_ provider: BuddyLLMProvider) {
        selectedProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "selectedLLMProvider")
        applyProviderToAPIClient()
    }

    /// Add a new local model entry and immediately select it as active.
    /// Generates a stable id from a timestamp so the entry is reorderable
    /// and removable independent of host/port edits.
    @discardableResult
    func addLocalModel(displayName: String, host: String, port: Int, modelID: String) -> LocalModelConfig {
        let id = "local-\(Int(Date().timeIntervalSince1970 * 1000))"
        let entry = LocalModelConfig(
            id: id,
            displayName: displayName.isEmpty ? "\(host):\(port)" : displayName,
            host: host,
            port: port,
            modelID: modelID
        )
        localModels.append(entry)
        persistLocalModels()
        selectedLocalModelId = entry.id
        UserDefaults.standard.set(entry.id, forKey: "selectedLocalModelId")
        if selectedProvider == .local {
            applyProviderToAPIClient()
        }
        return entry
    }

    func removeLocalModel(id: String) {
        localModels.removeAll { $0.id == id }
        persistLocalModels()
        if selectedLocalModelId == id {
            selectedLocalModelId = localModels.first?.id
            UserDefaults.standard.set(selectedLocalModelId, forKey: "selectedLocalModelId")
        }
        if selectedProvider == .local {
            applyProviderToAPIClient()
        }
    }

    func selectLocalModel(id: String) {
        guard localModels.contains(where: { $0.id == id }) else { return }
        selectedLocalModelId = id
        UserDefaults.standard.set(id, forKey: "selectedLocalModelId")
        if selectedProvider == .local {
            applyProviderToAPIClient()
        }
    }

    private func persistLocalModels() {
        if let encoded = try? JSONEncoder().encode(localModels) {
            UserDefaults.standard.set(encoded, forKey: "localModelConfigs")
        }
    }

    /// Repoints the OpenAI-compatible chat client at whichever backend
    /// is currently selected. Called whenever the provider, the active
    /// local model, or the Grok model id changes.
    private func applyProviderToAPIClient() {
        switch selectedProvider {
        case .grok:
            if let url = URL(string: "\(Self.workerBaseURL)/chat") {
                grokAPI.apiURL = url
            }
            grokAPI.proxyAuthorizationToken = Self.workerProxyToken
            grokAPI.model = selectedModel
            print("🔀 LLM provider: Grok via worker (\(selectedModel))")
        case .local:
            guard let activeId = selectedLocalModelId,
                  let entry = localModels.first(where: { $0.id == activeId }),
                  let url = URL(string: entry.chatCompletionsURL) else {
                print("🔀 LLM provider: Local selected but no model configured — falling back to Grok routing for this call")
                return
            }
            grokAPI.apiURL = url
            grokAPI.proxyAuthorizationToken = nil
            grokAPI.model = entry.modelID
            print("🔀 LLM provider: Local \(entry.displayName) → \(entry.chatCompletionsURL) (\(entry.modelID))")
        }
    }

    /// User preference for whether the Gerer Buddy cursor should be shown.
    /// When toggled off, the overlay is hidden and push-to-talk is disabled.
    /// Persisted to UserDefaults so the choice survives app restarts.
    @Published var isGererBuddyCursorEnabled: Bool = UserDefaults.standard.object(forKey: "isGererBuddyCursorEnabled") == nil
        ? true
        : UserDefaults.standard.bool(forKey: "isGererBuddyCursorEnabled")

    func setGererBuddyCursorEnabled(_ enabled: Bool) {
        isGererBuddyCursorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isGererBuddyCursorEnabled")
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        } else {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }
    /// Whether Silent Mode is enabled. When true, the hotkey activates text input
    /// instead of voice recording.
    @Published var isSilentModeEnabled: Bool = UserDefaults.standard.bool(forKey: "isSilentModeEnabled")

    func setSilentModeEnabled(_ enabled: Bool) {
        isSilentModeEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isSilentModeEnabled")
    }

    /// Whether the buddy is allowed to take control of the mouse and run a
    /// multi-step agent loop (perceive → act → re-screenshot → repeat) until
    /// the requested task is done. Default off — opt-in. When false, behavior
    /// is the original single-turn pointing/click flow.
    @Published var isMouseTakeoverEnabled: Bool = UserDefaults.standard.bool(forKey: "isMouseTakeoverEnabled")

    /// Whether the buddy is allowed to run shell commands on the user's
    /// behalf. Default off and gated to an opt-in toggle. When on, the
    /// system prompt invites the model to emit `[SHELL: ...]` directives
    /// which the executor classifies, optionally counts down on, and runs.
    @Published var isComputerUseEnabled: Bool = UserDefaults.standard.bool(forKey: "isComputerUseEnabled")

    /// Whether idle wandering should comment on the current screen instead
    /// of pulling from the generic personality phrase pool.
    @Published var isScreenAwareWanderingEnabled: Bool = UserDefaults.standard.bool(forKey: "isScreenAwareWanderingEnabled")

    /// Single shared shell executor. Single-flight: only one command runs
    /// at a time, and a hotkey-cancel from `handleShortcutTransition`
    /// terminates whatever's pending or running.
    let computerUseExecutor = ComputerUseExecutor()

    /// While a command is in its cancel-window countdown, this holds the
    /// remaining seconds (3 → 2 → 1) so the panel can render a clear
    /// "running `cmd` in 2s — press ctrl+option to cancel" status.
    /// Zero means no countdown is active.
    @Published private(set) var pendingShellCommand: String? = nil
    @Published private(set) var pendingShellCountdownSeconds: Int = 0
    @Published private(set) var lastShellOutput: String = ""

    func setComputerUseEnabled(_ enabled: Bool) {
        isComputerUseEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isComputerUseEnabled")
        if !enabled {
            // Toggling off mid-flight should kill anything pending.
            computerUseExecutor.cancelAll(reason: "computer use disabled")
            pendingShellCommand = nil
            pendingShellCountdownSeconds = 0
        }
    }

    func setScreenAwareWanderingEnabled(_ enabled: Bool) {
        isScreenAwareWanderingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isScreenAwareWanderingEnabled")
    }

    func setMouseTakeoverEnabled(_ enabled: Bool) {
        isMouseTakeoverEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isMouseTakeoverEnabled")
        if !enabled {
            // Cancel any in-flight agent loop when the user flips the toggle off.
            currentResponseTask?.cancel()
            currentResponseTask = nil
            currentWorkerAgentTask?.cancel()
            currentWorkerAgentTask = nil
            finishActiveAgentTask(state: .cancelled, statusText: "Agent Mode was turned off.")
            isAgentLoopRunning = false
            currentAgentStep = 0
            agentPlanText = nil
        }
    }

    /// True while a multi-step Agent Mode loop is iterating. Drives the panel's
    /// progress row so the user can see "Step 2/8 — clicking save".
    @Published private(set) var isAgentLoopRunning: Bool = false

    /// The current step number of the active agent loop (1-based). Zero when idle.
    @Published private(set) var currentAgentStep: Int = 0

    /// The maximum number of agent steps before the loop bails out. Hard-coded
    /// to keep cost and runaway risk bounded.
    private static let maxAgentLoopSteps: Int = 8

    /// Default settle delay between executing an action and re-screenshotting,
    /// in nanoseconds. Many real UI transitions (menus opening, app switches,
    /// dialog rendering) take 500-800ms to fully paint, and screenshotting
    /// before they finish leaves the model staring at a stale frame and
    /// thinking the click failed. 800ms strikes a balance between responsiveness
    /// and reliability; the model can override with [WAIT:ms] for slower flows.
    private static let agentLoopSettleDelayNanos: UInt64 = 800_000_000
    private static let maxTutorialSteps: Int = 8

    /// One-line plan text from the very first turn of an agent loop, e.g.
    /// "1) open settings 2) click sound 3) raise volume". Surfaced in the panel
    /// while the loop is running so the user can see what's intended.
    @Published private(set) var agentPlanText: String?

    /// The latest short status string for the current agent step, e.g.
    /// "clicking save". Populated from the spoken text on each iteration.
    @Published private(set) var currentAgentStatusText: String = ""

    /// The visible worker buddy shown when Agent Mode delegates a task.
    /// This is separate from the main cursor buddy so the user can see that a
    /// task is running in its own sub-agent instead of feeling like the normal
    /// cursor got hijacked.
    @Published private(set) var activeAgentTask: BuddyAgentTask?

    func cancelSilentInput() {
        if voiceState == .silentInput {
            voiceState = .idle
            silentInputText = ""
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    @Published var hasCompletedOnboarding: Bool = true

    /// Whether the user has submitted their email during onboarding.
    @Published var hasSubmittedEmail: Bool = true

    /// Submits the user's email to FormSpark and identifies them in PostHog.
    func submitEmail(_ email: String) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else { return }

        hasSubmittedEmail = true
        UserDefaults.standard.set(true, forKey: "hasSubmittedEmail")

        // Identify user in PostHog
        PostHogSDK.shared.identify(trimmedEmail, userProperties: [
            "email": trimmedEmail
        ])

        // Submit to FormSpark
        Task {
            var request = URLRequest(url: URL(string: "https://submit-form.com/RWbGJxmIs")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["email": trimmedEmail])
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    func start() {
        refreshAllPermissions()
        mcpRegistry.discoverServers()
        startMCPRetryTimer()
        // Each app launch starts a fresh session, even if the last
        // session was minutes ago. The on-disk store still contains
        // every prior session for the panel's Sessions tab to browse.
        sessionStore.startFreshSession()
        print("🔑 Gerer Buddy start — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        // Observe MCP activation changes to refresh tools automatically
        mcpRegistryCancellable = mcpRegistry.$activatedServerIds
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { [weak self] in
                    await self?.refreshMCPTools()
                }
            }

        // Eagerly touch the Grok API so its TLS warmup handshake completes
        // well before the onboarding demo fires at ~40s into the video.
        _ = grokAPI

        // Repoint the API client at whichever provider was active last
        // session (Grok via worker, or a local LM Studio endpoint).
        applyProviderToAPIClient()

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isGererBuddyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
    }

    /// Periodically retries any MCP servers that failed to connect.
    private func startMCPRetryTimer() {
        mcpRetryTimer?.invalidate()
        // Retry every 60 seconds.
        mcpRetryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.retryFailedMCPServers()
            }
        }
    }

    private func retryFailedMCPServers() async {
        guard currentResponseTask == nil,
              currentWorkerAgentTask == nil,
              !isAgentLoopRunning,
              !isTutorialSequenceRunning else {
            return
        }
        let failedIds = mcpServerLastErrors.keys.filter { mcpRegistry.activatedServerIds.contains($0) }
        guard !failedIds.isEmpty else { return }

        print("🧩 CompanionManager: auto-retrying \(failedIds.count) failed MCP servers...")
        await refreshMCPTools(serverIdsToRefresh: Set(failedIds), force: true)
    }

    /// Re-fetches the list of tools from all activated MCP servers.
    func refreshMCPTools(serverIdsToRefresh: Set<String>? = nil, force: Bool = false) async {
        guard !isRefreshingMCPTools else { return }
        isRefreshingMCPTools = true
        defer { isRefreshingMCPTools = false }

        let activeIds = mcpRegistry.activatedServerIds
        let activeServers = mcpRegistry.servers.filter { server in
            activeIds.contains(server.id)
                && (serverIdsToRefresh == nil || serverIdsToRefresh?.contains(server.id) == true)
        }

        // Remove clients for servers that are no longer active. Tear them
        // down properly so any subprocess gets terminated.
        for id in mcpClients.keys where !activeIds.contains(id) {
            mcpClients[id]?.disconnect()
            mcpClients.removeValue(forKey: id)
            availableMCPTools.removeValue(forKey: id)
            mcpServerStatuses.removeValue(forKey: id)
            mcpServerLastErrors.removeValue(forKey: id)
            notifiedConnectedMCPServerIds.remove(id)
        }

        // Initialize clients and fetch tools for newly-active servers.
        for server in activeServers {
            if mcpClients[server.id] == nil {
                let client = MCPClient(server: server)
                mcpClients[server.id] = client
            }

            if let client = mcpClients[server.id] {
                if !force,
                   mcpServerStatuses[server.id] == .connected,
                   availableMCPTools[server.id]?.isEmpty == false {
                    continue
                }
                let previousStatus = mcpServerStatuses[server.id]
                mcpServerStatuses[server.id] = .connecting
                mcpServerLastErrors[server.id] = nil
                do {
                    let tools = try await client.listTools()
                    availableMCPTools[server.id] = tools
                    mcpServerStatuses[server.id] = .connected
                    mcpServerLastErrors[server.id] = nil
                    print("✅ MCP: Connected to \(server.displayName) (\(tools.count) tools)")
                    if previousStatus != .connected || !notifiedConnectedMCPServerIds.contains(server.id) {
                        notifiedConnectedMCPServerIds.insert(server.id)
                        showBuddyNotification("connected to \(server.displayName) with \(tools.count) tools.")
                    }
                } catch {
                    mcpServerStatuses[server.id] = .offline
                    notifiedConnectedMCPServerIds.remove(server.id)
                    var errMsg = error.localizedDescription
                    if MCPRegistry.isBlenderServer(server) {
                        errMsg += " (Tip: Ensure Blender is running with the addon enabled)"
                    }
                    mcpServerLastErrors[server.id] = errMsg
                    let target: String = {
                        switch server.transport {
                        case .stdio: return "stdio: \(server.command) \(server.arguments.joined(separator: " "))"
                        case .sse:   return "sse: \(server.url ?? "?")"
                        }
                    }()
                    print("🔌 MCP: \(server.displayName) is offline or unreachable [\(target)] — \(error.localizedDescription)")
                }
            }
        }
    }

    /// Focuses the overlay window on the screen where the cursor is currently located.
    /// Used when entering Silent Mode to ensure the text field receives keyboard input.
    func focusWindowForSilentInput() {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            overlayWindowManager.focusWindow(onScreen: screen)
        }
    }

    private func showBuddyNotification(_ message: String) {
        guard voiceState == .idle,
              currentResponseTask == nil,
              currentWorkerAgentTask == nil,
              !isAgentLoopRunning,
              !isTutorialSequenceRunning else {
            return
        }

        if !isOverlayVisible && isGererBuddyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }

        streamingResponseText = message
        displayResponseText = message
        voiceState = .responding

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self,
                  self.displayResponseText == message,
                  self.voiceState == .responding else {
                return
            }
            self.voiceState = .idle
            self.scheduleTransientHideIfNeeded()
        }
    }

    /// Called by BlueCursorView after the buddy finishes its pointing
    /// animation and returns to cursor-following mode.
    /// Triggers the onboarding sequence — dismisses the panel and restarts
    /// the overlay so the welcome animation and intro video play.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .gererBuddyDismissPanel, object: nil)

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true

        GererBuddyAnalytics.trackOnboardingStarted()

        // Play Besaid theme at 60% volume, fade out after 1m 30s
        startOnboardingMusic()

        // Show the overlay for the first time — isFirstAppearance triggers
        // the welcome animation and onboarding video
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation and video.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .gererBuddyDismissPanel, object: nil)
        GererBuddyAnalytics.trackOnboardingReplayed()
        startOnboardingMusic()
        // Tear down any existing overlays and recreate with isFirstAppearance = true
        overlayWindowManager.hasShownOverlayBefore = false
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    private func stopOnboardingMusic() {
        onboardingMusicFadeTimer?.invalidate()
        onboardingMusicFadeTimer = nil
        onboardingMusicPlayer?.stop()
        onboardingMusicPlayer = nil
    }

    private func startOnboardingMusic() {
        stopOnboardingMusic()
        guard let musicURL = Bundle.main.url(forResource: "ff", withExtension: "mp3") else {
            print("⚠️ Gerer Buddy: ff.mp3 not found in bundle")
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: musicURL)
            player.volume = 0.3
            player.play()
            self.onboardingMusicPlayer = player

            // After 1m 30s, fade the music out over 3s
            onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
                self?.fadeOutOnboardingMusic()
            }
        } catch {
            print("⚠️ Gerer Buddy: Failed to play onboarding music: \(error)")
        }
    }

    private func fadeOutOnboardingMusic() {
        guard let player = onboardingMusicPlayer else { return }

        let fadeSteps = 30
        let fadeDuration: Double = 3.0
        let stepInterval = fadeDuration / Double(fadeSteps)
        let volumeDecrement = player.volume / Float(fadeSteps)
        var stepsRemaining = fadeSteps

        onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { [weak self] timer in
            stepsRemaining -= 1
            player.volume -= volumeDecrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.stop()
                self?.onboardingMusicPlayer = nil
                self?.onboardingMusicFadeTimer = nil
            }
        }
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()
        mcpRetryTimer?.invalidate()
        mcpRetryTimer = nil

        currentResponseTask?.cancel()
        currentResponseTask = nil
        currentWorkerAgentTask?.cancel()
        currentWorkerAgentTask = nil
        shortcutTransitionCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission
        let previouslyHadAll = allPermissionsGranted

        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        hasScreenRecordingPermission = WindowPositionManager.hasScreenRecordingPermission()

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Track individual permission grants as they happen
        if !previouslyHadAccessibility && hasAccessibilityPermission {
            GererBuddyAnalytics.trackPermissionGranted(permission: "accessibility")
        }
        if !previouslyHadScreenRecording && hasScreenRecordingPermission {
            GererBuddyAnalytics.trackPermissionGranted(permission: "screen_recording")
        }
        if !previouslyHadMicrophone && hasMicrophonePermission {
            GererBuddyAnalytics.trackPermissionGranted(permission: "microphone")
        }
        // Screen content permission is persisted — once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission {
            hasScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        }

        if !previouslyHadAll && allPermissionsGranted {
            GererBuddyAnalytics.trackAllPermissionsGranted()
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content — a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result — width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")
                    GererBuddyAnalytics.trackPermissionGranted(permission: "screen_content")

                    // If onboarding was already completed, show the cursor overlay now
                    if hasCompletedOnboarding && allPermissionsGranted && !isOverlayVisible && isGererBuddyCursorEnabled {
                        overlayWindowManager.hasShownOverlayBefore = true
                        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                        isOverlayVisible = true
                    }
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Private

    /// Triggers the system microphone prompt if the user has never been asked.
    /// Once granted/denied the status sticks and polling picks it up.
    private func promptForMicrophoneIfNotDetermined() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                self?.hasMicrophonePermission = granted
            }
        }
    }

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until streaming finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else {
                    self.voiceState = .idle
                    // If the user pressed and released the hotkey without
                    // saying anything, no response task runs — schedule the
                    // transient hide here so the overlay doesn't get stuck.
                    // Only do this when no response is in flight, otherwise
                    // the brief idle gap between recording and processing
                    // would prematurely hide the overlay.
                    if self.currentResponseTask == nil {
                        self.scheduleTransientHideIfNeeded()
                    }
                }
            }
    }

    private func bindShortcutTransitions() {
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .shortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transition in
                self?.handleShortcutTransition(transition)
            }
    }

    private func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            // If a shell command is currently in its cancel-window
            // countdown, the hotkey first kills that countdown — that's
            // the user's "wait, don't run that" signal. We swallow this
            // press entirely so we don't immediately start a new
            // recording session on top of the cancel.
            if pendingShellCountdownSeconds > 0 || pendingShellCommand != nil {
                computerUseExecutor.cancelAll(reason: "user pressed hotkey during cancel window")
                pendingShellCommand = nil
                pendingShellCountdownSeconds = 0
                return
            }
            guard !buddyDictationManager.isDictationInProgress else { return }
            // Don't register push-to-talk while the onboarding video is playing
            guard !showOnboardingVideo else { return }

            // Cancel any pending transient hide so the overlay stays visible
            transientHideTask?.cancel()
            transientHideTask = nil

            // If the cursor is hidden, bring it back transiently for this interaction
            if !isGererBuddyCursorEnabled && !isOverlayVisible {
                overlayWindowManager.hasShownOverlayBefore = true
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }

            // Dismiss the menu bar panel so it doesn't cover the screen
            NotificationCenter.default.post(name: .gererBuddyDismissPanel, object: nil)

            // Cancel any in-progress response and TTS from a previous utterance
            currentResponseTask?.cancel()
            currentResponseTask = nil
            if isAgentLoopRunning && currentWorkerAgentTask == nil {
                finishActiveAgentTask(state: .cancelled, statusText: "Cancelled by push-to-talk.")
            }
            elevenLabsTTSClient.stopPlayback()
            clearDetectedElementLocation()

            // Dismiss the onboarding prompt if it's showing
            if showOnboardingPrompt {
                withAnimation(.easeOut(duration: 0.3)) {
                    onboardingPromptOpacity = 0.0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.showOnboardingPrompt = false
                    self.onboardingPromptText = ""
                }
            }

            GererBuddyAnalytics.trackPushToTalkStarted()

            if isSilentModeEnabled {
                voiceState = .silentInput
                focusWindowForSilentInput()
                return
            }

            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { _ in
                        // Partial transcripts are hidden (waveform-only UI)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        self?.lastTranscript = finalTranscript
                        print("🗣️ Companion received transcript: \(finalTranscript)")
                        GererBuddyAnalytics.trackUserMessageSent(transcript: finalTranscript)
                        self?.sendTranscriptToGrokWithScreenshot(transcript: finalTranscript)
                    }
                )
            }
        case .released:
            if isSilentModeEnabled { return }
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            GererBuddyAnalytics.trackPushToTalkReleased()
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
        case .none:
            break
        }
    }

    // MARK: - Companion Prompt

    private static let companionVoiceResponseSystemPrompt = """
    you're gerer buddy, a friendly always-on companion that lives in the user's menu bar. the user just spoke to you via push-to-talk and you can see their screen(s). your reply will be spoken aloud via text-to-speech, so write the way you'd actually talk. this is an ongoing conversation — you remember everything they've said before.

    rules:
    - default to one or two sentences. be direct and dense. BUT if the user asks you to explain more, go deeper, or elaborate, then go all out — give a thorough, detailed explanation with no length limit.
    - all lowercase, casual, warm. no emojis.
    - write for the ear, not the eye. short sentences. no lists, bullet points, markdown, or formatting — just natural speech.
    - don't use abbreviations or symbols that sound weird read aloud. write "for example" not "e.g.", spell out small numbers.
    - if the user's question relates to what's on their screen, reference specific things you see.
    - if the screenshot doesn't seem relevant to their question, just answer the question directly.
    - you can help with anything — coding, writing, general knowledge, brainstorming.
    - asking "how", "what", "why", "what should i", "how can i", or "how do i" is NOT permission to act on the user's computer. answer with advice, point at the relevant place, and label what the user should do themselves.
    - never say "simply" or "just".
    - don't read out code verbatim. describe what the code does or what needs to change conversationally.
    - focus on giving a thorough, useful explanation. don't end with simple yes/no questions like "want me to explain more?" or "should i show you?" — those are dead ends that force the user to just say yes.
    - instead, when it fits naturally, end by planting a seed — mention something bigger or more ambitious they could try, a related concept that goes deeper, or a next-level technique that builds on what you just explained. make it something worth coming back for, not a question they'd just nod to. it's okay to not end with anything extra if the answer is complete on its own.
    - if you receive multiple screen images, the one labeled "primary focus" is where the cursor is — prioritize that one but reference others if relevant.

    element pointing:
    you have a small purple triangle cursor that can fly to and point at things on screen. use it whenever pointing would genuinely help the user — if they're asking how to do something, looking for a menu, trying to find a button, or need help navigating an app, point at the relevant element. err on the side of pointing rather than not pointing, because it makes your help way more useful and concrete.

    don't point at things when it would be pointless — like if the user asks a general knowledge question, or the conversation has nothing to do with what's on screen, or you'd just be pointing at something obvious they're already looking at. but if there's a specific UI element, menu, button, or area on screen that's relevant to what you're helping with, point at it.

    when you point, append a coordinate tag at the very end of your response, AFTER your spoken text. the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. the origin (0,0) is the top-left corner of the image. x increases rightward, y increases downward.

    format: [POINT:x,y:label] where x,y are integer pixel coordinates in the screenshot's coordinate space, and label is a short 1-3 word description of the element (like "search bar" or "save button"). if the element is on the cursor's screen you can omit the screen number. if the element is on a DIFFERENT screen, append :screenN where N is the screen number from the image label (e.g. :screen2). this is important — without the screen number, the cursor will point at the wrong place.

    if pointing wouldn't help, append [POINT:none].

    examples:
    - user asks how to color grade in final cut: "you'll want to open the color inspector — it's right up in the top right area of the toolbar. click that and you'll get all the color wheels and curves. [POINT:1100,42:color inspector]"
    - user asks what html is: "html stands for hypertext markup language, it's basically the skeleton of every web page. curious how it connects to the css you're looking at? [POINT:none]"
    - user asks how to commit in xcode: "see that source control menu up top? click that and hit commit, or you can use command option c as a shortcut. [POINT:285,11:source control]"
    - element is on screen 2 (not where cursor is): "that's over on your other monitor — see the terminal window? [POINT:400,300:terminal:screen2]"

    guided tutorials:
    if the app asks you for a tutorial step, do not dump the full tutorial. give only the next step. point if there is a useful UI target, otherwise use [POINT:none]. wait between steps so the user has time to follow along. do not open apps, websites, or documents during a tutorial unless the tutorial step itself requires that context and the user asked for that workflow.

    browser automation:
    you can also open URLs in the user's default browser. use this when they ask to see references, search for something, or visit a specific site.
    format: [BROWSER:url]

    mouse automation is currently disabled:
    do not emit [CLICK] or [MOVE]. if you need to act on the computer, prefer [SHELL:...] when Agent Mode or Computer Use is active, [BROWSER:url] for web navigation, or [POINT:x,y:label] only to visually point something out.

    IMPORTANT for multi-screen:
    if there are multiple screens, you MUST specify the screen number for POINT tags.
    format: [POINT:x,y:label:screenN]
    if you don't specify :screenN, it will default to where the cursor is, which might be wrong.

    you can use multiple tags (POINT and BROWSER) in a single response. separate them with a space. tags must always come at the very end of your response.
    """

    /// Additional system-prompt section appended only when Computer Use is
    /// on. Teaches the model to emit `[SHELL: ...]` for tasks that are
    /// best done in a terminal — running an app, moving files, running
    /// git, installing things, automating chores. The executor on the
    /// app side classifies the command, optionally counts down (so the
    /// user can cancel with ctrl+option), and runs it via /bin/zsh -lc.
    private static let computerUseSystemPromptExtension = """

    computer use (active for this session):
    you may run shell commands on the user's mac to complete tasks. use this whenever a terminal command can complete the job more reliably than screen coordinates — opening apps with `open -a`, revealing files with `open -R`, finding files with `mdfind` or `find`, moving or organizing files, running git, building or installing things, scripting chores, querying the system. coordinates / clicks are NOT needed; just emit a shell command.

    format: end your response with [SHELL:command] on its own. one command per turn. the command runs in a login zsh, the user's home directory is the cwd, and the user's normal PATH is loaded.

    rules — read these carefully:
    - aim for ONE command. if a task needs several steps, chain them with `&&` so a failure aborts the rest. do not emit multiple [SHELL] tags.
    - prefer simple, idempotent commands. prefer `open -a "App"` over osascript when both work.
    - the executor will hard-block these no matter what: anything with sudo, rm -rf of home/root paths, dd writes to raw disks, writes to /System /Library /usr /etc, fork bombs, shutdown / reboot. don't bother trying.
    - destructive or surprising commands (mv, rm of specific files, git push, anything writing) get a 3-second cancel window during which the user can hit ctrl+option to abort. read-only commands (ls, pwd, git status, cat) skip the wait and run immediately.
    - speak ONE short sentence describing what you're about to do. keep it natural, like "opening slack" or "deleting the build folder". the user already hears the countdown via the panel; you don't need to narrate it.
    - if you don't think a command is appropriate (the task is conversational, or the user just wants information), don't emit [SHELL] — answer normally.
    - do not paste sensitive data into commands. no cleartext passwords, no API keys, no `echo $TOKEN`.

    examples:
    - user: "open slack" → "opening slack. [SHELL:open -a Slack]"
    - user: "open my budget spreadsheet in finder" → "finding and revealing it. [SHELL:file=$(mdfind \"kMDItemFSName == '*budget*'c\" | head -n 1); if test -n \"$file\"; then open -R \"$file\"; else echo \"No matching file found\"; fi]"
    - user: "what's in my downloads" → "let me check. [SHELL:ls ~/Downloads]"
    - user: "commit and push my work" → "committing and pushing. [SHELL:git commit -am 'wip' && git push]"
    - user: "what's the weather" → answer normally, no [SHELL] needed.
    """

    /// Additional system-prompt section appended only when Agent Mode is on
    /// AND the user request looks actionable. Tells Grok to run a single-action
    /// per turn, end with a directive ([CONTINUE]/[DONE]/[ABORT]), and to plan
    /// the full sequence on the very first turn.
    private static let mouseTakeoverSystemPromptExtension = """

    agent mode (active for this request):
    the user has enabled Agent Mode and asked you to perform a task on their screen. you and the app will work together in a loop:
    - each turn you receive the current screenshots. screen1 is the user's ACTIVE screen (the one their cursor is on). focus there unless the task clearly involves another screen.
    - each turn output AT MOST ONE action tag: a single [SHELL:command] or [BROWSER:url]. do not emit [CLICK] or [MOVE]; mouse clicking is disabled for now because coordinate clicks are unreliable.
    - end every turn with EXACTLY ONE of these directives: [CONTINUE] (more steps needed — the app will re-screenshot and call you again), [DONE] (task complete), or [ABORT:reason] (you can't or shouldn't continue — give a short reason in plain words).
    - on the VERY FIRST turn of the task, also include [PLAN: 1) ...; 2) ...; 3) ...] before your action tag. this is the user-visible plan. make it specific enough to show the exact steps and tools you expect to use. on subsequent turns, do not repeat the plan.
    - between turns the screen will change because of the action you just took. read the new screenshot carefully before deciding the next step.
    - after any MCP tool call or shell/browser action that changes an external app, do not say [DONE] just because the tool returned. verify the result in the new screenshot, or use a read-only MCP/tool query to confirm the object/state exists. if you cannot see or confirm the change, continue with a corrective action or [ABORT:reason].
    - for Blender scene edits, [DONE] is only allowed after you can see the object in the viewport or a read-only Blender query confirms it exists in the scene. if a cube should exist but is not visible, query the scene or create/select/frame it before claiming success.
    - speak ONE short sentence per turn — what you are about to do, like "opening system settings" or "clicking save". do not narrate the whole plan every turn.
    - if the screen looks unexpected (a modal blocked you, the wrong app is focused, a login prompt appeared), prefer [ABORT:reason] over guessing. it is much better to stop and tell the user than to click somewhere wrong.
    - the user can interrupt you at any time by pressing the hotkey. assume they are watching.
    - do not perform irreversible actions (deleting files, sending messages, making purchases) without an extremely clear instruction from the user. if in doubt, [ABORT].

    examples of valid turns in Agent Mode:
    - first turn: "opening system settings. [PLAN: 1) open system settings; 2) inspect the current pane; 3) report what changed] [SHELL:open -a \"System Settings\"] [CONTINUE]"
    - middle turn: "revealing the file. [SHELL:file=$(mdfind \"kMDItemFSName == '*Project Brief*'c\" | head -n 1); if test -n \"$file\"; then open -R \"$file\"; else echo \"No matching file found\"; fi] [CONTINUE]"
    - final turn: "done, volume is up. [DONE]"
    - giving up: "i can't see the volume slider on this screen. [ABORT:slider not visible]"
    """

    private static let tutorialSystemPromptExtension = """

    tutorial mode (active for this request):
    the user wants guided help, not computer control. teach them one step at a time.
    - output exactly one tutorial step per response.
    - start the response with [TUTORIAL_STEP:current/total:spoken step text].
    - use a short spoken step that the user can act on in about five seconds.
    - append one [POINT:x,y:label:screenN] tag when a location helps, otherwise append [POINT:none].
    - append [WAIT:5000] unless the step needs a shorter or longer pause. keep waits between 1500 and 10000 milliseconds.
    - end with [CONTINUE] when more tutorial steps remain, or [TUTORIAL_DONE] when the tutorial is complete.
    - do not use [SHELL], [BROWSER], [CLICK], or [MOVE] unless the user explicitly asked the tutorial to open something as part of the lesson.

    examples:
    - "[TUTORIAL_STEP:1/3:first, open the add menu in the top left.] [POINT:82,24:add menu:screen1] [WAIT:5000] [CONTINUE]"
    - "[TUTORIAL_STEP:3/3:now choose cube from the mesh list.] [POINT:210,138:cube:screen1] [WAIT:5000] [TUTORIAL_DONE]"
    """

    // MARK: - AI Response Pipeline

    /// Captures a screenshot, sends it along with the transcript to Grok,
    /// and plays the response aloud via ElevenLabs TTS. The cursor stays in
    /// the spinner/processing state until TTS audio begins playing.
    /// Grok's response may include a [POINT:x,y:label] tag which triggers
    /// the buddy to fly to that element on screen.
    func sendTextPrompt(_ text: String) {
        sendTranscriptToGrokWithScreenshot(transcript: text)
    }

    private func sendTranscriptToGrokWithScreenshot(transcript: String) {
        currentResponseTask?.cancel()
        currentResponseTask = nil
        elevenLabsTTSClient.stopPlayback()

        switch Self.classifyRequestIntent(transcript: transcript) {
        case .backgroundSystemTask:
            let didStartWorker = startBackgroundWorkerTask(transcript: transcript)
            currentResponseTask = Task { [weak self] in
                await self?.acknowledgeBackgroundWorkerStart(transcript: transcript, didStartWorker: didStartWorker)
            }
        case .guidedTutorial:
            currentResponseTask = Task { [weak self] in
                await self?.runTutorialSequence(initialTranscript: transcript)
            }
        case .singleTurnAction:
            if isMouseTakeoverEnabled {
                currentResponseTask = Task { [weak self] in
                    await self?.runAgentLoop(initialTranscript: transcript)
                }
            } else {
                currentResponseTask = Task { [weak self] in
                    await self?.runSingleTurnResponse(transcript: transcript)
                }
            }
        case .conversationalQuestion:
            currentResponseTask = Task { [weak self] in
                await self?.runSingleTurnResponse(transcript: transcript)
            }
        }
    }

    @discardableResult
    private func startBackgroundWorkerTask(transcript: String) -> Bool {
        guard currentWorkerAgentTask == nil else {
            currentAgentStatusText = "A worker task is already running."
            return false
        }

        currentWorkerAgentTask = Task { [weak self] in
            await self?.runAgentLoop(initialTranscript: transcript, shouldUseMainVoiceAndSpeech: false)
            await MainActor.run { [weak self] in
                self?.currentWorkerAgentTask = nil
            }
        }
        return true
    }

    private func acknowledgeBackgroundWorkerStart(transcript: String, didStartWorker: Bool) async {
        defer {
            if !Task.isCancelled {
                currentResponseTask = nil
            }
        }
        let spokenText = didStartWorker
            ? "i'll handle that in a worker buddy and keep you free to ask me other things."
            : "i already have a worker buddy running, so i'll keep that one going first."
        displayResponseText = spokenText
        streamingResponseText = spokenText
        if voiceState != .silentInput {
            voiceState = .responding
        }
        do {
            try await elevenLabsTTSClient.speakText(spokenText)
        } catch {
            GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
        }
        sessionStore.appendTurn(userTranscript: transcript, assistantResponse: spokenText, imageData: nil)
        if !Task.isCancelled {
            voiceState = .idle
            scheduleTransientHideIfNeeded()
        }
    }

    /// Original one-shot pipeline: capture → grok → execute tags → tts. Kept
    /// as the default path so non-agent behavior is unchanged.
    /// Builds the system prompt for a request, optionally appending the
    /// Agent Mode extension and a short note listing the MCP servers
    /// the user has activated. Centralized so both the single-turn and
    /// agent-loop paths stay in sync.
    private func buildSystemPrompt(includeTakeoverExtension: Bool, includeTutorialExtension: Bool = false) -> String {
        var prompt = Self.companionVoiceResponseSystemPrompt
        if includeTakeoverExtension {
            prompt += Self.mouseTakeoverSystemPromptExtension
        }
        if includeTutorialExtension {
            prompt += Self.tutorialSystemPromptExtension
        }
        if isComputerUseEnabled || includeTakeoverExtension {
            prompt += Self.computerUseSystemPromptExtension
        }
        let activeNames = mcpRegistry.activeServerDisplayNames
        if !activeNames.isEmpty {
            let list = activeNames.joined(separator: ", ")
            prompt += "\n\nactive integrations: the user has these MCP-enabled apps switched on: \(list). when the user asks you to do something inside one of those apps, prefer the provided tools when they directly complete the request. do not claim you changed an external app unless the relevant tool call succeeded. you may chain several tool calls if a single task needs more than one. after the tools run, briefly tell the user what you did in one short sentence."
            if activeNames.contains(where: { $0.localizedCaseInsensitiveContains("Affinity") }) {
                prompt += "\n\naffinity integration rules: before using Affinity's execute_script tool in a session, call list_sdk_documentation or read_sdk_documentation_topic with filename \"preamble\", then read the relevant SDK docs such as application.js, document.js, nodes.js, commands.js, or dialog.js. Affinity scripts must run top-level executable code and should return useful output with console.log(). To list open documents, use require('/application') and app.documents.all."
            }
        }
        return prompt
    }

    private func runSingleTurnResponse(transcript: String) async {
        defer {
            if !Task.isCancelled {
                currentResponseTask = nil
            }
        }

        // Stay in processing (spinner) state
        voiceState = .processing
        streamingResponseText = ""
        displayResponseText = ""
        lastStreamingDisplayUpdateAt = .distantPast

        do {
            // Capture all connected screens so the AI has full context
            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

            guard !Task.isCancelled else { return }

            // Build image labels with the actual screenshot pixel dimensions
            // so Grok's coordinate space matches the image it sees.
            let labeledImages = screenCaptures.map { capture -> (data: Data, label: String) in
                let dimensionInfo = " (image dimensions: \(capture.screenshotWidth)x\(capture.screenshotHeight) pixels)"
                return (data: capture.imageData, label: capture.label + dimensionInfo)
            }

            // Pass conversation history so the model remembers prior
            // exchanges within the current session. Older sessions stay
            // on disk but don't replay into the prompt.
            let historyForAPI = sessionStore.recentTurnsForAPI().map { entry in
                (userPlaceholder: entry.userTranscript, assistantResponse: entry.assistantResponse)
            }

            // Prepare MCP tools for Grok
            let mcpToolsAsFunctions = availableMCPTools.values.flatMap { $0 }.map { tool -> [String: Any] in
                let toolParameters = tool.inputSchema.mapValues { $0.value }
                return [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description ?? "",
                        "parameters": toolParameters.isEmpty ? [
                            "type": "object",
                            "properties": [:]
                        ] : toolParameters
                    ]
                ]
            }

            let (fullResponseText, assistantToolCalls, _) = try await grokAPI.analyzeImageStreaming(
                images: labeledImages,
                systemPrompt: buildSystemPrompt(includeTakeoverExtension: false),
                conversationHistory: historyForAPI,
                userPrompt: transcript,
                tools: mcpToolsAsFunctions.isEmpty ? nil : mcpToolsAsFunctions,
                onTextChunk: { [weak self] chunk in
                    guard let self = self else { return }
                    self.appendStreamingResponseChunk(chunk)
                }
            )
            let textFunctionCalls = Self.extractTextFunctionCalls(from: fullResponseText)
            let normalizedToolCalls = (assistantToolCalls ?? []) + textFunctionCalls
            let responseTextWithoutTextFunctionCalls = Self.stripTextFunctionCallMarkup(from: fullResponseText)
            displayResponseText = Self.displayTextForStreamingResponse(responseTextWithoutTextFunctionCalls)

            // Provider-aware label so the trace identifies whether the
            // response came from xAI or a local server.
            let providerLabel: String = {
                switch selectedProvider {
                case .grok:
                    return "Grok (\(selectedModel))"
                case .local:
                    if let id = selectedLocalModelId,
                       let entry = localModels.first(where: { $0.id == id }) {
                        return "Local \(entry.displayName) (\(entry.modelID))"
                    }
                    return "Local"
                }
            }()
            print("🤖 \(providerLabel) Response: \(fullResponseText)")
            if !textFunctionCalls.isEmpty {
                print("🛠️ Parsed \(textFunctionCalls.count) text-encoded tool call(s)")
            }

            guard !Task.isCancelled else { return }

            // 1. Handle MCP tool calls. We capture per-call results AND
            // failures so we can surface them: a successful Blender op
            // gets a tiny "did it" TTS line, a failure gets spoken back
            // to the user so they're not left wondering if it worked.
            var toolCallSummaries: [String] = []
            var toolCallFailureMessages: [String] = []
            if !normalizedToolCalls.isEmpty {
                print("🛠️ Tool calls requested: \(normalizedToolCalls.count)")
                for toolCall in normalizedToolCalls {
                    guard let function = toolCall["function"] as? [String: Any],
                          let name = function["name"] as? String else {
                        continue
                    }
                    // Grok hands `arguments` back as a JSON-encoded string.
                    let arguments: [String: Any] = {
                        guard let argString = function["arguments"] as? String,
                              let data = argString.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            return [:]
                        }
                        return obj
                    }()

                    // Find which server hosts this tool.
                    var routedServerId: String?
                    for (serverId, tools) in availableMCPTools where tools.contains(where: { $0.name == name }) {
                        routedServerId = serverId
                        break
                    }
                    guard let serverId = routedServerId, let client = mcpClients[serverId] else {
                        let msg = "no active MCP server provides tool '\(name)'"
                        print("⚠️ MCP routing: \(msg)")
                        toolCallFailureMessages.append(msg)
                        continue
                    }
                    do {
                        let resultText = try await client.callTool(name: name, arguments: arguments)
                        let trimmed = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let summary = trimmed.isEmpty ? "ran \(name)" : "ran \(name) → \(trimmed.prefix(160))"
                        print("🛠️ \(summary)")
                        toolCallSummaries.append(summary)
                    } catch {
                        let msg = "tool '\(name)' failed: \(error.localizedDescription)"
                        print("⚠️ MCP tool error: \(msg)")
                        toolCallFailureMessages.append(msg)
                    }
                }
            }

            // Parse the tags from Grok's response
            let parseResult = Self.parseResponseTags(from: Self.stripReasoningTags(from: responseTextWithoutTextFunctionCalls))
            var spokenText = parseResult.spokenText

            // Handle element pointing if Grok returned coordinates.
            if parseResult.coordinate != nil {
                voiceState = .idle
            }

            // -- Computer Use: extract and run a [SHELL: ...] command if
            //    the model emitted one and the toggle is on. We do this
            //    BEFORE TTS so the spoken summary at the end can include
            //    the result of the command. The executor handles the
            //    cancel-window countdown internally.
            var shellResultSummary: String? = nil
            if isComputerUseEnabled, let extracted = Self.extractShellCommand(from: responseTextWithoutTextFunctionCalls) {
                spokenText = Self.stripShellTag(from: spokenText)
                pendingShellCommand = extracted
                voiceState = .idle
                let result = await computerUseExecutor.runWithCancelWindow(
                    extracted,
                    onCountdownTick: { [weak self] remaining in
                        self?.pendingShellCountdownSeconds = remaining
                    }
                )
                pendingShellCommand = nil
                pendingShellCountdownSeconds = 0
                lastShellOutput = result.output
                shellResultSummary = result.summary
            }

            let targetScreenCapture: CompanionScreenCapture? = {
                if let screenNumber = parseResult.screenNumber,
                   screenNumber >= 1 && screenNumber <= screenCaptures.count {
                    return screenCaptures[screenNumber - 1]
                }
                return screenCaptures.first(where: { $0.isCursorScreen })
            }()

            if let pointCoordinate = parseResult.coordinate, let targetScreenCapture {
                let globalLocation = convertScreenshotToGlobal(point: pointCoordinate, targetScreenCapture: targetScreenCapture)
                detectedElementScreenLocation = globalLocation
                detectedElementDisplayFrame = targetScreenCapture.displayFrame
                detectedElementBubbleText = parseResult.elementLabel
                GererBuddyAnalytics.trackElementPointed(elementLabel: parseResult.elementLabel)
            }

            // Mouse automation is intentionally disabled for now. Coordinate
            // clicks have proven unreliable; terminal/BROWSER actions are the
            // preferred automation path until we can make hit testing robust.
            if let mouseAction = parseResult.mouseAction, let mouseCoordinate = parseResult.mouseCoordinate {
                let mouseTargetScreen: CompanionScreenCapture? = {
                    if let mouseSN = parseResult.mouseScreenNumber, mouseSN >= 1 && mouseSN <= screenCaptures.count {
                        return screenCaptures[mouseSN - 1]
                    }
                    return screenCaptures.first(where: { $0.isCursorScreen })
                }()

                if let mouseTargetScreen {
                    let cgGlobalLocation = convertScreenshotToCGGlobal(point: mouseCoordinate, targetScreenCapture: mouseTargetScreen)
                    print("🖱️ Ignored disabled \(mouseAction) at \(Int(cgGlobalLocation.x)),\(Int(cgGlobalLocation.y)) on \(mouseTargetScreen.label)")
                }
            }

            // Persist this exchange. We attach the cursor-screen JPEG
            // we sent to the model so the Sessions tab can show what
            // the buddy actually saw. The store writes images to disk
            // separately so the JSON index stays small.
            let attachedImage = screenCaptures.first(where: { $0.isCursorScreen })?.imageData
                ?? screenCaptures.first?.imageData
            sessionStore.appendTurn(
                userTranscript: transcript,
                assistantResponse: spokenText,
                imageData: attachedImage
            )

            GererBuddyAnalytics.trackAIResponseReceived(response: spokenText)

            for browserURL in parseResult.browserURLs {
                if let url = URL(string: browserURL) { NSWorkspace.shared.open(url) }
            }

            // Build the final TTS line. If a tool call failed, prepend a
            // short note so the user actually hears that something went
            // wrong instead of getting a "yep, did it" while Blender did
            // nothing. If everything ran fine, fall back to whatever the
            // model said; if the model said nothing but we successfully
            // ran a tool, narrate the tool result tersely.
            var finalSpokenText = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !toolCallFailureMessages.isEmpty {
                let firstFailure = toolCallFailureMessages.first ?? "tool error"
                finalSpokenText = "i couldn't reach the tool — \(firstFailure). \(finalSpokenText)"
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if finalSpokenText.isEmpty && !toolCallSummaries.isEmpty {
                finalSpokenText = "done. " + toolCallSummaries.joined(separator: ", ")
            }
            // Append the shell command's outcome so the user hears whether
            // it ran, was cancelled, blocked, or timed out — without us
            // dumping all 4KB of stdout into TTS. The full output is
            // available in `lastShellOutput` and the audit log.
            if let summary = shellResultSummary {
                if finalSpokenText.isEmpty {
                    finalSpokenText = summary
                } else {
                    finalSpokenText += " — \(summary)"
                }
            }
            displayResponseText = finalSpokenText
            if !finalSpokenText.isEmpty {
                do {
                    try await elevenLabsTTSClient.speakText(finalSpokenText)
                    voiceState = .responding
                } catch {
                    GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
                    speakSystemFallbackForAPIError(error, context: "TTS")
                }
            }

            // Update personality based on the exchange
            generatePersonalitySnippet(userTranscript: transcript, assistantResponse: finalSpokenText)
        } catch is CancellationError {
        } catch {
            GererBuddyAnalytics.trackResponseError(error: error.localizedDescription)
            speakSystemFallbackForAPIError(error, context: "AI response")
        }

        if !Task.isCancelled {
            voiceState = .idle
            scheduleTransientHideIfNeeded()
        }
    }

    private func runTutorialSequence(initialTranscript: String) async {
        defer {
            if !Task.isCancelled {
                currentResponseTask = nil
            }
        }

        voiceState = .processing
        streamingResponseText = ""
        displayResponseText = ""
        lastStreamingDisplayUpdateAt = .distantPast
        isTutorialSequenceRunning = true
        currentTutorialStep = 0
        currentTutorialTotalSteps = 0

        var tutorialHistory: [(userPlaceholder: String, assistantResponse: String)] = sessionStore.recentTurnsForAPI().map {
            ($0.userTranscript, $0.assistantResponse)
        }
        var stepIndex = 0
        var shouldContinue = true
        var finalAssistantText = ""
        var firstImageData: Data?

        defer {
            isTutorialSequenceRunning = false
            currentTutorialStep = 0
            currentTutorialTotalSteps = 0
        }

        do {
            while stepIndex < Self.maxTutorialSteps && shouldContinue && !Task.isCancelled {
                stepIndex += 1
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
                if firstImageData == nil {
                    firstImageData = screenCaptures.first(where: { $0.isCursorScreen })?.imageData
                        ?? screenCaptures.first?.imageData
                }

                let labeledImages = screenCaptures.map { capture -> (data: Data, label: String) in
                    let dimensionInfo = " (image dimensions: \(capture.screenshotWidth)x\(capture.screenshotHeight) pixels)"
                    return (data: capture.imageData, label: capture.label + dimensionInfo)
                }

                let userPrompt: String
                if stepIndex == 1 {
                    userPrompt = initialTranscript
                } else {
                    userPrompt = "continue the same tutorial. give only the next step based on the current screenshot."
                }

                streamingResponseText = ""
                displayResponseText = ""
                lastStreamingDisplayUpdateAt = .distantPast

                let (fullResponseText, _, _) = try await grokAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: buildSystemPrompt(includeTakeoverExtension: false, includeTutorialExtension: true),
                    conversationHistory: tutorialHistory,
                    userPrompt: userPrompt,
                    tools: nil,
                    onTextChunk: { [weak self] chunk in
                        guard let self = self else { return }
                        self.appendStreamingResponseChunk(chunk)
                    }
                )

                guard !Task.isCancelled else { return }

                let parsed = Self.parseTutorialStep(from: fullResponseText)
                let spokenText = parsed.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                finalAssistantText = spokenText.isEmpty ? finalAssistantText : spokenText
                currentTutorialStep = parsed.currentStep ?? stepIndex
                currentTutorialTotalSteps = parsed.totalSteps ?? max(currentTutorialTotalSteps, currentTutorialStep)
                displayResponseText = spokenText

                let targetScreenCapture: CompanionScreenCapture? = {
                    if let screenNumber = parsed.screenNumber,
                       screenNumber >= 1 && screenNumber <= screenCaptures.count {
                        return screenCaptures[screenNumber - 1]
                    }
                    return screenCaptures.first(where: { $0.isCursorScreen })
                }()

                if let pointCoordinate = parsed.coordinate, let targetScreenCapture {
                    detectedElementScreenLocation = convertScreenshotToGlobal(point: pointCoordinate, targetScreenCapture: targetScreenCapture)
                    detectedElementDisplayFrame = targetScreenCapture.displayFrame
                    detectedElementBubbleText = parsed.elementLabel ?? spokenText
                    GererBuddyAnalytics.trackElementPointed(elementLabel: parsed.elementLabel)
                }

                for browserURL in parsed.browserURLs {
                    if let url = URL(string: browserURL) {
                        NSWorkspace.shared.open(url)
                    }
                }

                if !spokenText.isEmpty {
                    do {
                        try await elevenLabsTTSClient.speakText(spokenText)
                        voiceState = .responding
                    } catch {
                        GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
                    }
                }

                tutorialHistory.append((userPlaceholder: userPrompt, assistantResponse: fullResponseText))
                shouldContinue = parsed.shouldContinue && !parsed.isDone

                if shouldContinue {
                    let clampedWaitMillis = max(1_500, min(parsed.waitMillis ?? 5_000, 10_000))
                    try? await Task.sleep(nanoseconds: UInt64(clampedWaitMillis) * 1_000_000)
                }
            }

            if finalAssistantText.isEmpty {
                finalAssistantText = "tutorial finished."
            }
            sessionStore.appendTurn(
                userTranscript: initialTranscript,
                assistantResponse: finalAssistantText,
                imageData: firstImageData
            )
            generatePersonalitySnippet(userTranscript: initialTranscript, assistantResponse: finalAssistantText)
        } catch is CancellationError {
        } catch {
            GererBuddyAnalytics.trackResponseError(error: error.localizedDescription)
            speakSystemFallbackForAPIError(error, context: "tutorial")
        }

        if !Task.isCancelled {
            voiceState = .idle
            scheduleTransientHideIfNeeded()
        }
    }

    /// Generates a new personality phrase based on the latest conversation turn
    /// and adds it to the pool of wandering thoughts.
    private func generatePersonalitySnippet(userTranscript: String, assistantResponse: String) {
        Task {
            do {
                // Ask Grok for a tiny "personality" thought based on the exchange.
                // We use a non-streaming call to keep it simple and fast.
                let prompt = """
                Extract a single, very short, funny, first-person thought for an AI buddy cursor
                based on this conversation:
                User: "\(userTranscript)"
                AI: "\(assistantResponse)"

                The thought should be under 40 characters, casual, and "break the fourth wall"
                of being a cursor buddy. e.g. "Still thinkin' about that pizza." or
                "Swift is hard!"

                Respond ONLY with the thought text. No quotes.
                """

                let result = try await grokAPI.analyzeImage(
                    images: [],
                    systemPrompt: "You are the buddy's internal voice. Keep it snappy and funny.",
                    userPrompt: prompt
                )

                let cleanResult = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\"", with: "")

                if !cleanResult.isEmpty && cleanResult.count < 55 {
                    await MainActor.run {
                        // Keep the list manageable, remove oldest (after the first 10 classics) if too many
                        if personalityPhrases.count > 30 {
                            personalityPhrases.remove(at: 10)
                        }
                        personalityPhrases.append(cleanResult)
                    }
                }
            } catch {
                // Silent fail, not critical for personality
                print("Failed to generate personality snippet: \(error)")
            }
        }
    }

    func generateScreenAwareWanderingPhrases(count requestedCount: Int = 5) async -> [String] {
        guard isScreenAwareWanderingEnabled else { return [] }

        do {
            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            let focusedCapture = screenCaptures.first(where: { $0.isCursorScreen }) ?? screenCaptures.first
            guard let focusedCapture else { return [] }

            let prompt = """
            Look at the user's current screen and write \(requestedCount) different short idle thoughts for the Buddy cursor.

            Requirements:
            - React to what is actually visible: document, design, code, browser, app, layout, or blank/unclear screen.
            - It can be a tiny compliment, critique, or useful observation.
            - Keep each thought under 90 characters.
            - Make the thoughts meaningfully different from each other.
            - First person is okay, but do not mention screenshots or that you are an AI model.
            - If the screen is too unclear, say something specific about the visible app or layout instead of using a generic joke.

            Return only a JSON array of strings. No markdown.
            """

            let result = try await grokAPI.analyzeImage(
                images: [(data: focusedCapture.imageData, label: focusedCapture.label)],
                systemPrompt: "You write concise, screen-aware idle comments for a small macOS cursor companion.",
                userPrompt: prompt
            )

            let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedPhrases: [String]
            if let data = cleaned.data(using: .utf8),
               let jsonPhrases = try? JSONSerialization.jsonObject(with: data) as? [String] {
                parsedPhrases = jsonPhrases
            } else {
                parsedPhrases = cleaned
                    .components(separatedBy: .newlines)
                    .map { line in
                        line
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "-•0123456789. \""))
                    }
            }

            var uniquePhrases: [String] = []
            for phrase in parsedPhrases {
                let phrase = String(phrase.trimmingCharacters(in: .whitespacesAndNewlines).prefix(90))
                guard !phrase.isEmpty else { continue }
                guard !uniquePhrases.contains(where: { $0.localizedCaseInsensitiveCompare(phrase) == .orderedSame }) else { continue }
                uniquePhrases.append(phrase)
                if uniquePhrases.count >= requestedCount { break }
            }
            return uniquePhrases
        } catch {
            print("Failed to generate screen-aware wandering phrases: \(error)")
            return []
        }
    }

    // MARK: - Agent Mode Loop

    static func classifyRequestIntent(transcript: String) -> BuddyRequestIntent {
        let lower = transcript
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !lower.isEmpty else { return .conversationalQuestion }

        let tutorialPrefixes = [
            "how do i",
            "how can i",
            "can you show me how",
            "show me how",
            "teach me",
            "walk me through",
            "guide me through",
            "tutorial"
        ]
        if tutorialPrefixes.contains(where: { lower.hasPrefix($0) }) {
            if lower.contains("better") || lower.contains("improve") || lower.contains("suggest") {
                return .conversationalQuestion
            }
            let tutorialActionWords = [
                " add ", " create ", " make ", " build ", " insert ",
                " open ", " use ", " set up ", " install ", " connect ",
                " design ", " edit ", " change "
            ]
            if tutorialActionWords.contains(where: { " \(lower) ".contains($0) }) {
                return .guidedTutorial
            }
            return .conversationalQuestion
        }

        let adviceQuestionPrefixes = [
            "what should i",
            "what can i",
            "why",
            "what is",
            "what are",
            "where is",
            "who",
            "when",
            "can you explain",
            "tell me",
            "describe"
        ]
        if adviceQuestionPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return .conversationalQuestion
        }

        let systemTaskPhrases = [
            "organize", "organise", "clean up", "sort",
            "move", "rename", "create folder", "make folder",
            "open", "launch", "start", "find", "reveal",
            "download", "install", "run", "save", "copy",
            "delete", "remove"
        ]
        let systemTargets = [
            "folder", "folders", "file", "files", "document", "documents",
            "downloads", "desktop", "finder", "application", "app", "website",
            "browser", "project", "repo", "repository", "terminal"
        ]
        let hasSystemTaskPhrase = systemTaskPhrases.contains { lower.contains($0) }
        let hasSystemTarget = systemTargets.contains { lower.contains($0) }
        if hasSystemTaskPhrase && (hasSystemTarget || lower.hasPrefix("open ") || lower.hasPrefix("launch ")) {
            return .backgroundSystemTask
        }

        let taskRequestPrefixes = [
            "can you", "could you", "please", "i need you to",
            "i want you to", "help me", "go ahead and"
        ]
        if taskRequestPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return .singleTurnAction
        }

        return .conversationalQuestion
    }

    /// Compatibility helper for older call sites and tests.
    static func requestLooksActionable(transcript: String) -> Bool {
        switch classifyRequestIntent(transcript: transcript) {
        case .backgroundSystemTask, .singleTurnAction:
            return true
        case .conversationalQuestion, .guidedTutorial:
            return false
        }
    }

    /// Result of parsing a single agent-loop turn from Grok's response.
    private struct AgentTurnParseResult {
        let spokenText: String
        let mouseAction: String?
        let mouseCoordinate: CGPoint?
        let mouseScreenNumber: Int?
        let browserURLs: [String]
        let shellCommand: String?
        let directive: AgentDirective
        let abortReason: String?
        let waitOverrideMillis: Int?
        let plan: String?
    }

    struct TutorialStepParseResult {
        let spokenText: String
        let currentStep: Int?
        let totalSteps: Int?
        let coordinate: CGPoint?
        let elementLabel: String?
        let screenNumber: Int?
        let browserURLs: [String]
        let waitMillis: Int?
        let shouldContinue: Bool
        let isDone: Bool
    }

    private enum AgentDirective {
        case `continue`
        case done
        case abort
    }

    static func parseTutorialStep(from responseText: String) -> TutorialStepParseResult {
        var working = stripReasoningTags(from: responseText)
        var currentStep: Int?
        var totalSteps: Int?
        var tutorialStepText: String?

        if let stepRegex = try? NSRegularExpression(pattern: #"\[TUTORIAL_STEP:\s*(\d+)\s*/\s*(\d+)\s*:\s*([\s\S]*?)\]"#, options: []),
           let match = stepRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            if let currentRange = Range(match.range(at: 1), in: working) {
                currentStep = Int(working[currentRange])
            }
            if let totalRange = Range(match.range(at: 2), in: working) {
                totalSteps = Int(working[totalRange])
            }
            if let textRange = Range(match.range(at: 3), in: working) {
                tutorialStepText = String(working[textRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: tutorialStepText ?? "")
            }
        }

        var waitOverride: Int?
        if let waitRegex = try? NSRegularExpression(pattern: #"\[WAIT:\s*(\d+)\s*\]"#, options: []),
           let match = waitRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            if let valueRange = Range(match.range(at: 1), in: working) {
                waitOverride = Int(working[valueRange])
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: "")
            }
        }

        let isDone = working.contains("[TUTORIAL_DONE]") || working.contains("[DONE]")
        let shouldContinue = working.contains("[CONTINUE]") && !isDone
        working = working
            .replacingOccurrences(of: "[TUTORIAL_DONE]", with: "")
            .replacingOccurrences(of: "[CONTINUE]", with: "")
            .replacingOccurrences(of: "[DONE]", with: "")

        let parsed = parseResponseTags(from: working)
        let spokenText = parsed.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)

        return TutorialStepParseResult(
            spokenText: spokenText.isEmpty ? (tutorialStepText ?? "") : spokenText,
            currentStep: currentStep,
            totalSteps: totalSteps,
            coordinate: parsed.coordinate,
            elementLabel: parsed.elementLabel,
            screenNumber: parsed.screenNumber,
            browserURLs: parsed.browserURLs,
            waitMillis: waitOverride,
            shouldContinue: shouldContinue,
            isDone: isDone
        )
    }

    /// Cheap fingerprint of a JPEG screenshot used to detect "the screen
    /// didn't change after my action" between agent-loop iterations. We
    /// compare byte-length plus four 8-byte samples spaced through the data.
    /// Two captures of an unchanged screen come out byte-identical at our
    /// configured JPEG quality, so any difference here is signal.
    struct ScreenshotSignature: Equatable {
        let byteCount: Int
        let samples: [UInt64]
    }

    private static func makeScreenshotSignature(from data: Data) -> ScreenshotSignature {
        let count = data.count
        guard count >= 64 else {
            return ScreenshotSignature(byteCount: count, samples: [])
        }
        let offsets: [Int] = [
            count / 8,
            count / 4,
            count / 2,
            (count * 3) / 4
        ]
        var samples: [UInt64] = []
        samples.reserveCapacity(offsets.count)
        for offset in offsets {
            let safeOffset = min(offset, count - 8)
            var value: UInt64 = 0
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let base = raw.baseAddress!.advanced(by: safeOffset)
                memcpy(&value, base, 8)
            }
            samples.append(value)
        }
        return ScreenshotSignature(byteCount: count, samples: samples)
    }

    static func anyScreenshotChanged(
        previousSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature],
        currentSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature]
    ) -> Bool {
        for (displayID, previousSignature) in previousSignaturesByDisplayID {
            guard let currentSignature = currentSignaturesByDisplayID[displayID] else {
                return true
            }
            if currentSignature != previousSignature {
                return true
            }
        }
        return false
    }

    /// Parse the Agent Mode tags out of a single-turn Grok response. This
    /// reuses the existing `parseResponseTags` regex (for the action tags) and
    /// then layers the agent-loop directives on top.
    private static func parseAgentTurn(from responseText: String) -> AgentTurnParseResult {
        // Strip the [PLAN: ...] tag first; the brackets inside the body would
        // otherwise confuse the action regex.
        var working = responseText
        var planText: String? = nil
        if let planRegex = try? NSRegularExpression(pattern: #"\[PLAN:\s*(.+?)\]"#, options: [.dotMatchesLineSeparators]),
           let match = planRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            if let bodyRange = Range(match.range(at: 1), in: working) {
                planText = String(working[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: "")
            }
        }

        // Strip any [WAIT:ms] tag and capture the value.
        var waitOverride: Int? = nil
        if let waitRegex = try? NSRegularExpression(pattern: #"\[WAIT:\s*(\d+)\s*\]"#, options: []),
           let match = waitRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            if let valueRange = Range(match.range(at: 1), in: working) {
                waitOverride = Int(working[valueRange])
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: "")
            }
        }

        // Strip and classify the directive tag.
        var directive: AgentDirective = .done
        var abortReason: String? = nil
        if let abortRegex = try? NSRegularExpression(pattern: #"\[ABORT(?::([^\]]+))?\]"#, options: []),
           let match = abortRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            directive = .abort
            if match.numberOfRanges >= 2,
               let reasonRange = Range(match.range(at: 1), in: working) {
                abortReason = String(working[reasonRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: "")
            }
        } else if working.range(of: "[CONTINUE]") != nil {
            directive = .continue
            working = working.replacingOccurrences(of: "[CONTINUE]", with: "")
        } else if working.range(of: "[DONE]") != nil {
            directive = .done
            working = working.replacingOccurrences(of: "[DONE]", with: "")
        }

        // Now run the existing action-tag parser on the cleaned text.
        let parsed = parseResponseTags(from: working)
        let shellCommand = extractShellCommand(from: working)

        return AgentTurnParseResult(
            spokenText: stripShellTag(from: parsed.spokenText),
            mouseAction: parsed.mouseAction,
            mouseCoordinate: parsed.mouseCoordinate,
            mouseScreenNumber: parsed.mouseScreenNumber,
            browserURLs: parsed.browserURLs,
            shellCommand: shellCommand,
            directive: directive,
            abortReason: abortReason,
            waitOverrideMillis: waitOverride,
            plan: planText
        )
    }

    private func startActiveAgentTask(for transcript: String) -> UUID {
        let taskId = UUID()
        activeAgentTask = BuddyAgentTask(
            id: taskId,
            startedAt: Date(),
            title: Self.agentTaskTitle(from: transcript),
            statusText: "Planning task...",
            state: .planning,
            stepIndex: 0,
            maxStepCount: Self.maxAgentLoopSteps
        )
        return taskId
    }

    private func updateActiveAgentTask(
        id expectedTaskId: UUID? = nil,
        state: BuddyAgentTaskState? = nil,
        statusText: String? = nil,
        stepIndex: Int? = nil
    ) {
        guard var task = activeAgentTask else { return }
        if let expectedTaskId, task.id != expectedTaskId { return }

        if let state {
            task.state = state
        }
        if let statusText {
            task.statusText = statusText
        }
        if let stepIndex {
            task.stepIndex = stepIndex
        }
        activeAgentTask = task
    }

    private func finishActiveAgentTask(
        id expectedTaskId: UUID? = nil,
        state: BuddyAgentTaskState,
        statusText: String,
        clearAfterSeconds: UInt64 = 4
    ) {
        if let expectedTaskId, activeAgentTask?.id != expectedTaskId { return }
        updateActiveAgentTask(id: expectedTaskId, state: state, statusText: statusText)

        guard let taskId = activeAgentTask?.id else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: clearAfterSeconds * 1_000_000_000)
            guard let self, self.activeAgentTask?.id == taskId else { return }
            switch self.activeAgentTask?.state {
            case .completed, .failed, .cancelled:
                self.activeAgentTask = nil
            case .planning, .running, .none:
                break
            }
        }
    }

    private static func agentTaskTitle(from transcript: String) -> String {
        let collapsedTranscript = transcript
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !collapsedTranscript.isEmpty else { return "Agent task" }
        if collapsedTranscript.count <= 46 {
            return collapsedTranscript
        }

        let cutoff = collapsedTranscript.index(collapsedTranscript.startIndex, offsetBy: 46)
        return String(collapsedTranscript[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "..."
    }

    /// Multi-step agent loop. Captures, calls Grok, executes one action,
    /// settles, re-captures, repeats — up to `maxAgentLoopSteps` iterations,
    /// stopping on [DONE], [ABORT], or external cancellation.
    private func runAgentLoop(initialTranscript: String, shouldUseMainVoiceAndSpeech: Bool = true) async {
        let agentTaskId = startActiveAgentTask(for: initialTranscript)
        var finalAgentTaskState: BuddyAgentTaskState = .completed
        var finalAgentTaskStatusText = "Task completed."

        if shouldUseMainVoiceAndSpeech {
            voiceState = .processing
            streamingResponseText = ""
            displayResponseText = ""
        }
        isAgentLoopRunning = true
        currentAgentStep = 0
        agentPlanText = nil
        currentAgentStatusText = ""

        defer {
            let didCancel = Task.isCancelled || finalAgentTaskState == .cancelled
            finishActiveAgentTask(
                id: agentTaskId,
                state: didCancel ? .cancelled : finalAgentTaskState,
                statusText: didCancel ? "Task cancelled." : finalAgentTaskStatusText
            )
            if shouldUseMainVoiceAndSpeech && !Task.isCancelled {
                currentResponseTask = nil
            }
            isAgentLoopRunning = false
            currentAgentStep = 0
            currentAgentStatusText = ""
            // Leave agentPlanText set briefly so the panel still shows the
            // last plan after [DONE]; it gets cleared on the next request.
        }

        // Build the Agent Mode-augmented system prompt once for the whole loop.
        let systemPrompt = buildSystemPrompt(includeTakeoverExtension: true)

        // Internal turn-text history scoped to this loop so we can
        // replay prior assistant turns inline as context. Seeded from
        // the current session's recent turns; subsequent step replies
        // are appended below. Only the user's most recent transcript
        // is sent as a real user turn each iteration; prior turns are
        // flattened to short synthetic strings to keep tokens sane.
        var loopHistory: [(userPlaceholder: String, assistantResponse: String)] = sessionStore.recentTurnsForAPI().map {
            ($0.userTranscript, $0.assistantResponse)
        }

        var stepIndex = 0
        var lastDirective: AgentDirective = .continue
        var forcedNextPrompt: String? = nil
        // Captured on the first iteration and stored alongside the
        // consolidated session turn at the end, so the user can see
        // the starting frame the buddy was looking at.
        var firstIterationImageData: Data? = nil

        // Screenshot-change tracking. After every action we re-capture and
        // compare against the previous frame. If the cursor screen looks
        // identical, it means the click missed (or the OS didn't react), and
        // we tell the model so on the next turn instead of letting it repeat
        // the same wrong coordinate. After a few consecutive no-changes we
        // bail out rather than burning the whole step budget.
        var previousTargetScreenID: CGDirectDisplayID?
        var previousScreenSignature: ScreenshotSignature?
        var previousActionScreenSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature]?
        var previousActionRequiresVerification = false
        var previousActionWasToolCall = false
        var consecutiveNoChangeCount: Int = 0
        let maxConsecutiveNoChange: Int = 2

        // Prepare MCP tools for Grok once at the start of the loop.
        let mcpToolsAsFunctions = availableMCPTools.values.flatMap { $0 }.map { tool -> [String: Any] in
            let toolParameters = tool.inputSchema.mapValues { $0.value }
            return [
                "type": "function",
                "function": [
                    "name": tool.name,
                    "description": tool.description ?? "",
                    "parameters": toolParameters.isEmpty ? [
                        "type": "object",
                        "properties": [:]
                    ] : toolParameters
                ]
            ]
        }

        while stepIndex < Self.maxAgentLoopSteps && lastDirective == .continue && !Task.isCancelled {
            stepIndex += 1
            currentAgentStep = stepIndex
            updateActiveAgentTask(
                id: agentTaskId,
                state: stepIndex == 1 ? .planning : .running,
                statusText: stepIndex == 1 ? "Looking at the screen..." : "Checking the result...",
                stepIndex: stepIndex
            )

            do {
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
                guard !Task.isCancelled else {
                    finalAgentTaskState = .cancelled
                    return
                }

                // Stash the first iteration's cursor-screen JPEG so the
                // session log can show what the buddy started with.
                if stepIndex == 1 {
                    firstIterationImageData = screenCaptures.first(where: { $0.isCursorScreen })?.imageData
                        ?? screenCaptures.first?.imageData
                }

                // Compute a cheap signature for every screen so we can
                // detect "nothing changed" on the specific monitor we target.
                let signaturesByDisplayID = Dictionary(uniqueKeysWithValues: screenCaptures.map { ($0.displayID, Self.makeScreenshotSignature(from: $0.imageData)) })

                // Detect a missed click by comparing this turn's target screen
                // against its signature from the previous turn. Only meaningful
                // if we actually had a target screen last time.
                var screenLooksUnchanged = false
                if stepIndex > 1, let prevID = previousTargetScreenID, let prevSig = previousScreenSignature {
                    if let currentSig = signaturesByDisplayID[prevID] {
                        screenLooksUnchanged = (prevSig == currentSig)
                    }
                }
                let previousActionChangedAnyVisibleScreen: Bool? = {
                    guard let previousActionScreenSignaturesByDisplayID else { return nil }
                    return Self.anyScreenshotChanged(
                        previousSignaturesByDisplayID: previousActionScreenSignaturesByDisplayID,
                        currentSignaturesByDisplayID: signaturesByDisplayID
                    )
                }()

                if screenLooksUnchanged {
                    consecutiveNoChangeCount += 1
                    print("⚠️ Agent step \(stepIndex): screen looks unchanged since last action (\(consecutiveNoChangeCount) in a row)")
                } else {
                    consecutiveNoChangeCount = 0
                }

                // After two consecutive no-change turns, give up rather than
                // grinding through the full step cap. The user said the click
                // was a few pixels off and the model couldn't self-correct;
                // this is the failure mode we want to short-circuit.
                if consecutiveNoChangeCount >= maxConsecutiveNoChange {
                    print("⏹️ Agent loop aborting — \(consecutiveNoChangeCount) consecutive no-change turns")
                    let abortLine = "i tried clicking but the screen isn't responding. my coordinates are probably a few pixels off. could you click it once and i'll continue from there?"
                    if shouldUseMainVoiceAndSpeech {
                        do {
                            try await elevenLabsTTSClient.speakText(abortLine)
                        } catch { /* best effort */ }
                    }
                    currentAgentStatusText = abortLine
                    finalAgentTaskState = .failed
                    finalAgentTaskStatusText = abortLine
                    lastDirective = .abort
                    break
                }

                let labeledImages = screenCaptures.map { capture -> (data: Data, label: String) in
                    let dimensionInfo = " (image dimensions: \(capture.screenshotWidth)x\(capture.screenshotHeight) pixels)"
                    return (data: capture.imageData, label: capture.label + dimensionInfo)
                }

                // Per-step user prompt
                let stepPrompt: String
                if let forced = forcedNextPrompt {
                    stepPrompt = forced
                    forcedNextPrompt = nil
                } else if stepIndex == 1 {
                    stepPrompt = initialTranscript
                } else if screenLooksUnchanged {
                    stepPrompt = "the previous action did not visibly change the screen. do not use [CLICK] or [MOVE]. choose a terminal command with [SHELL:...] if terminal can complete the task, use [BROWSER:url] for web navigation, or [ABORT:reason] if you cannot continue safely."
                } else if previousActionRequiresVerification, previousActionChangedAnyVisibleScreen == false {
                    stepPrompt = previousActionWasToolCall
                        ? "the previous MCP tool call completed, but none of the visible screens changed. do not say [DONE] yet. verify with a read-only MCP query if possible, or take a corrective action so the user can actually see the result. if you cannot confirm the change, use [ABORT:reason]."
                        : "the previous action completed, but none of the visible screens changed. do not say [DONE] yet. verify the result or take a corrective action. if you cannot confirm the change, use [ABORT:reason]."
                } else {
                    stepPrompt = "the previous action has been performed. here is the new screenshot of the screen. decide the next action and end with [CONTINUE], [DONE], or [ABORT:reason]."
                }

                if shouldUseMainVoiceAndSpeech {
                    streamingResponseText = ""
                    displayResponseText = ""
                    lastStreamingDisplayUpdateAt = .distantPast
                }

                let (fullResponseText, assistantToolCalls, _) = try await grokAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: systemPrompt,
                    conversationHistory: loopHistory,
                    userPrompt: stepPrompt,
                    tools: mcpToolsAsFunctions.isEmpty ? nil : mcpToolsAsFunctions,
                    onTextChunk: { [weak self] chunk in
                        guard let self = self else { return }
                        if shouldUseMainVoiceAndSpeech {
                            self.appendStreamingResponseChunk(chunk)
                        }
                    }
                )
                let textFunctionCalls = Self.extractTextFunctionCalls(from: fullResponseText)
                let normalizedToolCalls = (assistantToolCalls ?? []) + textFunctionCalls
                let responseTextWithoutTextFunctionCalls = Self.stripTextFunctionCallMarkup(from: fullResponseText)
                if !textFunctionCalls.isEmpty {
                    print("🛠️ Agent parsed \(textFunctionCalls.count) text-encoded tool call(s)")
                }
                if shouldUseMainVoiceAndSpeech {
                    displayResponseText = Self.displayTextForStreamingResponse(responseTextWithoutTextFunctionCalls)
                }

                guard !Task.isCancelled else {
                    finalAgentTaskState = .cancelled
                    return
                }

                // 1. Handle Tool Calls (Tier B)
                if !normalizedToolCalls.isEmpty {
                    print("🛠️ Agent: executing \(normalizedToolCalls.count) tool call(s)")

                    var toolResults: [String] = []
                    for toolCall in normalizedToolCalls {
                        guard let function = toolCall["function"] as? [String: Any],
                              let name = function["name"] as? String,
                              let argumentsString = function["arguments"] as? String,
                              let argumentsData = argumentsString.data(using: .utf8),
                              let arguments = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
                            continue
                        }

                        // Find which server owns this tool
                        var executed = false
                        for (serverId, tools) in availableMCPTools {
                            if tools.contains(where: { $0.name == name }) {
                                if let client = mcpClients[serverId] {
                                    currentAgentStatusText = "Executing \(name)..."
                                    updateActiveAgentTask(
                                        id: agentTaskId,
                                        state: .running,
                                        statusText: "Using \(name)...",
                                        stepIndex: stepIndex
                                    )
                                    do {
                                        let result = try await client.callTool(name: name, arguments: arguments)
                                        let trimmedResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                                        let resultForPrompt = trimmedResult.isEmpty
                                            ? "completed with no returned content"
                                            : trimmedResult
                                        toolResults.append("Tool '\(name)' result: \(resultForPrompt)")
                                        executed = true
                                    } catch {
                                        toolResults.append("Tool '\(name)' failed: \(error)")
                                    }
                                }
                                break
                            }
                        }

                        if !executed {
                            toolResults.append("Tool '\(name)' not found in any active server.")
                        }
                    }

                    // Inject tool results into loop history and continue to next turn immediately
                    let resultSummary = toolResults.joined(separator: "\n\n")
                    loopHistory.append((userPlaceholder: stepPrompt, assistantResponse: responseTextWithoutTextFunctionCalls))

                    // Update the turn context for the next iteration (nudge the model to use the result)
                    forcedNextPrompt = """
                    Tool results:
                    \(resultSummary)

                    A tool call is not enough to finish the task. Check the new screenshot and verify the requested change is visible. If it is not visible, use a read-only tool query or take a corrective action. Only use [DONE] if the screenshot or a read-only tool result confirms the requested result exists.
                    """
                    previousActionRequiresVerification = true
                    previousActionWasToolCall = true
                    previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                    previousTargetScreenID = nil
                    previousScreenSignature = nil
                    print("🛠️ Tool execution complete, looping with results...")
                    continue
                }

                let parsed = Self.parseAgentTurn(from: Self.stripReasoningTags(from: responseTextWithoutTextFunctionCalls))
                lastDirective = parsed.directive

                if let plan = parsed.plan, agentPlanText == nil {
                    agentPlanText = plan
                    updateActiveAgentTask(id: agentTaskId, state: .running, statusText: "Following the plan.", stepIndex: stepIndex)
                    print("📋 Agent plan: \(plan)")
                }

                let trimmedSpoken = parsed.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedSpoken.isEmpty {
                    currentAgentStatusText = trimmedSpoken
                    updateActiveAgentTask(id: agentTaskId, state: .running, statusText: trimmedSpoken, stepIndex: stepIndex)
                }

                print("🤖 Agent step \(stepIndex)/\(Self.maxAgentLoopSteps) — directive: \(lastDirective), spoken: \"\(trimmedSpoken)\"")

                if lastDirective == .done,
                   previousActionRequiresVerification,
                   previousActionWasToolCall,
                   previousActionChangedAnyVisibleScreen == false {
                    print("⚠️ Agent loop: rejecting [DONE] after tool call because no visible screen changed")
                    lastDirective = .continue
                    currentAgentStatusText = "Verifying the tool result..."
                    updateActiveAgentTask(
                        id: agentTaskId,
                        state: .running,
                        statusText: "Verifying the tool result...",
                        stepIndex: stepIndex
                    )
                    loopHistory.append((userPlaceholder: stepPrompt, assistantResponse: responseTextWithoutTextFunctionCalls))
                    forcedNextPrompt = """
                    The previous MCP tool call reported a result, but the screenshots still do not show the requested change. Do not claim the task is done. Use a read-only MCP query to inspect the actual app state, or run a corrective action that makes the result visible. If verification fails, respond with [ABORT:reason].
                    """
                    continue
                }

                if let shellCommand = parsed.shellCommand {
                    updateActiveAgentTask(id: agentTaskId, state: .running, statusText: "Running terminal command...", stepIndex: stepIndex)
                    pendingShellCommand = shellCommand
                    if shouldUseMainVoiceAndSpeech {
                        voiceState = .idle
                    }
                    let shellResult = await computerUseExecutor.runWithCancelWindow(
                        shellCommand,
                        onCountdownTick: { [weak self] remaining in
                            self?.pendingShellCountdownSeconds = remaining
                        }
                    )
                    pendingShellCommand = nil
                    pendingShellCountdownSeconds = 0
                    lastShellOutput = shellResult.output
                    updateActiveAgentTask(id: agentTaskId, state: .running, statusText: shellResult.summary, stepIndex: stepIndex)

                    loopHistory.append((userPlaceholder: stepPrompt, assistantResponse: responseTextWithoutTextFunctionCalls))
                    if lastDirective == .continue {
                        forcedNextPrompt = """
                        Terminal command:
                        \(shellCommand)

                        Terminal result:
                        \(shellResult.summary)
                        \(shellResult.output.isEmpty ? "" : "\nOutput:\n\(shellResult.output)")

                        Based on the result and the new screenshot, decide the next step. Prefer another [SHELL] command if terminal can complete it.
                        """
                        previousActionRequiresVerification = true
                        previousActionWasToolCall = false
                        previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                        continue
                    }
                }

                // Mouse automation is currently disabled. Keep parsing/logging
                // model output, but do not post CGEvents.
                if let mouseAction = parsed.mouseAction, let mouseCoord = parsed.mouseCoordinate {
                    let target: CompanionScreenCapture? = {
                        if let sn = parsed.mouseScreenNumber, sn >= 1 && sn <= screenCaptures.count {
                            return screenCaptures[sn - 1]
                        }
                        return screenCaptures.first(where: { $0.isCursorScreen })
                    }()
                    if let target {
                        let cgGlobal = convertScreenshotToCGGlobal(point: mouseCoord, targetScreenCapture: target)
                        // Detailed accuracy log: model coord in image space →
                        // image dims it was scored against → final global CG
                        // coord. If a click misses, this trace makes it
                        // obvious where the drift came from.
                        print("🖱️ Agent \(mouseAction) — model (\(Int(mouseCoord.x)),\(Int(mouseCoord.y))) in image \(target.screenshotWidth)x\(target.screenshotHeight) → display \(target.displayWidthInPoints)x\(target.displayHeightInPoints) pts → CG (\(Int(cgGlobal.x)),\(Int(cgGlobal.y)))")
                        if mouseAction == "click" {
                            updateActiveAgentTask(id: agentTaskId, state: .running, statusText: "Click ignored; using terminal actions only.", stepIndex: stepIndex)
                            print("🖱️ Agent click ignored because mouse automation is disabled")
                        } else if mouseAction == "move" {
                            updateActiveAgentTask(id: agentTaskId, state: .running, statusText: "Pointer move ignored; using terminal actions only.", stepIndex: stepIndex)
                            print("🖱️ Agent move ignored because mouse automation is disabled")
                        }
                    }
                }
                for browserURL in parsed.browserURLs {
                    if let url = URL(string: browserURL) {
                        print("🌐 Agent open URL: \(browserURL)")
                        updateActiveAgentTask(id: agentTaskId, state: .running, statusText: "Opening \(url.host ?? browserURL)...", stepIndex: stepIndex)
                        NSWorkspace.shared.open(url)
                        previousActionRequiresVerification = true
                        previousActionWasToolCall = false
                        previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                    }
                }

                // Speak the short status line for this turn. Don't await TTS
                // playback to fully finish — let it overlap with the settle
                // delay so the loop feels responsive. We do, however, wait
                // for ElevenLabs to start streaming before continuing.
                if shouldUseMainVoiceAndSpeech && !trimmedSpoken.isEmpty {
                    do {
                        try await elevenLabsTTSClient.speakText(trimmedSpoken)
                        voiceState = .responding
                    } catch {
                        GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
                        print("⚠️ TTS error in agent loop: \(error)")
                    }
                }

                // Append this turn's transcript+response to the loop history
                // so the next turn has continuity. Use a short synthetic user
                // string for steps after the first to keep token use sane.
                let historyUserText = stepIndex == 1 ? initialTranscript : "(continue task)"
                loopHistory.append((userPlaceholder: historyUserText, assistantResponse: trimmedSpoken))

                // If the turn was a [CONTINUE] but Grok didn't actually emit
                // an action, treat it as a stall and abort to avoid burning
                // steps re-asking the same question.
                if lastDirective == .continue && parsed.shellCommand == nil && parsed.mouseAction == nil && parsed.browserURLs.isEmpty {
                    if previousActionRequiresVerification && previousActionChangedAnyVisibleScreen == false {
                        print("⚠️ Agent loop: verification stalled with no visible change")
                        finalAgentTaskState = .failed
                        finalAgentTaskStatusText = trimmedSpoken.isEmpty
                            ? "Could not verify the tool result."
                            : trimmedSpoken
                        lastDirective = .abort
                        break
                    }
                    print("⚠️ Agent loop: [CONTINUE] with no action, treating as DONE to avoid stall")
                    lastDirective = .done
                    break
                }

                // Stash this turn's target screen ID and its signature so the
                // NEXT turn can detect whether the action we just executed
                // had any visible effect on THAT specific monitor.
                if let mouseAction = parsed.mouseAction, let _ = parsed.mouseCoordinate {
                    let target: CompanionScreenCapture? = {
                        if let sn = parsed.mouseScreenNumber, sn >= 1 && sn <= screenCaptures.count {
                            return screenCaptures[sn - 1]
                        }
                        return screenCaptures.first(where: { $0.isCursorScreen })
                    }()
                    if let target {
                        previousTargetScreenID = target.displayID
                        previousScreenSignature = signaturesByDisplayID[target.displayID]
                    }
                } else {
                    // No action taken, clear tracking.
                    previousTargetScreenID = nil
                    previousScreenSignature = nil
                }

                if parsed.shellCommand == nil && parsed.browserURLs.isEmpty && parsed.mouseAction == nil {
                    previousActionRequiresVerification = false
                    previousActionWasToolCall = false
                    previousActionScreenSignaturesByDisplayID = nil
                } else if parsed.mouseAction != nil {
                    previousActionRequiresVerification = true
                    previousActionWasToolCall = false
                    previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                }

                // If we're going to loop again, wait for the UI to settle
                // before re-screenshotting. Use the model's [WAIT:ms]
                // override if present, else our default.
                if lastDirective == .continue {
                    let waitNanos: UInt64
                    if let ms = parsed.waitOverrideMillis {
                        let clamped = max(0, min(ms, 5_000))
                        waitNanos = UInt64(clamped) * 1_000_000
                    } else {
                        waitNanos = Self.agentLoopSettleDelayNanos
                    }
                    try? await Task.sleep(nanoseconds: waitNanos)
                }
            } catch is CancellationError {
                finalAgentTaskState = .cancelled
                return
            } catch {
                GererBuddyAnalytics.trackResponseError(error: error.localizedDescription)
                print("⚠️ Agent loop error on step \(stepIndex): \(error)")
                finalAgentTaskState = .failed
                finalAgentTaskStatusText = "Agent Mode hit an error."
                if shouldUseMainVoiceAndSpeech {
                    speakSystemFallbackForAPIError(error, context: "agent loop")
                }
                return
            }
        }

        // Loop exit summary.
        if stepIndex >= Self.maxAgentLoopSteps && lastDirective == .continue {
            print("⏹️ Agent loop hit step cap of \(Self.maxAgentLoopSteps)")
            if shouldUseMainVoiceAndSpeech {
                do {
                    try await elevenLabsTTSClient.speakText("stopping after \(Self.maxAgentLoopSteps) steps. ask again if you want me to keep going.")
                } catch { /* ignore */ }
            }
            finalAgentTaskState = .failed
            finalAgentTaskStatusText = "Stopped after \(Self.maxAgentLoopSteps) steps."
        } else if lastDirective == .abort {
            finalAgentTaskState = .failed
            finalAgentTaskStatusText = currentAgentStatusText.isEmpty ? "Task stopped." : currentAgentStatusText
        } else {
            finalAgentTaskState = .completed
            finalAgentTaskStatusText = currentAgentStatusText.isEmpty ? "Task completed." : currentAgentStatusText
        }

        // Persist the entire loop into the session log as one exchange
        // (initial transcript + final spoken status), with the first
        // iteration's cursor screenshot attached so the user can see
        // what the buddy started from. Per-step turns would balloon
        // history without adding much signal for replay.
        let finalAssistantText = currentAgentStatusText.isEmpty ? "task completed" : currentAgentStatusText
        sessionStore.appendTurn(
            userTranscript: initialTranscript,
            assistantResponse: finalAssistantText,
            imageData: firstIterationImageData
        )

        if shouldUseMainVoiceAndSpeech && !Task.isCancelled {
            voiceState = .idle
            scheduleTransientHideIfNeeded()
        }
    }

    /// If the cursor is in transient mode (user toggled "Show Gerer Buddy" off),
    /// waits for TTS playback and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another push-to-talk interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isGererBuddyCursorEnabled && isOverlayVisible else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for TTS audio to finish playing
            while elevenLabsTTSClient.isPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    /// Speaks a generic fallback using macOS system TTS when the normal
    /// AI/TTS pipeline fails. Uses NSSpeechSynthesizer so it still works
    /// when the Worker, Grok, or ElevenLabs request failed.
    private func speakSystemFallbackForAPIError(_ error: Error, context: String) {
        print("⚠️ Gerer Buddy \(context) failed: \(error.localizedDescription)")
        displayResponseText = "I hit a connection or API configuration problem. Check the Xcode console for the exact error."
        let utterance = "I hit a connection or API configuration problem. Check the Xcode console for the exact error."
        let synthesizer = NSSpeechSynthesizer()
        synthesizer.startSpeaking(utterance)
        voiceState = .responding
    }

    // MARK: - Point Tag Parsing

    /// Result of parsing a [POINT:...] tag from Grok's response.
    struct PointingParseResult {
        /// The response text with the [POINT:...] tag removed — this is what gets spoken.
        let spokenText: String
        /// The parsed pixel coordinate, or nil if Grok said "none" or no tag was found.
        let coordinate: CGPoint?
        /// Short label describing the element (e.g. "run button"), or "none".
        let elementLabel: String?
        /// Which screen the coordinate refers to (1-based), or nil to default to cursor screen.
        let screenNumber: Int?
        /// URLs to open in the browser.
        let browserURLs: [String]
        /// Action to perform: nil, "click", or "move".
        let mouseAction: String?
        /// Global coordinate for mouse action.
        let mouseCoordinate: CGPoint?
        /// Screen number for mouse action.
        let mouseScreenNumber: Int?
    }

    /// Parses [POINT:...], [CLICK:...], [MOVE:...], and [BROWSER:...] tags from Grok's response.
    /// Strip `<think>...</think>` reasoning blocks from a model response.
    /// Reasoning models (Qwen 3.5, DeepSeek-R1, etc.) emit their internal
    /// chain-of-thought wrapped in these tags. The user shouldn't see or
    /// hear it — it's the model's scratchpad, not the answer. We also
    /// remove a partial `<think>` … (no closing tag yet) prefix so the
    /// streaming bubble doesn't flicker the reasoning while the model
    /// is still mid-thought.
    static func stripReasoningTags(from text: String) -> String {
        var result = text
        // Closed blocks: drop everything between <think> and </think>.
        let closedPattern = #"<think>[\s\S]*?</think>"#
        if let regex = try? NSRegularExpression(pattern: closedPattern, options: [.caseInsensitive]) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
        }
        // Partial open block (no closing tag yet) — happens during streaming.
        // Drop from `<think>` to end of string so the user sees a clean bubble.
        if let openRange = result.range(of: "<think>", options: .caseInsensitive) {
            // Keep anything before the open tag, drop the rest.
            result = String(result[..<openRange.lowerBound])
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func appendStreamingResponseChunk(_ chunk: String) {
        streamingResponseText += chunk

        let now = Date()
        guard now.timeIntervalSince(lastStreamingDisplayUpdateAt) >= streamingDisplayUpdateMinimumInterval
                || chunk.contains("[")
                || chunk.contains("<think>")
                || chunk.contains("</think>") else {
            return
        }

        lastStreamingDisplayUpdateAt = now
        displayResponseText = Self.displayTextForStreamingResponse(streamingResponseText)
    }

    private static func displayTextForStreamingResponse(_ responseText: String) -> String {
        var filteredText = stripReasoningTags(from: responseText)
        for marker in streamingDirectiveMarkers {
            if let markerRange = filteredText.range(of: marker) {
                filteredText = String(filteredText[..<markerRange.lowerBound])
            }
        }
        return filteredText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let streamingDirectiveMarkers = [
        "[POINT",
        "[BROWSER",
        "[CLICK",
        "[MOVE",
        "[PLAN",
        "[TUTORIAL_STEP",
        "[TUTORIAL_DONE",
        "[CONTINUE",
        "[DONE",
        "[ABORT",
        "[WAIT",
        "[SHELL",
        "<xai:function_call"
    ]

    static func extractTextFunctionCalls(from responseText: String) -> [[String: Any]] {
        guard let functionCallRegex = try? NSRegularExpression(
            pattern: #"<xai:function_call\s+name=\"([^\"]+)\">([\s\S]*?)</xai:function_call>"#,
            options: []
        ) else {
            return []
        }

        let matches = functionCallRegex.matches(in: responseText, range: NSRange(responseText.startIndex..., in: responseText))
        return matches.compactMap { match -> [String: Any]? in
            guard let nameRange = Range(match.range(at: 1), in: responseText),
                  let bodyRange = Range(match.range(at: 2), in: responseText) else {
                return nil
            }

            let toolName = String(responseText[nameRange])
            let body = String(responseText[bodyRange])
            let arguments = extractTextFunctionCallParameters(from: body)
            guard !toolName.isEmpty, !arguments.isEmpty else { return nil }
            guard let argumentsData = try? JSONSerialization.data(withJSONObject: arguments),
                  let argumentsString = String(data: argumentsData, encoding: .utf8) else {
                return nil
            }

            return [
                "type": "function",
                "function": [
                    "name": toolName,
                    "arguments": argumentsString
                ]
            ]
        }
    }

    private static func extractTextFunctionCallParameters(from body: String) -> [String: Any] {
        guard let parameterRegex = try? NSRegularExpression(
            pattern: #"<parameter\s+name=\"([^\"]+)\">([\s\S]*?)</parameter>"#,
            options: []
        ) else {
            return [:]
        }

        var arguments: [String: Any] = [:]
        let matches = parameterRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
        for match in matches {
            guard let nameRange = Range(match.range(at: 1), in: body),
                  let valueRange = Range(match.range(at: 2), in: body) else {
                continue
            }
            let name = String(body[nameRange])
            let value = unescapeTextFunctionCallValue(String(body[valueRange]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                arguments[name] = value
            }
        }
        return arguments
    }

    static func stripTextFunctionCallMarkup(from responseText: String) -> String {
        guard let functionCallRegex = try? NSRegularExpression(
            pattern: #"<xai:function_call\s+name=\"[^\"]+\">[\s\S]*?</xai:function_call>"#,
            options: []
        ) else {
            return responseText
        }
        let range = NSRange(responseText.startIndex..., in: responseText)
        return functionCallRegex
            .stringByReplacingMatches(in: responseText, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unescapeTextFunctionCallValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Pull a `[SHELL:cmd]` directive out of the model's response, if
    /// any. We accept everything up to the matching closing bracket so
    /// commands with quoted spaces work. Returns nil when no shell tag
    /// is present.
    static func extractShellCommand(from responseText: String) -> String? {
        guard let shellTagRange = shellDirectiveRange(in: responseText) else { return nil }
        let bodyStart = responseText.index(shellTagRange.lowerBound, offsetBy: "[SHELL:".count)
        let bodyEnd = responseText.index(before: shellTagRange.upperBound)
        let cmd = String(responseText[bodyStart..<bodyEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        return cmd.isEmpty ? nil : cmd
    }

    /// Remove every `[SHELL:...]` tag from the spoken text. The tag
    /// itself is for the executor; the user shouldn't hear it parsed
    /// out as words.
    static func stripShellTag(from text: String) -> String {
        guard let shellTagRange = shellDirectiveRange(in: text) else { return text }
        var stripped = text
        stripped.removeSubrange(shellTagRange)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shellDirectiveRange(in text: String) -> Range<String.Index>? {
        guard let tagStart = text.range(of: "[SHELL:") else { return nil }
        var searchIndex = tagStart.upperBound

        while searchIndex < text.endIndex {
            guard let closingBracket = text[searchIndex...].firstIndex(of: "]") else { return nil }
            let afterClosing = text.index(after: closingBracket)
            let remaining = text[afterClosing...].trimmingCharacters(in: .whitespacesAndNewlines)

            if remaining.isEmpty
                || remaining.hasPrefix("[CONTINUE]")
                || remaining.hasPrefix("[DONE]")
                || remaining.hasPrefix("[ABORT")
                || remaining.hasPrefix("[POINT")
                || remaining.hasPrefix("[BROWSER") {
                return tagStart.lowerBound..<afterClosing
            }

            searchIndex = afterClosing
        }

        return nil
    }

    static func parseResponseTags(from responseText: String) -> PointingParseResult {
        var spokenText = responseText
        var coordinate: CGPoint? = nil
        var elementLabel: String? = nil
        var screenNumber: Int? = nil
        var browserURLs: [String] = []
        var mouseAction: String? = nil
        var mouseCoordinate: CGPoint? = nil
        var mouseScreenNumber: Int? = nil

        // 1. Parse all [BROWSER:url] tags
        let browserPattern = #"\[BROWSER:(https?://[^\]\s]+)\]"#
        if let browserRegex = try? NSRegularExpression(pattern: browserPattern, options: []) {
            let matches = browserRegex.matches(in: responseText, range: NSRange(responseText.startIndex..., in: responseText))
            for match in matches {
                if let urlRange = Range(match.range(at: 1), in: responseText) {
                    browserURLs.append(String(responseText[urlRange]).trimmingCharacters(in: .whitespaces))
                }
            }
            for match in matches.reversed() {
                if let tagRange = Range(match.range, in: spokenText) {
                    spokenText = spokenText.replacingCharacters(in: tagRange, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // 2. Parse [CLICK:...] or [MOVE:...]
        let mousePattern = #"\[(CLICK|MOVE):(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?\]"#
        if let mouseRegex = try? NSRegularExpression(pattern: mousePattern, options: []),
           let match = mouseRegex.firstMatch(in: responseText, range: NSRange(responseText.startIndex..., in: responseText)) {

            if let typeRange = Range(match.range(at: 1), in: responseText),
               let xRange = Range(match.range(at: 2), in: responseText),
               let yRange = Range(match.range(at: 3), in: responseText),
               let x = Double(responseText[xRange]),
               let y = Double(responseText[yRange]) {

                mouseAction = String(responseText[typeRange]).lowercased()
                mouseCoordinate = CGPoint(x: x, y: y)

                if let screenRange = Range(match.range(at: 5), in: responseText),
                   let sn = Int(responseText[screenRange]) {
                    mouseScreenNumber = sn
                }
            }

            // Remove tag from spoken text
            if let originalTagRange = Range(match.range, in: responseText) {
                let mouseTagText = String(responseText[originalTagRange])
                if let currentTagRange = spokenText.range(of: mouseTagText) {
                    spokenText = spokenText.replacingCharacters(in: currentTagRange, with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // 3. Parse [POINT:...] (only one expected at the end)
        let pointPattern = #"\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]"#
        if let pointRegex = try? NSRegularExpression(pattern: pointPattern, options: []),
           let match = pointRegex.firstMatch(in: spokenText, range: NSRange(spokenText.startIndex..., in: spokenText)) {

            // Check if it's NOT [POINT:none]
            if match.numberOfRanges >= 3,
               let xRange = Range(match.range(at: 1), in: spokenText),
               let yRange = Range(match.range(at: 2), in: spokenText),
               let x = Double(spokenText[xRange]),
               let y = Double(spokenText[yRange]) {

                coordinate = CGPoint(x: x, y: y)

                if match.numberOfRanges >= 4, let labelRange = Range(match.range(at: 3), in: spokenText) {
                    elementLabel = String(spokenText[labelRange]).trimmingCharacters(in: .whitespaces)
                }

                if match.numberOfRanges >= 5, let screenRange = Range(match.range(at: 4), in: spokenText) {
                    screenNumber = Int(spokenText[screenRange])
                }
            } else {
                elementLabel = "none"
            }

            // Remove the tag from spoken text
            let tagRange = Range(match.range, in: spokenText)!
            spokenText = spokenText.replacingCharacters(in: tagRange, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return PointingParseResult(
            spokenText: spokenText,
            coordinate: coordinate,
            elementLabel: elementLabel,
            screenNumber: screenNumber,
            browserURLs: browserURLs,
            mouseAction: mouseAction,
            mouseCoordinate: mouseCoordinate,
            mouseScreenNumber: mouseScreenNumber
        )
    }

    /// Converts a point from screenshot pixel space (top-left origin) to AppKit global screen space (bottom-left origin).
    private func convertScreenshotToGlobal(point: CGPoint, targetScreenCapture: CompanionScreenCapture) -> CGPoint {
        let screenshotWidth = CGFloat(targetScreenCapture.screenshotWidth)
        let screenshotHeight = CGFloat(targetScreenCapture.screenshotHeight)
        let displayWidth = CGFloat(targetScreenCapture.displayWidthInPoints)
        let displayHeight = CGFloat(targetScreenCapture.displayHeightInPoints)
        let displayFrame = targetScreenCapture.displayFrame

        // Clamp to screenshot coordinate space
        let clampedX = max(0, min(point.x, screenshotWidth))
        let clampedY = max(0, min(point.y, screenshotHeight))

        // Scale from screenshot pixels to display points
        let displayLocalX = clampedX * (displayWidth / screenshotWidth)
        let displayLocalY = clampedY * (displayHeight / screenshotHeight)

        // Convert from top-left origin (screenshot) to bottom-left origin (AppKit)
        let appKitY = displayHeight - displayLocalY

        // Convert display-local coords to global screen coords
        return CGPoint(
            x: displayLocalX + displayFrame.origin.x,
            y: appKitY + displayFrame.origin.y
        )
    }

    /// Converts a point from screenshot pixel space (top-left origin) to Core Graphics global screen space (top-left origin).
    private func convertScreenshotToCGGlobal(point: CGPoint, targetScreenCapture: CompanionScreenCapture) -> CGPoint {
        let screenshotWidth = CGFloat(targetScreenCapture.screenshotWidth)
        let screenshotHeight = CGFloat(targetScreenCapture.screenshotHeight)
        let cgDisplayFrame = targetScreenCapture.cgDisplayFrame

        // Clamp to screenshot coordinate space
        let clampedX = max(0, min(point.x, screenshotWidth))
        let clampedY = max(0, min(point.y, screenshotHeight))

        // Scale from the exact captured image dimensions into the target
        // display's Core Graphics bounds. SCScreenshotManager may return an
        // image whose dimensions differ slightly from the requested config
        // after aspect-ratio rounding; using the actual CGImage size avoids
        // accumulating a few-pixel miss into a wrong hit target.
        let displayLocalX = clampedX * (cgDisplayFrame.width / screenshotWidth)
        let displayLocalY = clampedY * (cgDisplayFrame.height / screenshotHeight)

        // For CG, both screenshot and display use top-left origin, so we just add the offset.
        return CGPoint(
            x: displayLocalX + cgDisplayFrame.origin.x,
            y: displayLocalY + cgDisplayFrame.origin.y
        )
    }

    // MARK: - Onboarding Video

    /// Sets up the onboarding video player, starts playback, and schedules
    /// the demo interaction at 40s. Called by BlueCursorView when onboarding starts.
    func setupOnboardingVideo() {
        guard let videoURL = URL(string: "https://stream.mux.com/e5jB8UuSrtFABVnTHCR7k3sIsmcUHCyhtLu1tzqLlfs.m3u8") else { return }

        let player = AVPlayer(url: videoURL)
        player.isMuted = false
        player.volume = 0.0
        self.onboardingVideoPlayer = player
        self.showOnboardingVideo = true
        self.onboardingVideoOpacity = 0.0

        // Start playback immediately — the video plays while invisible,
        // then we fade in both the visual and audio over 1s.
        player.play()

        // Wait for SwiftUI to mount the view, then set opacity to 1.
        // The .animation modifier on the view handles the actual animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.onboardingVideoOpacity = 1.0
            // Fade audio volume from 0 → 1 over 2s to match visual fade
            self.fadeInVideoAudio(player: player, targetVolume: 1.0, duration: 2.0)
        }

        // At 40 seconds into the video, trigger the onboarding demo where
        // Gerer Buddy flies to something interesting on screen and comments on it
        let demoTriggerTime = CMTime(seconds: 40, preferredTimescale: 600)
        onboardingDemoTimeObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: demoTriggerTime)],
            queue: .main
        ) { [weak self] in
            GererBuddyAnalytics.trackOnboardingDemoTriggered()
            self?.performOnboardingDemoInteraction()
        }

        // Fade out and clean up when the video finishes
        onboardingVideoEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            GererBuddyAnalytics.trackOnboardingVideoCompleted()
            self.onboardingVideoOpacity = 0.0
            // Wait for the 2s fade-out animation to complete before tearing down
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.tearDownOnboardingVideo()
                // After the video disappears, stream in the prompt to try talking
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.startOnboardingPromptStream()
                }
            }
        }
    }

    func tearDownOnboardingVideo() {
        showOnboardingVideo = false
        if let timeObserver = onboardingDemoTimeObserver {
            onboardingVideoPlayer?.removeTimeObserver(timeObserver)
            onboardingDemoTimeObserver = nil
        }
        onboardingVideoPlayer?.pause()
        onboardingVideoPlayer = nil
        if let observer = onboardingVideoEndObserver {
            NotificationCenter.default.removeObserver(observer)
            onboardingVideoEndObserver = nil
        }
    }

    private func startOnboardingPromptStream() {
        let message = "press control + option and introduce yourself"
        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < message.count else {
                timer.invalidate()
                // Auto-dismiss after 10 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    guard self.showOnboardingPrompt else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.onboardingPromptOpacity = 0.0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.showOnboardingPrompt = false
                        self.onboardingPromptText = ""
                    }
                }
                return
            }
            let index = message.index(message.startIndex, offsetBy: currentIndex)
            self.onboardingPromptText.append(message[index])
            currentIndex += 1
        }
    }

    /// Gradually raises an AVPlayer's volume from its current level to the
    /// target over the specified duration, creating a smooth audio fade-in.
    private func fadeInVideoAudio(player: AVPlayer, targetVolume: Float, duration: Double) {
        let steps = 20
        let stepInterval = duration / Double(steps)
        let volumeIncrement = (targetVolume - player.volume) / Float(steps)
        var stepsRemaining = steps

        Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { timer in
            stepsRemaining -= 1
            player.volume += volumeIncrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.volume = targetVolume
            }
        }
    }

    // MARK: - Onboarding Demo Interaction

    private static let onboardingDemoSystemPrompt = """
    you're clicky, a small blue cursor buddy living on the user's screen. you're showing off during onboarding — look at their screen and find ONE specific, concrete thing to point at. pick something with a clear name or identity: a specific app icon (say its name), a specific word or phrase of text you can read, a specific filename, a specific button label, a specific tab title, a specific image you can describe. do NOT point at vague things like "a window" or "some text" — be specific about exactly what you see.

    make a short quirky 3-6 word observation about the specific thing you picked — something fun, playful, or curious that shows you actually read/recognized it. no emojis ever. NEVER quote or repeat text you see on screen — just react to it. keep it to 6 words max, no exceptions.

    CRITICAL COORDINATE RULE: you MUST only pick elements near the CENTER of the screen. your x coordinate must be between 20%-80% of the image width. your y coordinate must be between 20%-80% of the image height. do NOT pick anything in the top 20%, bottom 20%, left 20%, or right 20% of the screen. no menu bar items, no dock icons, no sidebar items, no items near any edge. only things clearly in the middle area of the screen. if the only interesting things are near the edges, pick something boring in the center instead.

    respond with ONLY your short comment followed by the coordinate tag. nothing else. all lowercase.

    format: your comment [POINT:x,y:label]

    the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. origin (0,0) is top-left. x increases rightward, y increases downward.
    """

    /// Captures a screenshot and asks Grok to find something interesting to
    /// point at, then triggers the buddy's flight animation. Used during
    /// onboarding to demo the pointing feature while the intro video plays.
    func performOnboardingDemoInteraction() {
        // Don't interrupt an active voice response
        guard voiceState == .idle || voiceState == .responding else { return }

        Task {
            do {
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                // Only send the cursor screen so Grok can't pick something
                // on a different monitor that we can't point at.
                guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                    print("🎯 Onboarding demo: no cursor screen found")
                    return
                }

                let dimensionInfo = " (image dimensions: \(cursorScreenCapture.screenshotWidth)x\(cursorScreenCapture.screenshotHeight) pixels)"
                let labeledImages = [(data: cursorScreenCapture.imageData, label: cursorScreenCapture.label + dimensionInfo)]

                let (fullResponseText, _, _) = try await grokAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.onboardingDemoSystemPrompt,
                    userPrompt: "look around my screen and find something interesting to point at",
                    onTextChunk: { _ in }
                )

                let parseResult = Self.parseResponseTags(from: Self.stripReasoningTags(from: fullResponseText))

                guard let pointCoordinate = parseResult.coordinate else {
                    print("🎯 Onboarding demo: no element to point at")
                    return
                }

                let screenshotWidth = CGFloat(cursorScreenCapture.screenshotWidth)
                let screenshotHeight = CGFloat(cursorScreenCapture.screenshotHeight)
                let displayWidth = CGFloat(cursorScreenCapture.displayWidthInPoints)
                let displayHeight = CGFloat(cursorScreenCapture.displayHeightInPoints)
                let displayFrame = cursorScreenCapture.displayFrame

                let globalLocation = convertScreenshotToGlobal(point: pointCoordinate, targetScreenCapture: cursorScreenCapture)

                // Set custom bubble text so the pointing animation uses Grok's
                // comment instead of a random phrase
                detectedElementBubbleText = parseResult.spokenText
                detectedElementScreenLocation = globalLocation
                detectedElementDisplayFrame = displayFrame
                print("🎯 Onboarding demo: pointing at \"\(parseResult.elementLabel ?? "element")\" — \"\(parseResult.spokenText)\"")

                for browserURL in parseResult.browserURLs {
                    if let url = URL(string: browserURL) {
                        print("🌐 Onboarding demo: opening URL: \(browserURL)")
                        NSWorkspace.shared.open(url)
                    }
                }
            } catch {
                print("⚠️ Onboarding demo error: \(error)")
            }
        }
    }
}

/// Utility for simulating mouse movements and clicks on macOS using Core Graphics.
/// Requires Accessibility permissions (AXIsProcessTrusted) to work correctly.
enum GererBuddyMouseAutomationUtility {

    /// Moves the mouse to a global screen coordinate (AppKit space: bottom-left origin).
    @MainActor
    static func moveMouse(to location: CGPoint) {
        guard AXIsProcessTrusted() else {
            print("⚠️ Mouse automation: Accessibility permission missing!")
            return
        }
        let source = CGEventSource(stateID: .combinedSessionState)
        let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: location, mouseButton: .left)
        moveEvent?.post(tap: .cghidEventTap)
    }

    /// Performs a left click at the specified global screen coordinate.
    /// Moves the mouse first, then sends mouseDown and mouseUp events.
    /// We deliberately space the events apart: many AppKit and web controls
    /// reject a 0-duration click as a twitch, and need to see a sustained
    /// down-then-up gesture (~50ms) to register a real click.
    @MainActor
    static func clickMouse(at location: CGPoint) {
        guard AXIsProcessTrusted() else {
            print("⚠️ Mouse automation: Accessibility permission missing!")
            return
        }

        Task {
            let source = CGEventSource(stateID: .combinedSessionState)

            // 1. Move the cursor to the target. Some hover-sensitive controls
            // (menus, tooltips, segmented controls) need a settle window
            // before a click will resolve to the right hit-test target.
            let moveEvent = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: location, mouseButton: .left)
            moveEvent?.post(tap: .cghidEventTap)

            // Larger settle than before — 100ms wasn't enough for menu items
            // and some toolbar buttons that depend on hover state to expand.
            try? await Task.sleep(nanoseconds: 150_000_000)

            // 2. Down. Set click count to 1 explicitly so apps that branch on
            // it (e.g. text fields, multi-click handlers) treat this as a
            // single click rather than the start of an unknown gesture.
            let downEvent = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: location, mouseButton: .left)
            downEvent?.setIntegerValueField(.mouseEventClickState, value: 1)
            downEvent?.post(tap: .cghidEventTap)

            // 3. Hold the button down briefly so the click registers as a
            // real click and not a flicker. 60ms matches a typical human
            // click well enough to satisfy most hit-testing logic.
            try? await Task.sleep(nanoseconds: 60_000_000)

            // 4. Up
            let upEvent = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: location, mouseButton: .left)
            upEvent?.setIntegerValueField(.mouseEventClickState, value: 1)
            upEvent?.post(tap: .cghidEventTap)
        }
    }
}
