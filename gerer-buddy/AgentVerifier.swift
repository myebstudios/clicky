//
//  AgentVerifier.swift
//  gerer-buddy
//
//  First-pass verification for Agent Mode actions.
//

import CoreGraphics
import Foundation

struct AgentVerificationResult: Equatable {
    let passed: Bool
    let summary: String

    static func passed(_ summary: String) -> AgentVerificationResult {
        AgentVerificationResult(passed: true, summary: summary)
    }

    static func failed(_ summary: String) -> AgentVerificationResult {
        AgentVerificationResult(passed: false, summary: summary)
    }
}

struct AgentActionExecutionResult {
    let action: AgentAction
    let policyDecision: AgentToolPolicyDecision
    let shellResult: ComputerUseResult?
    let mcpResultText: String?
    let mcpErrorText: String?
    let openedBrowserURL: URL?
}

struct AgentVerifier {
    static func requiresVerification(for action: AgentAction, policyDecision: AgentToolPolicyDecision) -> Bool {
        switch action {
        case .done, .abort, .wait:
            return false
        case .browser:
            return true
        case .shell:
            return policyDecision != .readOnly
        case .mcpTool:
            return policyDecision == .mutating
        }
    }

    static func verify(
        executionResult: AgentActionExecutionResult,
        previousSignaturesByDisplayID: [CGDirectDisplayID: AgentRuntime.ScreenshotSignature]?,
        currentSignaturesByDisplayID: [CGDirectDisplayID: AgentRuntime.ScreenshotSignature]
    ) -> AgentVerificationResult {
        switch executionResult.action {
        case .shell:
            if let shellResult = executionResult.shellResult {
                switch shellResult.outcome {
                case .ran(let exitStatus):
                    if exitStatus == 0 {
                        return .passed(shellResult.output.isEmpty ? shellResult.summary : "Shell returned output.")
                    }
                    return .failed(shellResult.summary)
                case .blocked(let reason):
                    return .failed("Shell blocked: \(reason)")
                case .cancelled:
                    return .failed("Shell command was cancelled.")
                case .timedOut:
                    return .failed("Shell command timed out.")
                case .launchFailed(let message):
                    return .failed(message)
                }
            }
            return .failed("Shell command did not return a result.")

        case .mcpTool:
            if let errorText = executionResult.mcpErrorText, !errorText.isEmpty {
                return .failed(errorText)
            }
            if let resultText = executionResult.mcpResultText {
                return .passed(resultText.isEmpty ? "MCP tool completed." : "MCP tool returned a result.")
            }
            return .failed("MCP tool did not return a result.")

        case .browser:
            if executionResult.openedBrowserURL != nil {
                return .passed("Browser URL opened.")
            }
            return .failed("Browser URL did not open.")

        case .wait:
            if let previousSignaturesByDisplayID,
               AgentRuntime.anyScreenshotChanged(
                previousSignaturesByDisplayID: previousSignaturesByDisplayID,
                currentSignaturesByDisplayID: currentSignaturesByDisplayID
               ) {
                return .passed("Screen changed after waiting.")
            }
            return .failed("No visible screen change after waiting.")

        case .done:
            return .passed("Task marked done.")

        case .abort(let reason):
            return .failed(reason.isEmpty ? "Task aborted." : reason)
        }
    }
}
