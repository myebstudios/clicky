//
//  AgentRuntime.swift
//  gerer-buddy
//
//  Owns the bounded Agent Mode loop. CompanionManager remains responsible
//  for app state, voice state, session persistence, and overlay UI; this
//  runtime owns perceive -> model -> structured action -> verify -> repeat.
//

import CoreGraphics
import Foundation

struct AgentRuntimeResult {
    let taskState: BuddyAgentTaskState
    let statusText: String
    let firstIterationImageData: Data?
}

enum AgentRuntimeEvent {
    case taskUpdated(state: BuddyAgentTaskState?, statusText: String?, stepIndex: Int?)
    case timeline(AgentTaskTimelineEntry.Kind, String)
    case streamingResponseText(String)
    case displayResponseText(String)
    case planText(String)
    case statusText(String)
    case pendingShellCommand(String?)
    case shellCountdown(Int)
    case shellOutput(String)
    case voiceShouldReturnToIdle
    case voiceShouldRespond
}

@MainActor
final class AgentRuntime {
    typealias EventHandler = @MainActor (AgentRuntimeEvent) -> Void
    typealias StatusSpeaker = @MainActor (String) async throws -> Void
    typealias URLHandler = @MainActor (URL) -> Void

    struct Configuration {
        let maxStepCount: Int
        let settleDelayNanos: UInt64
        let shouldUseMainVoiceAndSpeech: Bool
    }

    struct ScreenshotSignature: Equatable {
        let byteCount: Int
        let samples: [UInt64]
    }

    private let configuration: Configuration
    private let grokAPI: GrokAPI
    private let computerUseExecutor: ComputerUseExecutor
    private let toolPolicy: AgentToolPolicy
    private let availableMCPTools: [String: [MCPTool]]
    private let mcpClients: [String: MCPClient]
    private let systemPrompt: String
    private let initialHistory: [(userPlaceholder: String, assistantResponse: String)]
    private let workspaceContext: String
    private let speakStatusLine: StatusSpeaker
    private let openURL: URLHandler
    private let handleEvent: EventHandler

    init(
        configuration: Configuration,
        grokAPI: GrokAPI,
        computerUseExecutor: ComputerUseExecutor,
        availableMCPTools: [String: [MCPTool]],
        mcpClients: [String: MCPClient],
        systemPrompt: String,
        initialHistory: [(userPlaceholder: String, assistantResponse: String)],
        workspaceContext: String,
        speakStatusLine: @escaping StatusSpeaker,
        openURL: @escaping URLHandler,
        handleEvent: @escaping EventHandler
    ) {
        self.configuration = configuration
        self.grokAPI = grokAPI
        self.computerUseExecutor = computerUseExecutor
        self.toolPolicy = AgentToolPolicy(computerUseExecutor: computerUseExecutor)
        self.availableMCPTools = availableMCPTools
        self.mcpClients = mcpClients
        self.systemPrompt = systemPrompt
        self.initialHistory = initialHistory
        self.workspaceContext = workspaceContext
        self.speakStatusLine = speakStatusLine
        self.openURL = openURL
        self.handleEvent = handleEvent
    }

    func run(initialTranscript: String) async throws -> AgentRuntimeResult {
        var finalTaskState: BuddyAgentTaskState = .completed
        var finalStatusText = "Task completed."
        var currentStatusText = ""
        var loopHistory = initialHistory
        var stepIndex = 0
        var shouldContinue = true
        var forcedNextPrompt: String?
        var firstIterationImageData: Data?
        var previousActionRequiringVerification: AgentActionExecutionResult?
        var previousActionScreenSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature]?

