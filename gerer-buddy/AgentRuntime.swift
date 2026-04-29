//
//  AgentRuntime.swift
//  gerer-buddy
//
//  Owns the bounded Agent Mode loop. CompanionManager remains responsible
//  for app state, voice state, session persistence, and overlay UI; this
//  runtime owns perceive -> model -> tool/action -> verify -> repeat.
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

    private enum Directive {
        case `continue`
        case done
        case abort
    }

    private struct ParsedTurn {
        let spokenText: String
        let mouseAction: String?
        let mouseCoordinate: CGPoint?
        let mouseScreenNumber: Int?
        let browserURLs: [String]
        let shellCommand: String?
        let directive: Directive
        let waitOverrideMillis: Int?
        let plan: String?
    }

    private struct ScreenshotSignature: Equatable {
        let byteCount: Int
        let samples: [UInt64]
    }

    private let configuration: Configuration
    private let grokAPI: GrokAPI
    private let computerUseExecutor: ComputerUseExecutor
    private let availableMCPTools: [String: [MCPTool]]
    private let mcpClients: [String: MCPClient]
    private let systemPrompt: String
    private let initialHistory: [(userPlaceholder: String, assistantResponse: String)]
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
        speakStatusLine: @escaping StatusSpeaker,
        openURL: @escaping URLHandler,
        handleEvent: @escaping EventHandler
    ) {
        self.configuration = configuration
        self.grokAPI = grokAPI
        self.computerUseExecutor = computerUseExecutor
        self.availableMCPTools = availableMCPTools
        self.mcpClients = mcpClients
        self.systemPrompt = systemPrompt
        self.initialHistory = initialHistory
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
        var lastDirective: Directive = .continue
        var forcedNextPrompt: String?
        var firstIterationImageData: Data?

        var previousTargetScreenID: CGDirectDisplayID?
        var previousScreenSignature: ScreenshotSignature?
        var previousActionScreenSignaturesByDisplayID: [CGDirectDisplayID: ScreenshotSignature]?
        var previousActionRequiresVerification = false
        var previousActionWasToolCall = false
        var consecutiveNoChangeCount = 0
        let maxConsecutiveNoChange = 2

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

        while stepIndex < configuration.maxStepCount && lastDirective == .continue && !Task.isCancelled {
            stepIndex += 1
            handleEvent(.taskUpdated(
                state: stepIndex == 1 ? .planning : .running,
                statusText: stepIndex == 1 ? "Looking at the screen..." : "Checking the result...",
                stepIndex: stepIndex
            ))

            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            guard !Task.isCancelled else {
                return AgentRuntimeResult(taskState: .cancelled, statusText: "Task cancelled.", firstIterationImageData: firstIterationImageData)
            }

            if stepIndex == 1 {
                firstIterationImageData = screenCaptures.first(where: { $0.isCursorScreen })?.imageData
                    ?? screenCaptures.first?.imageData
            }

            let signaturesByDisplayID = Dictionary(uniqueKeysWithValues: screenCaptures.map { ($0.displayID, Self.makeScreenshotSignature(from: $0.imageData)) })

            var screenLooksUnchanged = false
            if stepIndex > 1, let previousTargetScreenID, let previousScreenSignature {
                if let currentSignature = signaturesByDisplayID[previousTargetScreenID] {
                    screenLooksUnchanged = (previousScreenSignature == currentSignature)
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

            if consecutiveNoChangeCount >= maxConsecutiveNoChange {
                let abortLine = "i tried clicking but the screen isn't responding. my coordinates are probably a few pixels off. could you click it once and i'll continue from there?"
                if configuration.shouldUseMainVoiceAndSpeech {
                    try? await speakStatusLine(abortLine)
                }
                handleEvent(.statusText(abortLine))
                return AgentRuntimeResult(taskState: .failed, statusText: abortLine, firstIterationImageData: firstIterationImageData)
            }

            let labeledImages = screenCaptures.map { capture -> (data: Data, label: String) in
                let dimensionInfo = " (image dimensions: \(capture.screenshotWidth)x\(capture.screenshotHeight) pixels)"
                return (data: capture.imageData, label: capture.label + dimensionInfo)
            }

            let stepPrompt: String
            if let currentForcedNextPrompt = forcedNextPrompt {
                stepPrompt = currentForcedNextPrompt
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

            if configuration.shouldUseMainVoiceAndSpeech {
                handleEvent(.streamingResponseText(""))
                handleEvent(.displayResponseText(""))
            }

            let (fullResponseText, assistantToolCalls, _) = try await grokAPI.analyzeImageStreaming(
                images: labeledImages,
                systemPrompt: systemPrompt,
                conversationHistory: loopHistory,
                userPrompt: stepPrompt,
                tools: mcpToolsAsFunctions.isEmpty ? nil : mcpToolsAsFunctions,
                onTextChunk: { [weak self] chunk in
                    guard let self else { return }
                    if self.configuration.shouldUseMainVoiceAndSpeech {
                        self.handleEvent(.streamingResponseText(chunk))
                    }
                }
            )

            let textFunctionCalls = Self.extractTextFunctionCalls(from: fullResponseText)
            let normalizedToolCalls = (assistantToolCalls ?? []) + textFunctionCalls
            let responseTextWithoutTextFunctionCalls = Self.stripTextFunctionCallMarkup(from: fullResponseText)
            if !textFunctionCalls.isEmpty {
                print("🛠️ Agent parsed \(textFunctionCalls.count) text-encoded tool call(s)")
            }
            if configuration.shouldUseMainVoiceAndSpeech {
                handleEvent(.displayResponseText(Self.displayTextForStreamingResponse(responseTextWithoutTextFunctionCalls)))
            }

            guard !Task.isCancelled else {
                return AgentRuntimeResult(taskState: .cancelled, statusText: "Task cancelled.", firstIterationImageData: firstIterationImageData)
            }

            if !normalizedToolCalls.isEmpty {
                var toolResults: [String] = []
                for toolCall in normalizedToolCalls {
                    guard let function = toolCall["function"] as? [String: Any],
                          let name = function["name"] as? String,
                          let argumentsString = function["arguments"] as? String,
                          let argumentsData = argumentsString.data(using: .utf8),
                          let arguments = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
                        continue
                    }

                    var executed = false
                    for (serverId, tools) in availableMCPTools where tools.contains(where: { $0.name == name }) {
                        if let client = mcpClients[serverId] {
                            handleEvent(.statusText("Executing \(name)..."))
                            handleEvent(.taskUpdated(state: .running, statusText: "Using \(name)...", stepIndex: stepIndex))
                            do {
                                let result = try await client.callTool(name: name, arguments: arguments)
                                let trimmedResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                                toolResults.append("Tool '\(name)' result: \(trimmedResult.isEmpty ? "completed with no returned content" : trimmedResult)")
                                executed = true
                            } catch {
                                toolResults.append("Tool '\(name)' failed: \(error)")
                            }
                        }
                        break
                    }

                    if !executed {
                        toolResults.append("Tool '\(name)' not found in any active server.")
                    }
                }

                loopHistory.append((userPlaceholder: stepPrompt, assistantResponse: responseTextWithoutTextFunctionCalls))
                forcedNextPrompt = """
                Tool results:
                \(toolResults.joined(separator: "\n\n"))

                A tool call is not enough to finish the task. Check the new screenshot and verify the requested change is visible. If it is not visible, use a read-only MCP query or take a corrective action. Only use [DONE] if the screenshot or a read-only tool result confirms the requested result exists.
                """
                previousActionRequiresVerification = true
                previousActionWasToolCall = true
                previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                previousTargetScreenID = nil
                previousScreenSignature = nil
                continue
            }

            let parsed = Self.parseAgentTurn(from: Self.stripReasoningTags(from: responseTextWithoutTextFunctionCalls))
            lastDirective = parsed.directive

            if let plan = parsed.plan {
                handleEvent(.planText(plan))
                handleEvent(.taskUpdated(state: .running, statusText: "Following the plan.", stepIndex: stepIndex))
            }

            let trimmedSpoken = parsed.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSpoken.isEmpty {
                currentStatusText = trimmedSpoken
                handleEvent(.statusText(trimmedSpoken))
                handleEvent(.taskUpdated(state: .running, statusText: trimmedSpoken, stepIndex: stepIndex))
            }

            print("🤖 Agent step \(stepIndex)/\(configuration.maxStepCount) — directive: \(lastDirective), spoken: \"\(trimmedSpoken)\"")

            if lastDirective == .done,
               previousActionRequiresVerification,
               previousActionWasToolCall,
               previousActionChangedAnyVisibleScreen == false {
                lastDirective = .continue
                handleEvent(.statusText("Verifying the tool result..."))
                handleEvent(.taskUpdated(state: .running, statusText: "Verifying the tool result...", stepIndex: stepIndex))
                loopHistory.append((userPlaceholder: stepPrompt, assistantResponse: responseTextWithoutTextFunctionCalls))
                forcedNextPrompt = """
                The previous MCP tool call reported a result, but the screenshots still do not show the requested change. Do not claim the task is done. Use a read-only MCP query to inspect the actual app state, or run a corrective action that makes the result visible. If verification fails, respond with [ABORT:reason].
                """
                continue
            }

            if let shellCommand = parsed.shellCommand {
                handleEvent(.taskUpdated(state: .running, statusText: "Running terminal command...", stepIndex: stepIndex))
                handleEvent(.pendingShellCommand(shellCommand))
                if configuration.shouldUseMainVoiceAndSpeech {
                    handleEvent(.voiceShouldReturnToIdle)
                }
                let shellResult = await computerUseExecutor.runWithCancelWindow(
                    shellCommand,
                    onCountdownTick: { [weak self] remaining in
                        self?.handleEvent(.shellCountdown(remaining))
                    }
                )
                handleEvent(.pendingShellCommand(nil))
                handleEvent(.shellCountdown(0))
                handleEvent(.shellOutput(shellResult.output))
                handleEvent(.taskUpdated(state: .running, statusText: shellResult.summary, stepIndex: stepIndex))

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

            if let mouseAction = parsed.mouseAction, let mouseCoordinate = parsed.mouseCoordinate {
                let target: CompanionScreenCapture? = {
                    if let screenNumber = parsed.mouseScreenNumber, screenNumber >= 1 && screenNumber <= screenCaptures.count {
                        return screenCaptures[screenNumber - 1]
                    }
                    return screenCaptures.first(where: { $0.isCursorScreen })
                }()
                if let target {
                    let cgGlobal = Self.convertScreenshotToCGGlobal(point: mouseCoordinate, targetScreenCapture: target)
                    print("🖱️ Agent \(mouseAction) ignored — model (\(Int(mouseCoordinate.x)),\(Int(mouseCoordinate.y))) in image \(target.screenshotWidth)x\(target.screenshotHeight) → CG (\(Int(cgGlobal.x)),\(Int(cgGlobal.y)))")
                    let status = mouseAction == "click"
                        ? "Click ignored; using terminal actions only."
                        : "Pointer move ignored; using terminal actions only."
                    handleEvent(.taskUpdated(state: .running, statusText: status, stepIndex: stepIndex))
                }
            }

            for browserURL in parsed.browserURLs {
                if let url = URL(string: browserURL) {
                    handleEvent(.taskUpdated(state: .running, statusText: "Opening \(url.host ?? browserURL)...", stepIndex: stepIndex))
                    openURL(url)
                    previousActionRequiresVerification = true
                    previousActionWasToolCall = false
                    previousActionScreenSignaturesByDisplayID = signaturesByDisplayID
                }
            }

            if configuration.shouldUseMainVoiceAndSpeech && !trimmedSpoken.isEmpty {
                do {
                    try await speakStatusLine(trimmedSpoken)
                    handleEvent(.voiceShouldRespond)
                } catch {
                    GererBuddyAnalytics.trackTTSError(error: error.localizedDescription)
                    print("⚠️ TTS error in agent loop: \(error)")
                }
            }

            let historyUserText = stepIndex == 1 ? initialTranscript : "(continue task)"
            loopHistory.append((userPlaceholder: historyUserText, assistantResponse: trimmedSpoken))

            if lastDirective == .continue && parsed.shellCommand == nil && parsed.mouseAction == nil && parsed.browserURLs.isEmpty {
                if previousActionRequiresVerification && previousActionChangedAnyVisibleScreen == false {
                    finalTaskState = .failed
                    finalStatusText = trimmedSpoken.isEmpty ? "Could not verify the tool result." : trimmedSpoken
                    lastDirective = .abort
                    break
                }
                lastDirective = .done
                break
            }

            if let _ = parsed.mouseAction, let _ = parsed.mouseCoordinate {
                let target: CompanionScreenCapture? = {
                    if let screenNumber = parsed.mouseScreenNumber, screenNumber >= 1 && screenNumber <= screenCaptures.count {
                        return screenCaptures[screenNumber - 1]
                    }
                    return screenCaptures.first(where: { $0.isCursorScreen })
                }()
                if let target {
                    previousTargetScreenID = target.displayID
                    previousScreenSignature = signaturesByDisplayID[target.displayID]
                }
            } else {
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

            if lastDirective == .continue {
                let waitNanos: UInt64
                if let waitOverrideMillis = parsed.waitOverrideMillis {
                    waitNanos = UInt64(max(0, min(waitOverrideMillis, 5_000))) * 1_000_000
                } else {
                    waitNanos = configuration.settleDelayNanos
                }
                try? await Task.sleep(nanoseconds: waitNanos)
            }
        }

        if stepIndex >= configuration.maxStepCount && lastDirective == .continue {
            if configuration.shouldUseMainVoiceAndSpeech {
                try? await speakStatusLine("stopping after \(configuration.maxStepCount) steps. ask again if you want me to keep going.")
            }
            finalTaskState = .failed
            finalStatusText = "Stopped after \(configuration.maxStepCount) steps."
        } else if lastDirective == .abort {
            finalTaskState = .failed
            finalStatusText = currentStatusText.isEmpty ? "Task stopped." : currentStatusText
        } else {
            finalTaskState = .completed
            finalStatusText = currentStatusText.isEmpty ? "Task completed." : currentStatusText
        }

        return AgentRuntimeResult(
            taskState: finalTaskState,
            statusText: finalStatusText,
            firstIterationImageData: firstIterationImageData
        )
    }

    private static func parseAgentTurn(from responseText: String) -> ParsedTurn {
        var working = responseText
        var planText: String?
        if let planRegex = try? NSRegularExpression(pattern: #"\[PLAN:\s*(.+?)\]"#, options: [.dotMatchesLineSeparators]),
           let match = planRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            if let bodyRange = Range(match.range(at: 1), in: working) {
                planText = String(working[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let fullRange = Range(match.range, in: working) {
                working.replaceSubrange(fullRange, with: "")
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

        var directive: Directive = .done
        if let abortRegex = try? NSRegularExpression(pattern: #"\[ABORT(?::([^\]]+))?\]"#, options: []),
           let match = abortRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)) {
            directive = .abort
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

        let parsedTags = CompanionManager.parseResponseTags(from: working)
        let shellCommand = CompanionManager.extractShellCommand(from: working)

        return ParsedTurn(
            spokenText: CompanionManager.stripShellTag(from: parsedTags.spokenText),
            mouseAction: parsedTags.mouseAction,
            mouseCoordinate: parsedTags.mouseCoordinate,
            mouseScreenNumber: parsedTags.mouseScreenNumber,
            browserURLs: parsedTags.browserURLs,
            shellCommand: shellCommand,
            directive: directive,
            waitOverrideMillis: waitOverride,
            plan: planText
        )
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

    private static func anyScreenshotChanged(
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

    private static func convertScreenshotToCGGlobal(point: CGPoint, targetScreenCapture: CompanionScreenCapture) -> CGPoint {
        let screenshotWidth = CGFloat(targetScreenCapture.screenshotWidth)
        let screenshotHeight = CGFloat(targetScreenCapture.screenshotHeight)
        let cgDisplayFrame = targetScreenCapture.cgDisplayFrame

        let clampedX = max(0, min(point.x, screenshotWidth))
        let clampedY = max(0, min(point.y, screenshotHeight))
        let displayLocalX = clampedX * (cgDisplayFrame.width / screenshotWidth)
        let displayLocalY = clampedY * (cgDisplayFrame.height / screenshotHeight)

        return CGPoint(
            x: displayLocalX + cgDisplayFrame.origin.x,
            y: displayLocalY + cgDisplayFrame.origin.y
        )
    }

    private static func displayTextForStreamingResponse(_ responseText: String) -> String {
        var filteredText = CompanionManager.stripReasoningTags(from: responseText)
        for marker in CompanionManager.streamingDirectiveMarkersForAgentRuntime {
            if let markerRange = filteredText.range(of: marker) {
                filteredText = String(filteredText[..<markerRange.lowerBound])
            }
        }
        return filteredText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripReasoningTags(from text: String) -> String {
        CompanionManager.stripReasoningTags(from: text)
    }

    private static func extractTextFunctionCalls(from responseText: String) -> [[String: Any]] {
        CompanionManager.extractTextFunctionCalls(from: responseText)
    }

    private static func stripTextFunctionCallMarkup(from responseText: String) -> String {
        CompanionManager.stripTextFunctionCallMarkup(from: responseText)
    }
}
