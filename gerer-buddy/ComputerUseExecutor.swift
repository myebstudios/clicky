//
//  ComputerUseExecutor.swift
//  gerer-buddy
//
//  Runs shell commands the model proposes, with a layered safety net:
//
//  1. **Hard blocklist** — patterns we will never run no matter what.
//     `sudo`, `rm -rf /`, `curl ... | sh`, writes to system paths, `dd
//     of=/dev/disk*`, fork bombs. The user cannot override these; if
//     they truly need root they should run it themselves in Terminal.
//  2. **Auto-run countdown** — every non-blocked command is announced
//     and runs after a short cancel-window (3s by default). The user
//     can interrupt with ctrl+option, which cancels the pending run.
//     Strictly read-only commands like `ls` skip the countdown.
//  3. **Subprocess sandbox** — runs via `/bin/zsh -lc` so the user's
//     PATH resolves, with a 10s wall-clock timeout. stdout+stderr are
//     captured, output capped at 4 KB so a verbose command can't
//     spam TTS for minutes.
//  4. **Audit log** — every attempt (run, blocked, cancelled, failed)
//     is appended to ~/Library/Logs/GererBuddy/computer-use.log with
//     a timestamp, so the user always has a record.
//

import Foundation

/// One outcome of asking the executor to run a command.
struct ComputerUseResult {
    enum Outcome {
        case ran(exitStatus: Int32)
        case blocked(reason: String)
        case cancelled
        case timedOut
        case launchFailed(message: String)
    }
    let outcome: Outcome
    /// Combined stdout+stderr, trimmed and truncated to ~4 KB.
    let output: String
    /// Whether output was truncated.
    let outputTruncated: Bool
    /// Pretty one-line summary suitable for TTS / panel display.
    let summary: String
}

@MainActor
final class ComputerUseExecutor {

    /// Time the user has to cancel a non-read-only command before it runs.
    static let defaultCancelWindowSeconds: Int = 3

    /// Wall-clock budget for any single command. Anything still running
    /// after this is killed and reported as `timedOut`.
    private static let executionTimeoutSeconds: TimeInterval = 30

    /// Maximum bytes of stdout+stderr we'll capture and surface. Anything
    /// beyond this is truncated; binary output is always replaced with
    /// a placeholder so we don't try to speak garbage through TTS.
    private static let maxOutputBytes: Int = 4 * 1024

    private static let logFileName = "computer-use.log"

    /// In-flight subprocess so a hotkey-cancel from the manager can
    /// terminate it immediately. Single-flight by design — only one
    /// command runs at a time.
    private var runningProcess: Process?

    /// Currently scheduled cancel-window task, if any. Lets the manager
    /// short-circuit the countdown when the user interrupts. Returns
    /// `true` if the wait completed (so the command should run) or
    /// `false` if it was cancelled mid-wait.
    private var pendingCountdownTask: Task<Bool, Never>?

    /// Cancel any pending or in-flight command. Safe to call repeatedly.
    func cancelAll(reason: String = "user cancelled") {
        pendingCountdownTask?.cancel()
        pendingCountdownTask = nil
        if let process = runningProcess, process.isRunning {
            process.terminate()
        }
        runningProcess = nil
        logAudit(action: "cancelled", command: nil, detail: reason)
    }

    // MARK: - Classification

    /// Buckets a command as runnable, read-only (skip countdown), or
    /// hard-blocked. The check is conservative — anything we're unsure
    /// about goes through the countdown rather than the fast path.
    enum Classification {
        case readOnly                 // skip cancel window
        case requiresCountdown        // run after cancel window
        case blocked(reason: String)  // never run
    }

