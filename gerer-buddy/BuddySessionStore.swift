//
//  BuddySessionStore.swift
//  gerer-buddy
//
//  Persistent log of chat sessions. Each session is a contiguous run of
//  push-to-talk exchanges; sessions are separated by an app launch or
//  by a long idle gap (>30 min between turns). Persisted as JSON to
//  ~/Library/Application Support/GererBuddy/sessions.json so the user
//  can browse the history across launches.
//
//  This replaces the prior in-memory `conversationHistory` array on
//  CompanionManager. The current session's turns still drive the API
//  replay (capped at the most recent 10 to keep token use bounded);
//  older turns stay on disk for the user to read, but are NOT sent
//  back to the model on each request.
//

import Foundation
import Combine

/// One user/assistant exchange inside a session. May carry a reference
/// to the screenshot that was sent with the request — stored as a path
/// relative to the store's base directory so the JSON index stays lean
/// and we don't blow up file size by inlining JPEG bytes.
struct BuddySessionTurn: Codable, Identifiable, Equatable {
    let id: String
    let timestamp: Date
    let userTranscript: String
    let assistantResponse: String
    /// Path *relative to the store's `imagesBaseDir`* of the JPEG that
    /// was sent with this turn, if any. nil for turns where no image
    /// was captured (e.g. text-only fallbacks).
    var imageRelativePath: String?

    init(userTranscript: String,
         assistantResponse: String,
         timestamp: Date = Date(),
         imageRelativePath: String? = nil) {
        // Use a UUID so the SwiftUI list doesn't collapse identical
        // consecutive entries.
        self.id = UUID().uuidString
        self.timestamp = timestamp
        self.userTranscript = userTranscript
        self.assistantResponse = assistantResponse
        self.imageRelativePath = imageRelativePath
    }
}

/// One contiguous chat session.
struct BuddySession: Codable, Identifiable, Equatable {
    let id: String
    let startedAt: Date
    var lastTurnAt: Date
    /// Auto-generated label, normally the first user transcript trimmed
    /// to ~40 chars. Kept on the session so list rendering doesn't have
    /// to re-derive it on every redraw.
    var title: String
    var turns: [BuddySessionTurn]

    init(startedAt: Date = Date()) {
        self.id = UUID().uuidString
        self.startedAt = startedAt
        self.lastTurnAt = startedAt
        self.title = "New chat"
        self.turns = []
    }
}

@MainActor
final class BuddySessionStore: ObservableObject {

    /// All sessions, most-recent first. Loaded from disk at init time.
    @Published private(set) var sessions: [BuddySession] = []

    /// The session currently being appended to. Created lazily on the
    /// first turn; rolled over on a long idle gap.
    @Published private(set) var currentSessionId: String?

    /// How long an idle gap (in seconds) triggers rolling over to a
    /// new session even within a single app launch. 30 minutes is
    /// long enough to avoid splitting up natural follow-ups but short
    /// enough that returning to the assistant after lunch starts fresh.
    private static let idleGapSeconds: TimeInterval = 30 * 60

    /// Cap on how many recent turns of the *current* session are sent
    /// back to the model on each API call. Older turns persist on disk
    /// but don't pay token cost.
    static let maxReplayedTurns: Int = 10
    private static let compactedHistoryTurnCount: Int = 6

    private let storeURL: URL
    /// Root directory for per-turn JPEGs. Each session gets its own
    /// subdir keyed by session id; turn images are named by turn id.
    private let imagesBaseDir: URL
    private let ioQueue = DispatchQueue(label: "BuddySessionStore.io")

