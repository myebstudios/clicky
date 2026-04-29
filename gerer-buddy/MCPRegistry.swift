//
//  MCPRegistry.swift
//  gerer-buddy
//
//  Discovery and activation state for Model Context Protocol servers
//  configured on the user's machine. Reads Claude Desktop's standard
//  config file at ~/Library/Application Support/Claude/claude_desktop_config.json
//  to surface which MCP servers exist, then lets the user toggle which
//  ones the buddy is allowed to reference.
//
//  Phase 1 (this file): discovery + activation toggles. The buddy is
//  told which servers are active via the system prompt so it can mention
//  them, but does not actually invoke MCP tools yet.
//
//  Phase 2 (planned): a real MCPClient that spawns each activated server
//  as a stdio subprocess, exchanges JSON-RPC, translates MCP tool
//  schemas into xAI tool-calling format, and routes calls inside the
//  agent loop.
//

import Combine
import Foundation

/// One MCP server discovered on the user's machine.
struct MCPServerEntry: Identifiable, Equatable, Codable {
    /// Stable identifier (the key from the config file's `mcpServers` dict).
    let id: String
    /// Human-readable name shown in the panel. Same as `id` unless we know
    /// a friendlier label for a well-known server.
    let displayName: String
    /// The shell command that launches the server (e.g. `npx`, `node`).
    let command: String
    /// Arguments to that command. Useful for the panel to show users which
    /// package or script is actually being run.
    let arguments: [String]
    /// Environment variables passed to stdio subprocesses. Used by bridge
    /// servers like Affinity's Claude Desktop extension, which needs SSE_URL
    /// to point at the locally running app endpoint.
    let environmentVariables: [String: String]?
    /// Where this entry came from — Claude Desktop config, a built-in
    /// suggestion, etc. Drives the small subtitle in the panel.
    let source: Source
    /// Transport layer: stdio (subprocess) or sse (HTTP).
    let transport: Transport
    /// URL for SSE transport (e.g. http://localhost:9876/sse).
    let url: String?

    enum Source: String, Equatable, Codable {
        case claudeDesktop = "Claude Desktop"
        case claudeExtension = "Claude Extension"
        case custom = "Custom"
        case builtIn = "Built-in"
    }

    enum Transport: String, Equatable, Codable {
        case stdio = "stdio"
        case sse = "sse"
    }
}

/// Owns the list of discovered MCP servers and which ones the user has
/// activated. Activation state is persisted to UserDefaults under a
/// stable key per server id.
@MainActor
final class MCPRegistry: ObservableObject {

    @Published private(set) var servers: [MCPServerEntry] = []
    @Published private(set) var customServers: [MCPServerEntry] = []

    /// Set of server ids the user has switched on. Persisted.
    @Published private(set) var activatedServerIds: Set<String> = []

    private static let activationDefaultsKey = "mcpRegistryActivatedServerIds"
    private static let customServersDefaultsKey = "mcpRegistryCustomServers"

    init() {
        loadCustomServersFromDefaults()
        loadActivationStateFromDefaults()
        migrateLegacyBlenderEntries()
        migrateLegacyAffinityEntries()
    }

    /// One-time cleanup: earlier versions of Quick Connect added Blender as
    /// an SSE server pointing at http://localhost:9876/sse. That URL never
    /// worked because Blender's MCP server is stdio (port 9876 is a private
    /// socket between the stdio process and the Blender addon). Replace
    /// any such entries with the correct stdio configuration so existing
    /// users don't have to manually delete and re-add.
    private func migrateLegacyBlenderEntries() {
        var changed = false
        customServers = customServers.map { entry -> MCPServerEntry in
            let isBlender = Self.isBlenderServer(entry)

            // 1. Migrate SSE to stdio (legacy bug)
            let isLegacySSE = isBlender && entry.transport == .sse && (entry.url?.contains(":9876") == true)

            // 2. Migrate npx to uvx (user preference/performance)
            // We only do this for custom entries that we manage.
            let isLegacyNpx = isBlender && entry.transport == .stdio && entry.command == "npx"

            guard isLegacySSE || isLegacyNpx else { return entry }

            changed = true
            print("🧩 MCPRegistry: migrating Blender entry \(entry.id) (\(entry.command)) → uvx")
            return MCPServerEntry(
                id: entry.id,
                displayName: "Blender",
                command: "uvx",
                arguments: ["blender-mcp"],
                environmentVariables: entry.environmentVariables,
                source: entry.source,
                transport: .stdio,
                url: nil
            )
        }
        if changed { persistCustomServers() }
    }