        while stepIndex < configuration.maxStepCount && shouldContinue && !Task.isCancelled {
            stepIndex += 1
            handleEvent(.taskUpdated(
                state: stepIndex == 1 ? .planning : .running,
                statusText: stepIndex == 1 ? "Looking at the screen..." : "Checking the result...",
                stepIndex: stepIndex
            ))
            handleEvent(.timeline(stepIndex == 1 ? .planning : .screenshot, stepIndex == 1 ? "Planning from current screen." : "Captured updated screen."))

            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            guard !Task.isCancelled else {
                return AgentRuntimeResult(taskState: .cancelled, statusText: "Task cancelled.", firstIterationImageData: firstIterationImageData)
            }

            if stepIndex == 1 {
                firstIterationImageData = screenCaptures.first(where: { $0.isCursorScreen })?.imageData
                    ?? screenCaptures.first?.imageData
            }

            let currentSignaturesByDisplayID = Dictionary(uniqueKeysWithValues: screenCaptures.map { ($0.displayID, Self.makeScreenshotSignature(from: $0.imageData)) })

            if let actionRequiringVerification = previousActionRequiringVerification {
                let verificationResult = AgentVerifier.verify(
                    executionResult: actionRequiringVerification,
                    previousSignaturesByDisplayID: previousActionScreenSignaturesByDisplayID,
                    currentSignaturesByDisplayID: currentSignaturesByDisplayID
                )
                handleEvent(.timeline(.verification, verificationResult.summary))
                if verificationResult.passed {
                    previousActionRequiringVerification = nil
                    previousActionScreenSignaturesByDisplayID = nil
                    self.handleEvent(.taskUpdated(state: .running, statusText: "Verified. Continuing...", stepIndex: stepIndex))
                } else {
                    forcedNextPrompt = """
                    Verification failed: \(verificationResult.summary)

                    Continue the same task. Choose a corrective structured action, or return an abort action if you cannot continue safely.
                    """
                }
            }

            let labeledImages = screenCaptures.map { capture -> (data: Data, label: String) in
                let dimensionInfo = " (image dimensions: \(capture.screenshotWidth)x\(capture.screenshotHeight) pixels)"
                return (data: capture.imageData, label: capture.label + dimensionInfo)
            }

            let userPrompt = stepPrompt(
                initialTranscript: initialTranscript,
                stepIndex: stepIndex,
                forcedNextPrompt: forcedNextPrompt
            )
            forcedNextPrompt = nil

            if configuration.shouldUseMainVoiceAndSpeech {
                handleEvent(.streamingResponseText(""))
                handleEvent(.displayResponseText(""))
            }

            handleEvent(.timeline(.model, "Requesting next structured action."))
            let (fullResponseText, _, _) = try await grokAPI.analyzeImageStreaming(
                images: labeledImages,
                systemPrompt: systemPrompt,
                conversationHistory: loopHistory,
                userPrompt: userPrompt,
                tools: nil,
                onTextChunk: { [weak self] chunk in
                    guard let self else { return }
                    if self.configuration.shouldUseMainVoiceAndSpeech {
                        self.handleEvent(.streamingResponseText(chunk))
                    }
                }
            )
            handleEvent(.displayResponseText(Self.displayTextForStreamingResponse(fullResponseText)))

            guard !Task.isCancelled else {
                return AgentRuntimeResult(taskState: .cancelled, statusText: "Task cancelled.", firstIterationImageData: firstIterationImageData)
            }

            let agentTurn: AgentTurn
            do {
                agentTurn = try AgentTurn.parse(from: fullResponseText)
            } catch {
                handleEvent(.timeline(.error, "Model returned invalid Agent Mode JSON."))
                loopHistory.append((userPlaceholder: userPrompt, assistantResponse: fullResponseText))
                forcedNextPrompt = """
                Your previous response was not valid Agent Mode JSON. Return exactly one JSON object using the required schema. Do not include markdown or tags.
                """
                continue
            }

            if let plan = agentTurn.plan, !plan.isEmpty {
                handleEvent(.planText(plan))
                handleEvent(.timeline(.planning, plan))
            }

            let spokenText = agentTurn.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !spokenText.isEmpty {
                currentStatusText = spokenText
                handleEvent(.statusText(spokenText))
                handleEvent(.taskUpdated(state: .running, statusText: spokenText, stepIndex: stepIndex))
            }

            if configuration.shouldUseMainVoiceAndSpeech && !spokenText.isEmpty {
                do {
                    try await speakStatusLine(spokenText)
                    handleEvent(.voiceShouldRespond)
                } catch {
                    GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
                    print("⚠️ TTS error in agent loop: \(error)")
                }
            }

            loopHistory.append((userPlaceholder: stepIndex == 1 ? initialTranscript : "(continue task)", assistantResponse: fullResponseText))

            let action = normalizedAction(from: agentTurn)
            let hadUnverifiedActionBeforeCurrentAction = previousActionRequiringVerification != nil
            let actionResult = await execute(action: action, currentSignaturesByDisplayID: currentSignaturesByDisplayID, stepIndex: stepIndex)

            if AgentVerifier.requiresVerification(for: action, policyDecision: actionResult.policyDecision) {
                previousActionRequiringVerification = actionResult
                previousActionScreenSignaturesByDisplayID = currentSignaturesByDisplayID
            } else if !hadUnverifiedActionBeforeCurrentAction {
                previousActionRequiringVerification = nil
                previousActionScreenSignaturesByDisplayID = nil
            }

            switch action {
            case .done:
                if hadUnverifiedActionBeforeCurrentAction {
                    forcedNextPrompt = "The previous action still needs verification. Continue with a read-only verification action before returning done."
                    shouldContinue = true
                } else {
                    handleEvent(.timeline(.done, "Task completed."))
                    finalTaskState = .completed
                    finalStatusText = currentStatusText.isEmpty ? "Task completed." : currentStatusText
                    shouldContinue = false
                }
            case .abort(let reason):
                let abortStatusText = reason.isEmpty ? (currentStatusText.isEmpty ? "Task stopped." : currentStatusText) : reason
                handleEvent(.timeline(.abort, abortStatusText))
                finalTaskState = .failed
                finalStatusText = abortStatusText
                shouldContinue = false
            default:
                shouldContinue = agentTurn.directive == .continue
                if !shouldContinue {
                    finalTaskState = agentTurn.directive == .abort ? .failed : .completed
                    finalStatusText = currentStatusText.isEmpty ? "Task completed." : currentStatusText
                }
            }

            if shouldContinue {
                let waitNanos = waitDuration(for: action)
                try? await Task.sleep(nanoseconds: waitNanos)
            }
        }