    init() {
        // ~/Library/Application Support/GererBuddy/sessions.json
        let fileManager = FileManager.default
        let baseDir: URL = {
            if let url = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                return url.appendingPathComponent("GererBuddy")
            }
            return fileManager.homeDirectoryForCurrentUser
        }()
        try? fileManager.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.storeURL = baseDir.appendingPathComponent("sessions.json")
        self.imagesBaseDir = baseDir.appendingPathComponent("session-images")
        try? fileManager.createDirectory(at: self.imagesBaseDir, withIntermediateDirectories: true)
        loadFromDisk()
    }

    /// Resolve the on-disk URL of a turn's image, if any. Returns nil
    /// when the turn has no image OR the file has been deleted.
    func imageURL(for turn: BuddySessionTurn) -> URL? {
        guard let rel = turn.imageRelativePath, !rel.isEmpty else { return nil }
        let url = imagesBaseDir.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Public API used by CompanionManager

    /// Append a (user, assistant) exchange to the right session. Creates
    /// a new session if none is active, or if the last turn is older
    /// than the idle-gap threshold. Pass `imageData` (a JPEG) to attach
    /// the screenshot the model saw for this turn — it's written to
    /// disk under session-images/<session-id>/<turn-id>.jpg.
    func appendTurn(userTranscript: String,
                    assistantResponse: String,
                    imageData: Data? = nil) {
        let now = Date()

        // Decide whether to roll over to a new session.
        var sessionIndex: Int? = sessions.firstIndex(where: { $0.id == currentSessionId })
        if let idx = sessionIndex {
            let elapsed = now.timeIntervalSince(sessions[idx].lastTurnAt)
            if elapsed > Self.idleGapSeconds {
                sessionIndex = nil
            }
        }

        if sessionIndex == nil {
            var fresh = BuddySession(startedAt: now)
            fresh.title = Self.deriveTitle(from: userTranscript)
            sessions.insert(fresh, at: 0)
            currentSessionId = fresh.id
            sessionIndex = 0
        }

        guard let idx = sessionIndex else { return }
        var session = sessions[idx]

        // If this is the first turn of a session created with a placeholder
        // title (because we forced an empty session ahead of time), update
        // the title now that we have a real transcript.
        if session.turns.isEmpty || session.title == "New chat" {
            session.title = Self.deriveTitle(from: userTranscript)
        }

        // If an image was provided, write it to disk first so the
        // turn record can store a reliable relative path to it. We
        // construct the turn after so its UUID becomes the filename.
        var turn = BuddySessionTurn(
            userTranscript: userTranscript,
            assistantResponse: assistantResponse,
            timestamp: now
        )
        if let imageData = imageData, !imageData.isEmpty {
            let sessionDir = imagesBaseDir.appendingPathComponent(session.id)
            try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            let fileURL = sessionDir.appendingPathComponent("\(turn.id).jpg")
            do {
                try imageData.write(to: fileURL, options: [.atomic])
                turn.imageRelativePath = "\(session.id)/\(turn.id).jpg"
            } catch {
                print("⚠️ session image write failed: \(error.localizedDescription)")
            }
        }
        session.turns.append(turn)
        session.lastTurnAt = now
        sessions[idx] = session

        // Move this session to the top of the list so the most-recent
        // session is always row 0 in the panel.
        if idx != 0 {
            let pulled = sessions.remove(at: idx)
            sessions.insert(pulled, at: 0)
        }

        persistAsync()
    }

    /// The most recent N turns of the current session, in chronological
    /// order, in the (user, assistant) tuple shape the API client expects.
    /// Used by CompanionManager to build the conversation-history payload.
    func recentTurnsForAPI() -> [(userTranscript: String, assistantResponse: String)] {
        guard let id = currentSessionId,
              let session = sessions.first(where: { $0.id == id }) else {
            return []
        }
        let turns = session.turns
        guard turns.count > Self.maxReplayedTurns else {
            return turns.map { ($0.userTranscript, $0.assistantResponse) }
        }

        let recentTurns = Array(turns.suffix(Self.compactedHistoryTurnCount))
        let olderTurns = turns.dropLast(Self.compactedHistoryTurnCount)
        let compactedSummary = Self.compactedSummary(from: Array(olderTurns))
        return [(userTranscript: "Earlier conversation summary", assistantResponse: compactedSummary)]
            + recentTurns.map { ($0.userTranscript, $0.assistantResponse) }
    }

    static func compactedSummary(from turns: [BuddySessionTurn]) -> String {
        guard !turns.isEmpty else { return "" }
        let summaries = turns.suffix(12).map { turn -> String in
            let user = collapseForSummary(turn.userTranscript, limit: 90)
            let assistant = collapseForSummary(turn.assistantResponse, limit: 120)
            return "- User: \(user) | Buddy: \(assistant)"
        }
        let omittedCount = max(0, turns.count - summaries.count)
        let prefix = omittedCount > 0 ? "Earlier \(omittedCount) turn(s) omitted.\n" : ""
        return prefix + summaries.joined(separator: "\n")
    }

    private static func collapseForSummary(_ text: String, limit: Int) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: limit)
        return String(collapsed[..<endIndex]) + "..."
    }

    /// Delete a session entirely (record + on-disk images). Used by
    /// the panel's session list.
    func deleteSession(id: String) {
        sessions.removeAll { $0.id == id }
        if currentSessionId == id { currentSessionId = nil }
        let sessionImagesDir = imagesBaseDir.appendingPathComponent(id)
        let captured = sessionImagesDir
        ioQueue.async {
            try? FileManager.default.removeItem(at: captured)
        }
        persistAsync()
    }

    /// Force a new session on the next `appendTurn`. Useful if we ever
    /// add a "new chat" button to the panel.
    func startFreshSession() {
        currentSessionId = nil
    }

    // MARK: - Title derivation

    private static func deriveTitle(from transcript: String) -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "New chat" }
        let oneLine = trimmed.replacingOccurrences(of: "\n", with: " ")
        if oneLine.count <= 40 { return oneLine }
        let cut = oneLine.prefix(40)
        return String(cut) + "…"
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let data = try? Data(contentsOf: storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode([BuddySession].self, from: data) {
            // Most-recent first by lastTurnAt.
            sessions = loaded.sorted { $0.lastTurnAt > $1.lastTurnAt }
        }
    }

    /// Snapshot + write off the main thread. Atomic writes so a crash
    /// mid-write can't truncate the file.
    private func persistAsync() {
        let snapshot = sessions
        let url = storeURL
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }
}
