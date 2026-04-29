//
//  AgentTurn.swift
//  gerer-buddy
//
//  Structured Agent Mode turn format. Normal chat can still use legacy
//  response tags, but Agent Mode uses this JSON-only contract.
//

import Foundation

enum AgentDirective: String, Codable, Equatable {
    case `continue`
    case done
    case abort
}

enum AgentAction: Equatable {
    case shell(command: String)
    case browser(url: String)
    case mcpTool(name: String, arguments: [String: AnyCodable])
    case wait(milliseconds: Int)
    case done
    case abort(reason: String)

    var displayName: String {
        switch self {
        case .shell:
            return "Shell"
        case .browser:
            return "Browser"
        case .mcpTool(let name, _):
            return name
        case .wait:
            return "Wait"
        case .done:
            return "Done"
        case .abort:
            return "Abort"
        }
    }
}

extension AgentAction: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case command
        case url
        case name
        case arguments
        case milliseconds
        case reason
    }

    private enum ActionType: String, Codable {
        case shell
        case browser
        case mcpTool
        case wait
        case done
        case abort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(ActionType.self, forKey: .type)
        switch type {
        case .shell:
            self = .shell(command: try container.decode(String.self, forKey: .command))
        case .browser:
            self = .browser(url: try container.decode(String.self, forKey: .url))
        case .mcpTool:
            self = .mcpTool(
                name: try container.decode(String.self, forKey: .name),
                arguments: (try? container.decode([String: AnyCodable].self, forKey: .arguments)) ?? [:]
            )
        case .wait:
            self = .wait(milliseconds: try container.decode(Int.self, forKey: .milliseconds))
        case .done:
            self = .done
        case .abort:
            self = .abort(reason: (try? container.decode(String.self, forKey: .reason)) ?? "")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .shell(let command):
            try container.encode(ActionType.shell, forKey: .type)
            try container.encode(command, forKey: .command)
        case .browser(let url):
            try container.encode(ActionType.browser, forKey: .type)
            try container.encode(url, forKey: .url)
        case .mcpTool(let name, let arguments):
            try container.encode(ActionType.mcpTool, forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(arguments, forKey: .arguments)
        case .wait(let milliseconds):
            try container.encode(ActionType.wait, forKey: .type)
            try container.encode(milliseconds, forKey: .milliseconds)
        case .done:
            try container.encode(ActionType.done, forKey: .type)
        case .abort(let reason):
            try container.encode(ActionType.abort, forKey: .type)
            try container.encode(reason, forKey: .reason)
        }
    }
}

struct AgentTurn: Codable, Equatable {
    let spokenText: String
    let plan: String?
    let action: AgentAction?
    let directive: AgentDirective
    let expectedOutcome: String?

    static func parse(from responseText: String) throws -> AgentTurn {
        let strippedResponseText = CompanionManager.stripReasoningTags(from: responseText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonText = extractJSONObject(from: strippedResponseText)
        guard let data = jsonText.data(using: .utf8) else {
            throw AgentTurnParseError.invalidUTF8
        }
        return try JSONDecoder().decode(AgentTurn.self, from: data)
    }

    private static func extractJSONObject(from text: String) -> String {
        guard let firstBrace = text.firstIndex(of: "{"),
              let lastBrace = text.lastIndex(of: "}"),
              firstBrace <= lastBrace else {
            return text
        }
        return String(text[firstBrace...lastBrace])
    }
}

enum AgentTurnParseError: Error, LocalizedError {
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return "Agent turn was not valid UTF-8."
        }
    }
}