    private func migrateLegacyAffinityEntries() {
        var changed = false
        customServers = customServers.map { entry -> MCPServerEntry in
            guard Self.isAffinityServer(entry), entry.displayName == "Affinity" else {
                return entry
            }

            changed = true
            return MCPServerEntry(
                id: entry.id,
                displayName: "Affinity by Canva",
                command: entry.command,
                arguments: entry.arguments,
                environmentVariables: entry.environmentVariables,
                source: entry.source,
                transport: entry.transport,
                url: entry.url
            )
        }
        if changed { persistCustomServers() }
    }

    /// Re-scan the user's machine for configured MCP servers. Cheap to call —
    /// just reads one JSON file. Safe to call from `start()` and any time
    /// the panel becomes visible.
    func discoverServers() {
        var discovered: [MCPServerEntry] = []

        // Include user-defined custom servers first
        discovered.append(contentsOf: customServers)

        if let configEntries = readClaudeDesktopConfig() {
            discovered.append(contentsOf: configEntries)
        }
        if !customServers.contains(where: { Self.isAffinityServer($0) }),
           let affinityExtensionEntry = readAffinityClaudeExtensionConfig() {
            discovered.append(affinityExtensionEntry)
        }

        // Deduplicate by id, preferring custom ones then Claude Desktop
        var seen = Set<String>()
        servers = discovered.filter { entry in
            if seen.contains(entry.id) { return false }
            seen.insert(entry.id)
            return true
        }

        // Drop activation state for servers that no longer exist
        let knownIds = Set(servers.map { $0.id })
        let stale = activatedServerIds.subtracting(knownIds)
        if !stale.isEmpty {
            activatedServerIds.subtract(stale)
            persistActivationState()
        }

        print("🧩 MCPRegistry: discovered \(servers.count) servers (\(activatedServerIds.count) active, \(customServers.count) custom)")
    }

    /// Add a new custom server entry. Returns its generated id.
    @discardableResult
    func addCustomServer(
        name: String,
        transport: MCPServerEntry.Transport,
        url: String? = nil,
        command: String? = nil,
        args: [String] = [],
        environmentVariables: [String: String]? = nil
    ) -> String {
        // Use a stable ID for well-known servers like Blender so Quick Connect
        // doesn't create duplicates.
        let stableId: String? = {
            let lower = name.lowercased()
            if lower == "blender" { return "custom-blender-canonical" }
            if lower == "affinity" { return "custom-affinity-canonical" }
            if lower == "affinity by canva" { return "custom-affinity-canonical" }
            return nil
        }()

        let id = stableId ?? "custom-\(name.lowercased().replacingOccurrences(of: " ", with: "-"))-\(Int(Date().timeIntervalSince1970))"

        // If it's a stable ID and already exists, update it rather than appending.
        if let stableId = stableId, let index = customServers.firstIndex(where: { $0.id == stableId }) {
            customServers[index] = MCPServerEntry(
                id: stableId,
                displayName: name,
                command: command ?? "",
                arguments: args,
                environmentVariables: environmentVariables,
                source: .custom,
                transport: transport,
                url: url
            )
            persistCustomServers()
            discoverServers()
            return stableId
        }

        let newEntry = MCPServerEntry(
            id: id,
            displayName: name,
            command: command ?? "",
            arguments: args,
            environmentVariables: environmentVariables,
            source: .custom,
            transport: transport,
            url: url
        )
        customServers.append(newEntry)
        persistCustomServers()
        discoverServers()
        return id
    }

    /// Convenience used by Quick Connect buttons — adds a custom server
    /// AND immediately activates it so the manager spins up an MCPClient
    /// in one action. Without the auto-activate the user would otherwise
    /// have to click the toggle right after pressing "Connect Blender".
    func addCustomServerAndActivate(
        name: String,
        transport: MCPServerEntry.Transport,
        url: String? = nil,
        command: String? = nil,
        args: [String] = [],
        environmentVariables: [String: String]? = nil
    ) {
        let id = addCustomServer(
            name: name,
            transport: transport,
            url: url,
            command: command,
            args: args,
            environmentVariables: environmentVariables
        )
        setActivated(true, for: id)
    }