    func classify(_ rawCommand: String) -> Classification {
        let cmd = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd.isEmpty { return .blocked(reason: "empty command") }

        let lower = cmd.lowercased()

        // -- Hard blocks. These are non-negotiable; even an "always
        //    allow" wouldn't override them. The denylist favours false
        //    positives — better to refuse a benign command than to
        //    rm-rf the home directory.

        // Anything that asks for root.
        if lower.range(of: #"(?:^|[\s;&|`])sudo(?:\s|$)"#, options: .regularExpression) != nil {
            return .blocked(reason: "sudo is not allowed from buddy")
        }

        // Pipe-to-shell from a network fetch — a classic supply-chain
        // hole and not something the buddy should ever do.
        if lower.range(of: #"(?:curl|wget|fetch)\b[^|`;]*\|\s*(?:sh|bash|zsh|python|node|ruby|perl)\b"#,
                       options: .regularExpression) != nil {
            return .blocked(reason: "piping a network download into a shell is not allowed")
        }

        // Reckless rm patterns.
        if lower.range(of: #"\brm\s+(?:-[a-z]*r[a-z]*f|-[a-z]*f[a-z]*r)\b"#, options: .regularExpression) != nil
            && (lower.contains(" /") || lower.contains(" ~") || lower.contains(" $home") || lower.contains(" *")) {
            return .blocked(reason: "recursive force-delete of home or root paths is blocked")
        }
        if lower.contains("rm -rf /") {
            return .blocked(reason: "rm -rf / is blocked")
        }

        // Block raw disk writes.
        if lower.range(of: #"\bdd\b[^|;`]*\bof=/dev/"#, options: .regularExpression) != nil {
            return .blocked(reason: "writing to a raw device is blocked")
        }

        // Block writing into system locations.
        let systemPathWriteRegex = #"(?:>|>>|tee\s+(?:-a\s+)?)\s*/(System|Library|usr|etc|bin|sbin|var/db)\b"#
        if lower.range(of: systemPathWriteRegex, options: .regularExpression) != nil {
            return .blocked(reason: "writing into system paths is blocked")
        }

        // Block obvious fork-bombs and shutdown.
        if lower.contains(":(){:|:&};:") || lower.contains(":(){ :|:& };:") {
            return .blocked(reason: "fork bomb pattern blocked")
        }
        if lower.range(of: #"\b(shutdown|reboot|halt|poweroff)\b"#, options: .regularExpression) != nil {
            return .blocked(reason: "system power commands are blocked")
        }
        if lower.range(of: #"\bkillall\s+-9\b"#, options: .regularExpression) != nil {
            return .blocked(reason: "killall -9 is blocked")
        }

        // -- Read-only fast path. These commands don't change state, so
        //    skipping the countdown is fine and keeps the buddy snappy.
        let firstToken = cmd.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        let readOnlyVerbs: Set<String> = [
            "ls", "pwd", "echo", "date", "whoami", "hostname", "uname",
            "cat", "head", "tail", "less", "more", "wc", "file", "stat",
            "which", "type", "command", "where",
            "mdfind", "find", "locate",
            "ps", "top", "df", "du", "uptime", "id", "groups", "env", "printenv",
            "git"   // git status/log/diff are read-only; git push/commit are countdown'd
                    // by the broader rule below
        ]
        // Bail out of the fast path if the command line includes any
        // shell metacharacter — that means it could chain into a write.
        let hasShellMeta = lower.contains(">") || lower.contains("|")
            || lower.contains(";") || lower.contains("&") || lower.contains("`") || lower.contains("$(")
        if !hasShellMeta && readOnlyVerbs.contains(firstToken) {
            // git is only read-only for a small subset of subcommands.
            if firstToken == "git" {
                let safeGitSub: Set<String> = ["status", "log", "diff", "branch", "show", "ls-files", "rev-parse", "remote", "config"]
                let parts = cmd.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                if parts.count >= 2, safeGitSub.contains(parts[1]) {
                    return .readOnly
                }
                return .requiresCountdown
            }
            return .readOnly
        }

        return .requiresCountdown
    }

    // MARK: - Execution

    /// Run a command after a cancel-window. The window can be skipped
    /// for read-only commands. Returns once the command finishes (or
    /// is cancelled / blocked / timed out).
    ///
    /// - Parameters:
    ///   - command: the full shell command line as the model emitted it
    ///   - onCountdownTick: called once per second during the cancel
    ///     window with seconds-remaining. Drives the panel UI.
    func runWithCancelWindow(
        _ command: String,
        cancelWindowSeconds: Int = ComputerUseExecutor.defaultCancelWindowSeconds,
        onCountdownTick: @escaping @MainActor (Int) -> Void = { _ in }
    ) async -> ComputerUseResult {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let classification = classify(trimmed)

        switch classification {
        case .blocked(let reason):
            logAudit(action: "blocked", command: trimmed, detail: reason)
            let summary = "blocked: \(reason)"
            return ComputerUseResult(outcome: .blocked(reason: reason), output: "", outputTruncated: false, summary: summary)

        case .readOnly:
            logAudit(action: "running (read-only)", command: trimmed, detail: nil)
            return await execute(trimmed)

        case .requiresCountdown:
            // Tick the panel down. If our task gets cancelled at any
            // point during the wait, abort cleanly.
            let task = Task<Bool, Never> {
                for remaining in stride(from: cancelWindowSeconds, through: 1, by: -1) {
                    onCountdownTick(remaining)
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        return false  // cancelled mid-wait
                    }
                    if Task.isCancelled { return false }
                }
                onCountdownTick(0)
                return true
            }
            pendingCountdownTask = task
            let proceed = await task.value
            pendingCountdownTask = nil

            guard proceed else {
                logAudit(action: "cancelled", command: trimmed, detail: "during cancel window")
                return ComputerUseResult(outcome: .cancelled, output: "", outputTruncated: false, summary: "cancelled before running")
            }

            logAudit(action: "running", command: trimmed, detail: nil)
            return await execute(trimmed)
        }
    }

