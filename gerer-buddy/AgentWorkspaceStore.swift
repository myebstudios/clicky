//
//  AgentWorkspaceStore.swift
//  gerer-buddy
//
//  Lightweight local workspace context for Agent Mode. Files live in
//  Application Support so user memory does not ship in the app bundle.
//

import Foundation

struct AgentWorkspaceStore {
    private static let maxContextCharacters = 6_000
    private static let fileNames = ["AGENTS.md", "USER.md", "TOOLS.md", "MEMORY.md"]

    private let workspaceDirectory: URL

    init(baseDirectory: URL? = nil) {
        let fileManager = FileManager.default
        let supportDirectory = baseDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("GererBuddy")
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("GererBuddy")
        self.workspaceDirectory = supportDirectory.appendingPathComponent("AgentWorkspace")
        try? fileManager.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        createMissingWorkspaceFiles()
    }

    func contextForPrompt() -> String {
        let sections = Self.fileNames.compactMap { fileName -> String? in
            let fileURL = workspaceDirectory.appendingPathComponent(fileName)
            guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return nil
            }
            let trimmedContents = contents.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedContents.isEmpty else { return nil }
            return "### \(fileName)\n\(trimmedContents)"
        }

        guard !sections.isEmpty else { return "" }
        let combinedContext = "agent workspace context:\n\n" + sections.joined(separator: "\n\n")
        if combinedContext.count <= Self.maxContextCharacters {
            return combinedContext
        }
        let endIndex = combinedContext.index(combinedContext.startIndex, offsetBy: Self.maxContextCharacters)
        return String(combinedContext[..<endIndex]) + "\n\n[workspace context truncated]"
    }

    private func createMissingWorkspaceFiles() {
        for fileName in Self.fileNames {
            let fileURL = workspaceDirectory.appendingPathComponent(fileName)
            guard !FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            try? "".write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }
}