    /// Remove a custom server by id.
    func removeCustomServer(id: String) {
        customServers.removeAll { $0.id == id }
        persistCustomServers()
        discoverServers()
    }

    /// Whether the given server is currently activated.
    func isActivated(_ serverID: String) -> Bool {
        activatedServerIds.contains(serverID)
    }

    /// Toggle activation for a specific server. Persists immediately.
    func setActivated(_ activated: Bool, for serverID: String) {
        if activated {
            activatedServerIds.insert(serverID)
        } else {
            activatedServerIds.remove(serverID)
        }
        persistActivationState()
    }

    /// Convenience: the names of all active servers, ordered the same as
    /// `servers`. Used by the system-prompt builder to tell the model what
    /// the user has switched on.
    var activeServerDisplayNames: [String] {
        servers.compactMap { activatedServerIds.contains($0.id) ? $0.displayName : nil }
    }

    // MARK: - Persistence

    private func loadActivationStateFromDefaults() {
        if let stored = UserDefaults.standard.array(forKey: Self.activationDefaultsKey) as? [String] {
            activatedServerIds = Set(stored)
        }
    }

    private func persistActivationState() {
        UserDefaults.standard.set(Array(activatedServerIds), forKey: Self.activationDefaultsKey)
    }

    private func loadCustomServersFromDefaults() {
        if let data = UserDefaults.standard.data(forKey: Self.customServersDefaultsKey),
           let decoded = try? JSONDecoder().decode([MCPServerEntry].self, from: data) {
            customServers = decoded
        }
    }

    private func persistCustomServers() {
        if let encoded = try? JSONEncoder().encode(customServers) {
            UserDefaults.standard.set(encoded, forKey: Self.customServersDefaultsKey)
        }
    }

    // MARK: - Claude Desktop Config Reader