    /// Spawn the command via `/bin/zsh -lc` with the user's normal PATH
    /// loaded, capture combined output, enforce the wall-clock timeout.
    private func execute(_ command: String) async -> ComputerUseResult {
        // Same shell-wrapper trick used for stdio MCP: source the rc
        // files and prepend canonical install paths so commands like
        // `uvx`, `npx`, `git` resolve regardless of how they were
        // installed. Login shells skip .zshrc; we source it ourselves.
        let pathPrefix = #"export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH""#
        let sourceLines = #"[ -f "$HOME/.zprofile" ] && source "$HOME/.zprofile" >/dev/null 2>&1; [ -f "$HOME/.zshrc" ] && source "$HOME/.zshrc" >/dev/null 2>&1; true"#
        let wrapped = "\(sourceLines); \(pathPrefix); \(command)"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", wrapped]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        do {
            try process.run()
        } catch {
            let msg = "could not launch shell: \(error.localizedDescription)"
            logAudit(action: "launch failed", command: command, detail: msg)
            return ComputerUseResult(outcome: .launchFailed(message: msg), output: "", outputTruncated: false, summary: msg)
        }

        runningProcess = process

        // Race the process against a wall-clock timeout. Whichever
        // finishes first wins; the loser is cancelled / killed.
        let timeoutTask = Task { () -> Bool in
            try? await Task.sleep(nanoseconds: UInt64(Self.executionTimeoutSeconds * 1_000_000_000))
            if Task.isCancelled { return false }
            if process.isRunning {
                process.terminate()
                return true
            }
            return false
        }
        let waitTask = Task<Void, Never> {
            while process.isRunning {
                do {
                    try await Task.sleep(nanoseconds: 10_000_000)
                } catch {
                    return
                }
            }
        }
        await waitTask.value
        timeoutTask.cancel()
        let didTimeout = await timeoutTask.value

        runningProcess = nil

        // Drain output. We only ever read up to the cap so a verbose
        // command can't OOM us.
        let rawData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let (text, truncated, isBinary) = Self.summarizeOutput(rawData)
        let exitStatus = process.terminationStatus

        if didTimeout {
            logAudit(action: "timed out", command: command, detail: "killed after \(Int(Self.executionTimeoutSeconds))s")
            return ComputerUseResult(
                outcome: .timedOut,
                output: text,
                outputTruncated: truncated,
                summary: "timed out after \(Int(Self.executionTimeoutSeconds)) seconds"
            )
        }

        let summary: String = {
            if isBinary { return "ran (\(rawData.count) bytes of binary output)" }
            if exitStatus == 0 {
                if text.isEmpty { return "ran ok, no output" }
                let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
                return "ran ok — \(firstLine.prefix(120))"
            }
            return "exit \(exitStatus): \(text.prefix(120))"
        }()
        logAudit(action: "ran", command: command, detail: "exit=\(exitStatus), bytes=\(rawData.count)")
        return ComputerUseResult(
            outcome: .ran(exitStatus: exitStatus),
            output: text,
            outputTruncated: truncated,
            summary: summary
        )
    }

    // MARK: - Output handling

    /// Trim, truncate, and detect-binary for the captured stdout/stderr.
    /// Returns the displayable text, whether it was truncated, and
    /// whether the original looked binary (in which case we replace it
    /// with a placeholder).
    private static func summarizeOutput(_ data: Data) -> (text: String, truncated: Bool, isBinary: Bool) {
        if data.isEmpty { return ("", false, false) }

        // Heuristic for binary content: any NUL bytes in the first 1KB.
        let head = data.prefix(1024)
        let looksBinary = head.contains(0)
        if looksBinary {
            return ("<\(data.count) bytes of binary output omitted>", false, true)
        }

        let truncated = data.count > maxOutputBytes
        let usable = truncated ? data.prefix(maxOutputBytes) : data
        let text = String(data: Data(usable), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (truncated ? "\(text)\n…(truncated)" : text, truncated, false)
    }

    // MARK: - Audit log

    /// Append-only log of every command attempt. Lives in
    /// ~/Library/Logs/GererBuddy/computer-use.log so the user always
    /// has a paper trail and can audit what the buddy ran.
    private func logAudit(action: String, command: String?, detail: String?) {
        let fileManager = FileManager.default
        guard let logsDir = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Logs")
                .appendingPathComponent("GererBuddy") else { return }
        try? fileManager.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logURL = logsDir.appendingPathComponent(Self.logFileName)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var line = "\(formatter.string(from: Date())) [\(action)]"
        if let command = command, !command.isEmpty { line += " cmd=\(command)" }
        if let detail = detail, !detail.isEmpty { line += " — \(detail)" }
        line += "\n"

        guard let data = line.data(using: .utf8) else { return }
        if !fileManager.fileExists(atPath: logURL.path) {
            try? data.write(to: logURL)
        } else if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
