//
//  AgentToolPolicy.swift
//  gerer-buddy
//
//  Fast-personal tool policy. The executor still enforces shell safety;
//  this layer classifies actions for timeline visibility and verification.
//

import Foundation

enum AgentToolPolicyDecision: Equatable {
    case readOnly
    case requiresCountdown
    case blocked(reason: String)
    case mutating
}

@MainActor
struct AgentToolPolicy {
    private let computerUseExecutor: ComputerUseExecutor

    init(computerUseExecutor: ComputerUseExecutor) {
        self.computerUseExecutor = computerUseExecutor
    }

    func decision(for action: AgentAction) -> AgentToolPolicyDecision {
        switch action {
        case .shell(let command):
            switch computerUseExecutor.classify(command) {
            case .readOnly:
                return .readOnly
            case .requiresCountdown:
                return .requiresCountdown
            case .blocked(let reason):
                return .blocked(reason: reason)
            }
        case .mcpTool(let name, _):
            return Self.isMCPToolMutating(name: name) ? .mutating : .readOnly
        case .browser:
            return .mutating
        case .wait, .done, .abort:
            return .readOnly
        }
    }

    static func isMCPToolMutating(name: String) -> Bool {
        let lowerName = name.lowercased()
        let mutatingFragments = [
            "execute",
            "render",
            "create",
            "update",
            "delete",
            "send",
            "write",
            "apply"
        ]
        return mutatingFragments.contains { lowerName.contains($0) }
    }
}