    /// Parses `~/Library/Application Support/Claude/claude_desktop_config.json`
    /// for its `mcpServers` dict, which is the de-facto standard location
    /// for MCP server config on macOS. Returns nil if the file is missing
    /// or malformed — that's an expected case (user might not have Claude
    /// Desktop installed) and not an error.
    private func readClaudeDesktopConfig() -> [MCPServerEntry]? {
        let fileManager = FileManager.default
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let configURL = appSupport
            .appendingPathComponent("Claude")
            .appendingPathComponent("claude_desktop_config.json")

        guard fileManager.fileExists(atPath: configURL.path),
              let data = try? Data(contentsOf: configURL) else {
            return nil
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mcpServers = json["mcpServers"] as? [String: Any] else {
            print("🧩 MCPRegistry: claude_desktop_config.json found but no mcpServers key")
            return []
        }

        var entries: [MCPServerEntry] = []
        for (key, value) in mcpServers {
            guard let serverDict = value as? [String: Any] else { continue }
            let command = (serverDict["command"] as? String) ?? "(unknown)"
            let arguments = (serverDict["args"] as? [String]) ?? []
            let environmentVariables = serverDict["env"] as? [String: String]
            entries.append(MCPServerEntry(
                id: key,
                displayName: friendlyDisplayName(forServerID: key),
                command: command,
                arguments: arguments,
                environmentVariables: environmentVariables,
                source: .claudeDesktop,
                transport: .stdio,
                url: nil
            ))
        }
        return entries.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Claude Desktop extensions do not always get mirrored into
    /// `claude_desktop_config.json`. The Affinity by Canva extension ships a
    /// standard MCP manifest, so read it directly and expose the same stdio
    /// bridge Claude would launch.
    private func readAffinityClaudeExtensionConfig() -> MCPServerEntry? {
        let fileManager = FileManager.default
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }

        let extensionID = "ant.dir.gh.canva.affinity"
        let extensionDirectoryURL = appSupport
            .appendingPathComponent("Claude")
            .appendingPathComponent("Claude Extensions")
            .appendingPathComponent(extensionID)
        let settingsURL = appSupport
            .appendingPathComponent("Claude")
            .appendingPathComponent("Claude Extensions Settings")
            .appendingPathComponent("\(extensionID).json")
        let manifestURL = extensionDirectoryURL.appendingPathComponent("manifest.json")

        guard fileManager.fileExists(atPath: manifestURL.path) else {
            return nil
        }
        if isClaudeExtensionDisabled(settingsURL: settingsURL) {
            return nil
        }

        let fallbackServerPath = extensionDirectoryURL
            .appendingPathComponent("server")
            .appendingPathComponent("index.js")
            .path
        var command = "node"
        var arguments = [fallbackServerPath]
        var environmentVariables = ["SSE_URL": "http://localhost:6767/sse"]

        if let manifestData = try? Data(contentsOf: manifestURL),
           let manifestJSON = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
           let server = manifestJSON["server"] as? [String: Any],
           let mcpConfig = server["mcp_config"] as? [String: Any] {
            if let manifestCommand = mcpConfig["command"] as? String, !manifestCommand.isEmpty {
                command = manifestCommand
            }
            if let manifestArguments = mcpConfig["args"] as? [String], !manifestArguments.isEmpty {
                arguments = manifestArguments.map {
                    $0.replacingOccurrences(of: "${__dirname}", with: extensionDirectoryURL.path)
                }
            }
            if let manifestEnvironmentVariables = mcpConfig["env"] as? [String: String] {
                environmentVariables = manifestEnvironmentVariables.mapValues {
                    $0.replacingOccurrences(of: "${__dirname}", with: extensionDirectoryURL.path)
                }
            }
        }

        guard !arguments.isEmpty, fileManager.fileExists(atPath: arguments[0]) else {
            return nil
        }

        return MCPServerEntry(
            id: extensionID,
            displayName: "Affinity by Canva",
            command: command,
            arguments: arguments,
            environmentVariables: environmentVariables,
            source: .claudeExtension,
            transport: .stdio,
            url: nil
        )
    }

    private func isClaudeExtensionDisabled(settingsURL: URL) -> Bool {
        guard let settingsData = try? Data(contentsOf: settingsURL),
              let settingsJSON = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
              let isEnabled = settingsJSON["isEnabled"] as? Bool else {
            return false
        }
        return !isEnabled
    }

    /// Returns true if this server appears to be a Blender integration,
    /// checking both its display name and its launch command/args.
    static func isBlenderServer(_ server: MCPServerEntry) -> Bool {
        let name = server.displayName.lowercased()
        if name == "blender" || name == "blender mcp" || name == "blender-mcp" { return true }
        if server.command.contains("blender-mcp") { return true }
        if server.arguments.contains(where: { $0.contains("blender-mcp") }) { return true }
        return false
    }

    /// Returns true if this server appears to be the Affinity by Canva MCP bridge.
    static func isAffinityServer(_ server: MCPServerEntry) -> Bool {
        let name = server.displayName.lowercased()
        if name == "affinity" || name == "affinity mcp" || name == "affinity by canva" { return true }
        if server.command.lowercased().contains("affinity") { return true }
        if server.arguments.contains(where: { $0.lowercased().contains("canva.affinity") || $0.lowercased().contains("affinity") }) {
            return true
        }
        if server.environmentVariables?.values.contains(where: { $0.contains(":6767/sse") }) == true {
            return true
        }
        return false
    }

    private func friendlyDisplayName(forServerID id: String) -> String {
        let known: [String: String] = [
            "blender": "Blender",
            "blender-mcp": "Blender",
            "blender-mcp-vxai": "Blender",
            "affinity": "Affinity by Canva",
            "affinity-mcp": "Affinity by Canva",
            "ant.dir.gh.canva.affinity": "Affinity by Canva",
            "filesystem": "Filesystem",
            "git": "Git",
            "github": "GitHub",
            "gitlab": "GitLab",
            "slack": "Slack",
            "linear": "Linear",
            "notion": "Notion",
            "memory": "Memory",
            "postgres": "Postgres",
            "sqlite": "SQLite",
            "google-drive": "Google Drive",
            "puppeteer": "Puppeteer",
            "brave-search": "Brave Search",
            "everart": "EverArt",
            "fetch": "Fetch",
            "sequential-thinking": "Sequential Thinking",
            "time": "Time"
        ]
        if let mapped = known[id.lowercased()] { return mapped }
        return id.replacingOccurrences(of: "-", with: " ").capitalized
    }
}