        if stepIndex >= configuration.maxStepCount && shouldContinue {
            if configuration.shouldUseMainVoiceAndSpeech {
                try? await speakStatusLine("stopping after \(configuration.maxStepCount) steps. ask again if you want me to keep going.")
            }
            finalTaskState = .failed
            finalStatusText = "Stopped after \(configuration.maxStepCount) steps."
            handleEvent(.timeline(.abort, finalStatusText))
        }

        return AgentRuntimeResult(
            taskState: finalTaskState,
            statusText: finalStatusText,
            firstIterationImageData: firstIterationImageData
        )
    }

    private func stepPrompt(
        initialTranscript: String,
        stepIndex: Int,
        forcedNextPrompt: String?
    ) -> String {
        var parts: [String] = []
        if !workspaceContext.isEmpty {
            parts.append(workspaceContext)
        }
        let toolContext = mcpToolContextForPrompt()
        if !toolContext.isEmpty {
            parts.append(toolContext)
        }
        if let forcedNextPrompt {
            parts.append(forcedNextPrompt)
        } else if stepIndex == 1 {
            parts.append(initialTranscript)
        } else {
            parts.append("The previous action has been performed. Use the current screenshot and return the next structured Agent Mode JSON object.")
        }
        return parts.joined(separator: "\n\n")
    }

    private func mcpToolContextForPrompt() -> String {
        let toolLines = availableMCPTools
            .flatMap { serverId, tools in
                tools.map { tool in
                    "- \(tool.name) (server: \(serverId)): \(tool.description ?? "no description")"
                }
            }
            .sorted()
        guard !toolLines.isEmpty else { return "" }
        return "available MCP tools for structured mcpTool actions:\n" + toolLines.joined(separator: "\n")
    }

    private func normalizedAction(from turn: AgentTurn) -> AgentAction {
        if let action = turn.action {
            return action
        }
        switch turn.directive {
        case .continue:
            return .wait(milliseconds: Int(configuration.settleDelayNanos / 1_000_000))
        case .done:
            return .done
        case .abort:
            return .abort(reason: turn.spokenText)
        }
    }

    private func execute(
        action: AgentAction,
        currentSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature],
        stepIndex: Int
    ) async -> AgentActionExecutionResult {
        let policyDecision = toolPolicy.decision(for: action)
        switch policyDecision {
        case .blocked(let reason):
            handleEvent(.timeline(.error, "Blocked \(action.displayName): \(reason)"))
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: reason, openedBrowserURL: nil)
        case .readOnly:
            handleEvent(.timeline(.action, "\(action.displayName) is read-only."))
        case .requiresCountdown:
            handleEvent(.timeline(.action, "\(action.displayName) will run after countdown."))
        case .mutating:
            handleEvent(.timeline(.action, "\(action.displayName) may change app state."))
        }

        switch action {
        case .shell(let command):
            handleEvent(.taskUpdated(state: .running, statusText: "Running terminal command...", stepIndex: stepIndex))
            handleEvent(.pendingShellCommand(command))
            if configuration.shouldUseMainVoiceAndSpeech {
                handleEvent(.voiceShouldReturnToIdle)
            }
            let shellResult = await computerUseExecutor.runWithCancelWindow(
                command,
                onCountdownTick: { [weak self] remaining in
                    self?.handleEvent(.shellCountdown(remaining))
                }
            )
            handleEvent(.pendingShellCommand(nil))
            handleEvent(.shellCountdown(0))
            handleEvent(.shellOutput(shellResult.output))
            handleEvent(.taskUpdated(state: .running, statusText: shellResult.summary, stepIndex: stepIndex))
            handleEvent(.timeline(.toolResult, shellResult.summary))
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: shellResult, mcpResultText: nil, mcpErrorText: nil, openedBrowserURL: nil)

        case .browser(let urlString):
            guard let url = URL(string: urlString) else {
                let message = "Invalid browser URL."
                handleEvent(.timeline(.error, message))
                return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: message, openedBrowserURL: nil)
            }
            handleEvent(.taskUpdated(state: .running, statusText: "Opening \(url.host ?? urlString)...", stepIndex: stepIndex))
            openURL(url)
            handleEvent(.timeline(.action, "Opened \(url.host ?? urlString)."))
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: nil, openedBrowserURL: url)

        case .mcpTool(let name, let arguments):
            let plainArguments = arguments.mapValues { $0.value }
            guard let client = mcpClient(forToolNamed: name) else {
                let message = "No active MCP server provides \(name)."
                handleEvent(.timeline(.error, message))
                return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: message, openedBrowserURL: nil)
            }
            do {
                handleEvent(.taskUpdated(state: .running, statusText: "Using \(name)...", stepIndex: stepIndex))
                let result = try await client.callTool(name: name, arguments: plainArguments)
                let trimmedResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                handleEvent(.timeline(.toolResult, trimmedResult.isEmpty ? "\(name) completed." : "\(name): \(trimmedResult.prefix(160))"))
                return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: trimmedResult, mcpErrorText: nil, openedBrowserURL: nil)
            } catch {
                let message = "\(name) failed: \(error.localizedDescription)"
                handleEvent(.timeline(.error, message))
                return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: message, openedBrowserURL: nil)
            }

        case .wait(let milliseconds):
            let clampedMilliseconds = max(0, min(milliseconds, 5_000))
            handleEvent(.timeline(.action, "Waiting \(clampedMilliseconds)ms."))
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: nil, openedBrowserURL: nil)

        case .done:
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: nil, openedBrowserURL: nil)

        case .abort(let reason):
            return AgentActionExecutionResult(action: action, policyDecision: policyDecision, shellResult: nil, mcpResultText: nil, mcpErrorText: reason, openedBrowserURL: nil)
        }
    }

    private func waitDuration(for action: AgentAction) -> UInt64 {
        if case .wait(let milliseconds) = action {
            return UInt64(max(0, min(milliseconds, 5_000))) * 1_000_000
        }
        return configuration.settleDelayNanos
    }

    private func mcpClient(forToolNamed toolName: String) -> MCPClient? {
        for (serverId, tools) in availableMCPTools where tools.contains(where: { $0.name == toolName }) {
            return mcpClients[serverId]
        }
        return nil
    }

    private static func makeScreenshotSignature(from data: Data) -> ScreenshotSignature {
        let count = data.count
        guard count >= 64 else {
            return ScreenshotSignature(byteCount: count, samples: [])
        }
        let offsets = [count / 8, count / 4, count / 2, (count * 3) / 4]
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

    private static func displayTextForStreamingResponse(_ responseText: String) -> String {
        let filteredText = CompanionManager.stripReasoningTags(from: responseText)
        return filteredText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
