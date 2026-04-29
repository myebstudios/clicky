//
//  CompanionPanelView.swift
//  gerer-buddy
//
//  The SwiftUI content hosted inside the menu bar panel. Shows the companion
//  voice status, push-to-talk shortcut, and quick settings. Designed to feel
//  like Loom's recording panel — dark, rounded, minimal, and special.
//

import AppKit
import AVFoundation
import SwiftUI

struct CompanionPanelView: View {
    @ObservedObject var companionManager: CompanionManager
    @State private var emailInput: String = ""
    @State private var chatInput: String = ""
    @FocusState private var isChatInputFocused: Bool

    // Inline form state for adding a local model. We default to LM Studio's
    // out-of-the-box server config (127.0.0.1:1234) so the common case is
    // a single-click Add. Cleared after a successful Add so the form is
    // ready for the next entry.
    @State private var newLocalName: String = ""
    @State private var newLocalHost: String = "127.0.0.1"
    @State private var newLocalPort: String = "1234"
    @State private var newLocalModelID: String = ""
    @State private var showAddLocalForm: Bool = false

    // Two top-level tabs: Status (current panel, settings + status) and
    // Sessions (browse persisted chat history). Defaulted to Status so
    // returning users land where they expect.
    enum PanelTab { case status, sessions, tools }
    @State private var activeTab: PanelTab = .status

    /// When the user opens a session row, we push into a detail view.
    /// `nil` means we're showing the list. State, not navigation, so it
    /// resets cleanly on tab switch.
    @State private var selectedSessionId: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader
            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.horizontal, 16)

            // Once the user is past onboarding, the panel splits into two
            // tabs: Status (settings + live state) and Sessions (browse
            // persisted chat history). Pre-onboarding we suppress the
            // tabs entirely so the welcome flow isn't cluttered.
            if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                tabSwitcher
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }

            tabbedContent

            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.horizontal, 16)

            footerSection
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .frame(width: 320)
        .background(panelBackground)
        .onDisappear {
            companionManager.setPanelTextInputActive(false)
        }
    }

    /// Routes between Status and Sessions content. Pulled out of `body`
    /// so the top-level layout stays linear.
    @ViewBuilder
    private var tabbedContent: some View {
        let canShowTabs = companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted
        if canShowTabs {
            switch activeTab {
            case .sessions:
                sessionsTabContent
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
            case .tools:
                toolsTabContent
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
            case .status:
                statusTabContent
            }
        } else {
            statusTabContent
        }
    }

    /// "Tools" tab body — contains the Apps & Tools (MCP) section and
    /// any future integration management UI. Lives behind its own tab so
    /// the Status tab stays focused on settings + live state.
    @ViewBuilder
    private var toolsTabContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            mcpAppsSection
        }
    }

    /// Original panel content — settings, model picker, toggles, MCP
    /// section. Lives behind the Status tab. Wrapped here so the body
    /// can swap it out for the Sessions view without duplicating the
    /// frame/footer chrome.
    @ViewBuilder
    private var statusTabContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            permissionsCopySection
                .padding(.top, 16)
                .padding(.horizontal, 16)

            if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 12)

                modelPickerRow
                    .padding(.horizontal, 16)

                if companionManager.selectedProvider == .local {
                    localModelsSection
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
            }

            if !companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                settingsSection
                    .padding(.horizontal, 16)
            }

            if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                startButton
                    .padding(.horizontal, 16)
            }

            // Show Gerer Buddy toggle — hidden for now
            // if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            //     Spacer()
            //         .frame(height: 16)
            //
            //     showGererBuddyCursorToggleRow
            //         .padding(.horizontal, 16)
            // }

            if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                silentModeToggleRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)

                screenAwareWanderingToggleRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)

                mouseTakeoverToggleRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)

                computerUseToggleRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)

                if companionManager.pendingShellCommand != nil {
                    computerUseCountdownCard
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }

                if companionManager.isAgentLoopRunning {
                    agentLoopProgressRow
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                // Apps & Tools (MCP) lives in its own Tools tab now.
            }

            Spacer()
                .frame(height: 12)
        }
    }

    // MARK: - Tab Switcher

    /// Three-segment switcher between Status, Tools and Sessions tabs.
    private var tabSwitcher: some View {
        HStack(spacing: 0) {
            tabSwitcherButton(label: "Status", tab: .status)
            tabSwitcherButton(label: "Tools", tab: .tools)
            tabSwitcherButton(label: "Sessions", tab: .sessions)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
        )
    }

    private func tabSwitcherButton(label: String, tab: PanelTab) -> some View {
        let isSelected = activeTab == tab
        return Button(action: {
            // Switching back to Sessions resets the detail-view selection
            // so the user always lands on the list.
            if tab == .sessions { selectedSessionId = nil }
            activeTab = tab
        }) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSelected ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    // MARK: - Sessions Tab

    /// Routes between the sessions list and a single-session detail
    /// view depending on `selectedSessionId`.
    @ViewBuilder
    private var sessionsTabContent: some View {
        if let id = selectedSessionId,
           let session = companionManager.sessionStore.sessions.first(where: { $0.id == id }) {
            sessionDetailView(session)
        } else {
            sessionsListView
        }
    }

    /// Scrollable list of past sessions, most recent first. Each row is
    /// tappable to open the detail view; the trailing trash icon deletes
    /// the session immediately (no confirmation — sessions are cheap to
    /// recreate and a confirmation dialog felt like overkill here).
    private var sessionsListView: some View {
        let sessions = companionManager.sessionStore.sessions
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Past Sessions")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .textCase(.uppercase)
                Spacer()
                Text("\(sessions.count) total")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundColor(DS.Colors.textTertiary)
            }

            if sessions.isEmpty {
                Text("No sessions yet. Hold Ctrl+Option to start your first chat.")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(sessions) { session in
                            sessionListRow(session)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    private func sessionListRow(_ session: BuddySession) -> some View {
        let isCurrent = companionManager.sessionStore.currentSessionId == session.id
        return HStack(alignment: .top, spacing: 8) {
            Button(action: {
                selectedSessionId = session.id
            }) {
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(isCurrent ? DS.Colors.success : DS.Colors.textTertiary.opacity(0.4))
                        .frame(width: 6, height: 6)
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DS.Colors.textSecondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(Self.relativeTimeString(from: session.lastTurnAt))
                                .font(.system(size: 10))
                                .foregroundColor(DS.Colors.textTertiary)
                            Text("·")
                                .font(.system(size: 10))
                                .foregroundColor(DS.Colors.textTertiary)
                            Text("\(session.turns.count) turn\(session.turns.count == 1 ? "" : "s")")
                                .font(.system(size: 10))
                                .foregroundColor(DS.Colors.textTertiary)
                        }
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.04))
                )
            }
            .buttonStyle(.plain)
            .pointerCursor()

            Button(action: {
                companionManager.sessionStore.deleteSession(id: session.id)
            }) {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning.opacity(0.7))
                    .padding(8)
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Delete session")
        }
    }

    /// Single-session view: header with back button and title, then a
    /// scrollable column of chat bubbles (user right-aligned, assistant
    /// left-aligned). Read-only.
    private func sessionDetailView(_ session: BuddySession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(action: { selectedSessionId = nil }) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Sessions")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(DS.Colors.accent)
                }
                .buttonStyle(.plain)
                .pointerCursor()
                Spacer()
                Text(Self.relativeTimeString(from: session.lastTurnAt))
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
            }

            Text(session.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(DS.Colors.textPrimary)
                .lineLimit(2)

            if session.turns.isEmpty {
                Text("No turns recorded yet for this session.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .padding(.top, 6)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(session.turns) { turn in
                            sessionTurnView(turn)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    /// One (user, assistant) exchange rendered as two stacked bubbles.
    private func sessionTurnView(_ turn: BuddySessionTurn) -> some View {
        VStack(spacing: 4) {
            // User — right-aligned, accent-tinted bubble.
            HStack {
                Spacer(minLength: 32)
                VStack(alignment: .trailing, spacing: 4) {
                    if let imageURL = companionManager.sessionStore.imageURL(for: turn),
                       let image = NSImage(contentsOf: imageURL) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 200, height: 120)
                            .clipped()
                            .cornerRadius(8)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                            )
                            .padding(.bottom, 2)
                    }

                    Text(turn.userTranscript)
                        .font(.system(size: 12))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(DS.Colors.accent.opacity(0.18))
                        )
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.leading)
            }
            // Assistant — left-aligned, neutral bubble.
            HStack {
                Text(turn.assistantResponse)
                    .font(.system(size: 12))
                    .foregroundColor(DS.Colors.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 32)
            }
        }
    }

    /// Compact relative-time label like "2m ago", "1h ago", "3d ago".
    private static func relativeTimeString(from date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60          { return "just now" }
        if interval < 60 * 60     { return "\(Int(interval / 60))m ago" }
        if interval < 60 * 60 * 24 { return "\(Int(interval / 3600))h ago" }
        let days = Int(interval / 86400)
        if days < 7   { return "\(days)d ago" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    // MARK: - Header

    private var panelHeader: some View {
        HStack {
            HStack(spacing: 8) {
                // Animated status dot
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: statusDotColor.opacity(0.6), radius: 4)

                Text("Gerer Buddy")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DS.Colors.textPrimary)
            }

            Spacer()

            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)

            Button(action: {
                NotificationCenter.default.post(name: .gererBuddyDismissPanel, object: nil)
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .pointerCursor()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Permissions Copy

    @ViewBuilder
    private var permissionsCopySection: some View {
        if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            Text("Hold Control+Option to talk.")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.allPermissionsGranted && !companionManager.hasSubmittedEmail {
            VStack(alignment: .leading, spacing: 4) {
                Text("Drop your email to get started.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                Text("If I keep building this, I'll keep you in the loop.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.allPermissionsGranted {
            Text("You're all set. Hit Start to meet Gerer Buddy.")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.hasCompletedOnboarding {
            // Permissions were revoked after onboarding — tell user to re-grant
            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions needed")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("Some permissions were revoked. Grant all four below to keep using Gerer Buddy.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Hi, I'm Farza. This is Gerer Buddy.")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("A side project I made for fun to help me learn stuff as I use my computer.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Nothing runs in the background. Gerer Buddy will only take a screenshot when you press the hot key. So, you can give that permission in peace. If you are still sus, eh, I can't do much there champ.")
                    .font(.system(size: 11))
                    .foregroundColor(Color(red: 0.9, green: 0.4, blue: 0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Email + Start Button

    @ViewBuilder
    private var startButton: some View {
        if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            if !companionManager.hasSubmittedEmail {
                VStack(spacing: 8) {
                    TextField("Enter your email", text: $emailInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                        )

                    Button(action: {
                        companionManager.submitEmail(emailInput)
                    }) {
                        Text("Submit")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                    .fill(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          ? DS.Colors.accent.opacity(0.4)
                                          : DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                    .disabled(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Button(action: {
                    companionManager.triggerOnboarding()
                }) {
                    Text("Start")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
    }

    // MARK: - Permissions

    private var settingsSection: some View {
        VStack(spacing: 2) {
            Text("PERMISSIONS")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)

            microphonePermissionRow

            accessibilityPermissionRow

            screenRecordingPermissionRow

            if companionManager.hasScreenRecordingPermission {
                screenContentPermissionRow
            }

        }
    }

    private var accessibilityPermissionRow: some View {
        let isGranted = companionManager.hasAccessibilityPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Accessibility")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                HStack(spacing: 6) {
                    Button(action: {
                        // Triggers the system accessibility prompt (AXIsProcessTrustedWithOptions)
                        // on first attempt, then opens System Settings on subsequent attempts.
                        WindowPositionManager.requestAccessibilityPermission()
                    }) {
                        Text("Grant")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()

                    Button(action: {
                        // Reveals the app in Finder so the user can drag it into
                        // the Accessibility list if it doesn't appear automatically
                        // (common with unsigned dev builds).
                        WindowPositionManager.revealAppInFinder()
                        WindowPositionManager.openAccessibilitySettings()
                    }) {
                        Text("Find App")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var screenRecordingPermissionRow: some View {
        let isGranted = companionManager.hasScreenRecordingPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Screen Recording")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)

                    Text(isGranted
                         ? "Only takes a screenshot when you use the hotkey"
                         : "Quit and reopen after granting")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS screen recording prompt on first
                    // attempt (auto-adds app to the list), then opens System Settings
                    // on subsequent attempts.
                    WindowPositionManager.requestScreenRecordingPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var screenContentPermissionRow: some View {
        let isGranted = companionManager.hasScreenContentPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Screen Content")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    companionManager.requestScreenContentPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var microphonePermissionRow: some View {
        let isGranted = companionManager.hasMicrophonePermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Microphone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS microphone permission dialog on
                    // first attempt. If already denied, opens System Settings.
                    let status = AVCaptureDevice.authorizationStatus(for: .audio)
                    if status == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    } else {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private func permissionRow(
        label: String,
        iconName: String,
        isGranted: Bool,
        settingsURL: String
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }



    // MARK: - Show Gerer Buddy Cursor Toggle

    private var showGererBuddyCursorToggleRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "cursorarrow")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Show Gerer Buddy")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { companionManager.isGererBuddyCursorEnabled },
                set: { companionManager.setGererBuddyCursorEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(DS.Colors.accent)
            .scaleEffect(0.8)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Agent Mode Toggle

    /// Toggle that lets Buddy create a visible worker agent for a multi-step
    /// task, re-screenshotting between steps to verify and adapt. Disabled
    /// if Accessibility is missing, since `CGEvent.post` requires it.
    private var mouseTakeoverToggleRow: some View {
        let needsAccessibility = !companionManager.hasAccessibilityPermission
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("Agent Mode")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { companionManager.isMouseTakeoverEnabled },
                    set: { companionManager.setMouseTakeoverEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(DS.Colors.accent)
                .scaleEffect(0.8)
                .disabled(needsAccessibility)
            }

            Text(needsAccessibility
                 ? "Grant Accessibility to let agent workers click for you."
                 : "Create a worker Buddy for actionable tasks.")
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(DS.Colors.textTertiary)
                .padding(.leading, 24)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Local Models

    /// Configuration block for OpenAI-compatible local servers (LM Studio,
    /// Ollama, etc.). Lists existing entries with a radio-style picker and
    /// an inline form for adding a new one. Only visible when the user
    /// has selected the "Local" segment in the model picker.
    @ViewBuilder
    private var localModelsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                Text("Local Models")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .textCase(.uppercase)
                Spacer()
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showAddLocalForm.toggle()
                    }
                }) {
                    Image(systemName: showAddLocalForm ? "minus.circle" : "plus.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.accent)
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help(showAddLocalForm ? "Hide form" : "Add a local model")
            }

            if companionManager.localModels.isEmpty && !showAddLocalForm {
                Text("Point Buddy at a local OpenAI-compatible server (e.g. LM Studio).")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Add a local model") {
                    showAddLocalForm = true
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.accent)
                .buttonStyle(.plain)
                .pointerCursor()
            } else {
                ForEach(companionManager.localModels) { model in
                    localModelRow(model)
                }
            }

            if showAddLocalForm {
                addLocalModelForm
            }
        }
        .padding(.vertical, 4)
    }

    /// One saved local-model row. Tapping it makes that endpoint active.
    /// The trash button removes it from the list.
    private func localModelRow(_ model: CompanionManager.LocalModelConfig) -> some View {
        let isActive = companionManager.selectedLocalModelId == model.id
        return HStack(spacing: 8) {
            Button(action: {
                companionManager.selectLocalModel(id: model.id)
            }) {
                HStack(spacing: 8) {
                    Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 12))
                        .foregroundColor(isActive ? DS.Colors.accent : DS.Colors.textTertiary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.displayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DS.Colors.textSecondary)
                        Text("\(model.host):\(model.port) • \(model.modelID)")
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundColor(DS.Colors.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)
            .pointerCursor()

            Spacer()

            Button(action: {
                companionManager.removeLocalModel(id: model.id)
            }) {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning.opacity(0.7))
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Remove")
        }
        .padding(.vertical, 2)
    }

    /// Inline form for adding a new local-model entry. Defaults match
    /// LM Studio's out-of-the-box server config.
    private var addLocalModelForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                localFormField(placeholder: "Name (optional)", text: $newLocalName)
            }
            HStack(spacing: 6) {
                localFormField(placeholder: "Host", text: $newLocalHost)
                    .frame(maxWidth: .infinity)
                localFormField(placeholder: "Port", text: $newLocalPort)
                    .frame(width: 64)
            }
            localFormField(placeholder: "Model ID (e.g. qwen/qwen3.5-9b)", text: $newLocalModelID)

            HStack {
                Spacer()
                Button(action: addLocalModelAction) {
                    Text("Add")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(canSubmitLocalForm ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill((canSubmitLocalForm ? DS.Colors.accent : DS.Colors.textTertiary).opacity(0.18))
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .disabled(!canSubmitLocalForm)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.04))
        )
    }

    private var canSubmitLocalForm: Bool {
        !newLocalHost.trimmingCharacters(in: .whitespaces).isEmpty
            && Int(newLocalPort.trimmingCharacters(in: .whitespaces)) != nil
            && !newLocalModelID.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func addLocalModelAction() {
        guard canSubmitLocalForm,
              let port = Int(newLocalPort.trimmingCharacters(in: .whitespaces)) else { return }
        companionManager.addLocalModel(
            displayName: newLocalName.trimmingCharacters(in: .whitespaces),
            host: newLocalHost.trimmingCharacters(in: .whitespaces),
            port: port,
            modelID: newLocalModelID.trimmingCharacters(in: .whitespaces)
        )
        // Reset name + model id; keep host/port since the user is likely
        // adding multiple models from the same LM Studio instance.
        newLocalName = ""
        newLocalModelID = ""
        showAddLocalForm = false
    }

    private func localFormField(placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 11, weight: .regular, design: .monospaced))
            .foregroundColor(DS.Colors.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
    }

    // MARK: - Silent Mode

    /// Restyled to match the Agent Mode / Computer Use rows: leading
    /// icon, primary label, trailing switch, secondary caption underneath.
    private var silentModeToggleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("Silent Mode")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { companionManager.isSilentModeEnabled },
                    set: { companionManager.setSilentModeEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(DS.Colors.accent)
                .scaleEffect(0.8)
            }

            Text("Type to Buddy instead of speaking. Hotkey opens a text field.")
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(DS.Colors.textTertiary)
                .padding(.leading, 24)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Screen-Aware Wandering

    private var screenAwareWanderingToggleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("Screen-Aware Notes")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { companionManager.isScreenAwareWanderingEnabled },
                    set: { companionManager.setScreenAwareWanderingEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(DS.Colors.accent)
                .scaleEffect(0.8)
            }

            Text("Idle wandering comments react to the current document, design, or app.")
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(DS.Colors.textTertiary)
                .padding(.leading, 24)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Computer Use

    /// Toggle that lets the buddy run shell commands. Off by default.
    /// The disabled-with-hint pattern matches Agent Mode; for shell
    /// access there's no permission gate, so the hint is just a warning
    /// about what enabling it actually means.
    private var computerUseToggleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("Computer Use")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { companionManager.isComputerUseEnabled },
                    set: { companionManager.setComputerUseEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(DS.Colors.accent)
                .scaleEffect(0.8)
            }

            Text("Let Buddy run terminal commands. Press Ctrl+Option to cancel any pending command.")
                .font(.system(size: 11, weight: .regular))
                .foregroundColor(DS.Colors.textTertiary)
                .padding(.leading, 24)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    /// Inline countdown card shown while a non-read-only shell command
    /// is in its cancel-window. Displays the exact command string so the
    /// user can see what's about to run, the seconds remaining, and a
    /// reminder that ctrl+option cancels.
    private var computerUseCountdownCard: some View {
        let cmd = companionManager.pendingShellCommand ?? ""
        let remaining = companionManager.pendingShellCountdownSeconds
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DS.Colors.warning)
                Text(remaining > 0 ? "Running in \(remaining)s — press Ctrl+Option to cancel"
                                   : "Running…")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DS.Colors.warning)
            }
            Text(cmd)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundColor(DS.Colors.textSecondary)
                .lineLimit(3)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                )
        }
    }

    /// Status row shown in-place while Agent Mode is iterating, so the
    /// user can see what step the worker is on and what it's about to do.
    /// Hidden when `isAgentLoopRunning` is false.
    private var agentLoopProgressRow: some View {
        let stepIndex = companionManager.currentAgentStep
        let stepCount = 8
        let status = companionManager.currentAgentStatusText
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)

                Text("Step \(max(stepIndex, 1))/\(stepCount)\(status.isEmpty ? "" : " — \(status)")")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                    .lineLimit(2)
            }

            if let plan = companionManager.agentPlanText, !plan.isEmpty {
                Text(plan)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(3)
            }

            if let task = companionManager.activeAgentTask, !task.timeline.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(task.timeline.suffix(5)) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(colorForAgentTimelineKind(entry.kind))
                                .frame(width: 5, height: 5)
                                .padding(.top, 5)
                            Text(entry.message)
                                .font(.system(size: 10, weight: .regular))
                                .foregroundColor(DS.Colors.textTertiary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private func colorForAgentTimelineKind(_ kind: AgentTaskTimelineEntry.Kind) -> Color {
        switch kind {
        case .done:
            return Color.green
        case .abort, .error:
            return DS.Colors.warning
        case .verification:
            return DS.Colors.accent
        default:
            return DS.Colors.textTertiary
        }
    }

    // MARK: - MCP Apps & Tools Section

    /// "Apps & Tools" panel block listing MCP servers discovered on the
    /// user's machine (currently from Claude Desktop's config), each with
    /// an activation toggle. Hidden when no servers are discovered to
    /// avoid an empty section.
    @ViewBuilder
    private var mcpAppsSection: some View {
        let servers = companionManager.mcpRegistry.servers
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                Text("Apps & Tools")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .textCase(.uppercase)

                Spacer()

                Button(action: {
                    companionManager.mcpRegistry.discoverServers()
                }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }

            if !servers.isEmpty {
                VStack(spacing: 4) {
                    ForEach(servers) { server in
                        mcpServerRow(server)
                    }
                }
            } else {
                Text("No active integrations.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .padding(.vertical, 2)
            }

            // Quick Connect buttons for app-specific MCP servers with known
            // launch commands. These register stdio bridge processes and
            // immediately activate them so the manager can fetch tools.
            HStack(spacing: 8) {
                blenderQuickConnectButton
                affinityQuickConnectButton
            }
        }
        .padding(.vertical, 4)
    }

    /// "Connect Blender" — registers the BlenderMCP stdio server with the
    /// canonical command and immediately activates it so the manager
    /// spawns the subprocess. Disabled once a Blender entry already
    /// exists, to avoid duplicates.
    private var blenderQuickConnectButton: some View {
        let alreadyConnected = companionManager.mcpRegistry.servers
            .contains(where: { MCPRegistry.isBlenderServer($0) })
        return Button(action: {
            guard !alreadyConnected else { return }
            // The standard launch command for BlenderMCP. `uvx` is the
            // `uv` project's one-shot tool runner; if the user installed
            // BlenderMCP via npm, they can edit the command in the row's
            // Configure sheet.
            companionManager.mcpRegistry.addCustomServerAndActivate(
                name: "Blender",
                transport: .stdio,
                url: nil,
                command: "uvx",
                args: ["blender-mcp"]
            )
        }) {
            HStack(spacing: 4) {
                Image(systemName: alreadyConnected ? "checkmark.circle.fill" : "plus.circle.fill")
                Text(alreadyConnected ? "Blender added" : "Connect Blender")
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(alreadyConnected ? DS.Colors.textTertiary : DS.Colors.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background((alreadyConnected ? DS.Colors.textTertiary : DS.Colors.accent).opacity(0.12))
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .disabled(alreadyConnected)
    }

    /// "Connect Affinity by Canva" — registers the Claude extension
    /// bridge as a stdio MCP server and points it at Affinity's local SSE
    /// endpoint. Affinity itself must be running with MCP enabled.
    private var affinityQuickConnectButton: some View {
        let alreadyConnected = companionManager.mcpRegistry.servers
            .contains(where: { MCPRegistry.isAffinityServer($0) })
        let extensionServerPath = NSHomeDirectory()
            + "/Library/Application Support/Claude/Claude Extensions/ant.dir.gh.canva.affinity/server/index.js"
        let extensionExists = FileManager.default.fileExists(atPath: extensionServerPath)

        return Button(action: {
            guard !alreadyConnected, extensionExists else { return }
            companionManager.mcpRegistry.addCustomServerAndActivate(
                name: "Affinity by Canva",
                transport: .stdio,
                url: nil,
                command: "node",
                args: [extensionServerPath],
                environmentVariables: ["SSE_URL": "http://localhost:6767/sse"]
            )
        }) {
            HStack(spacing: 4) {
                Image(systemName: alreadyConnected ? "checkmark.circle.fill" : "plus.circle.fill")
                Text(alreadyConnected ? "Affinity by Canva added" : "Connect Affinity by Canva")
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor((alreadyConnected || !extensionExists) ? DS.Colors.textTertiary : DS.Colors.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(((alreadyConnected || !extensionExists) ? DS.Colors.textTertiary : DS.Colors.accent).opacity(0.12))
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .disabled(alreadyConnected || !extensionExists)
    }

    private func mcpServerRow(_ server: MCPServerEntry) -> some View {
        // Subtitle shows what the manager is actually going to launch /
        // connect to, so a misconfigured row is obvious at a glance.
        let detail: String = {
            switch server.transport {
            case .stdio:
                let cmdLine = ([server.command] + server.arguments)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let envSummary = (server.environmentVariables ?? [:]).keys.sorted().isEmpty
                    ? ""
                    : " • env: \((server.environmentVariables ?? [:]).keys.sorted().joined(separator: ", "))"
                return "stdio • \(cmdLine.isEmpty ? "(no command)" : cmdLine)\(envSummary)"
            case .sse:
                return "sse • \(server.url ?? "(no url)")"
            }
        }()
        let lastError = companionManager.mcpServerLastErrors[server.id]
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        let status = companionManager.mcpServerStatuses[server.id] ?? .offline
                        Circle()
                            .fill(status == .connected ? DS.Colors.success : (status == .connecting ? Color.yellow : DS.Colors.textTertiary.opacity(0.3)))
                            .frame(width: 7, height: 7)

                        Text(server.displayName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(DS.Colors.textSecondary)

                        if server.source == .custom {
                            Button(action: {
                                companionManager.mcpRegistry.removeCustomServer(id: server.id)
                            }) {
                                Image(systemName: "trash")
                                    .font(.system(size: 9))
                                    .foregroundColor(DS.Colors.warning.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                            .help("Remove server")
                        }
                    }

                    Text(detail)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundColor(DS.Colors.textTertiary)
                        .lineLimit(2)
                        .padding(.leading, 13)
                }

                Spacer()

                Toggle("", isOn: Binding(
                    get: { companionManager.mcpRegistry.isActivated(server.id) },
                    set: { companionManager.mcpRegistry.setActivated($0, for: server.id) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(DS.Colors.accent)
                .scaleEffect(0.8)
            }

            if let lastError, !lastError.isEmpty {
                // Surface the most recent connect/tool error inline so the
                // user can see exactly what failed without digging in Xcode.
                HStack(alignment: .top, spacing: 4) {
                    Text(lastError)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundColor(DS.Colors.warning)
                        .lineLimit(3)

                    Button(action: {
                        Task {
                            await companionManager.refreshMCPTools()
                        }
                    }) {
                        Text("Retry")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(DS.Colors.accent)
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
                .padding(.leading, 13)
            }
        }
        .padding(.vertical, 2)
    }

    private var speechToTextProviderRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic.badge.waveform")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Speech to Text")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Text(companionManager.buddyDictationManager.transcriptionProviderDisplayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Model Picker

    /// Top-level model row. Three segments: two Grok variants (which both
    /// route through the cloud worker) and a "Local" segment that swaps
    /// the API client to a user-configured OpenAI-compatible endpoint
    /// (LM Studio, Ollama, etc.). When "Local" is active, a configuration
    /// section appears below for adding/selecting endpoints.
    private var modelPickerRow: some View {
        HStack {
            Text("Model")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)

            Spacer()

            HStack(spacing: 0) {
                modelOptionButton(label: "Grok 4.2", provider: .grok, modelID: "grok-4.20")
                modelOptionButton(label: "Grok 4.1 Fast", provider: .grok, modelID: "grok-4-1-fast-non-reasoning")
                modelOptionButton(label: "Local", provider: .local, modelID: nil)
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .padding(.vertical, 4)
    }

    /// One segment of the picker. For Grok options, supplying `modelID`
    /// also sets the active Grok model. For the Local option, modelID is
    /// nil — picking it switches the provider; the actual local model is
    /// chosen in the section below.
    private func modelOptionButton(label: String,
                                   provider: CompanionManager.BuddyLLMProvider,
                                   modelID: String?) -> some View {
        let isSelected: Bool = {
            if provider == .local {
                return companionManager.selectedProvider == .local
            }
            // For grok segments, both the provider AND the model id must match.
            return companionManager.selectedProvider == .grok
                && companionManager.selectedModel == (modelID ?? "")
        }()
        return Button(action: {
            if provider == .local {
                companionManager.setSelectedProvider(.local)
            } else {
                companionManager.setSelectedProvider(.grok)
                if let modelID = modelID {
                    companionManager.setSelectedModel(modelID)
                }
            }
        }) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSelected ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    // MARK: - Chat Input

    private var chatInputSection: some View {
        HStack(spacing: 8) {
            TextField("Ask Gerer Buddy something...", text: $chatInput)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(DS.Colors.textPrimary)
                .focused($isChatInputFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
                .onSubmit {
                    submitChat()
                }
                .onChange(of: isChatInputFocused) { _, isFocused in
                    companionManager.setPanelTextInputActive(isFocused)
                }

            Button(action: {
                submitChat()
            }) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(chatInput.isEmpty ? DS.Colors.textTertiary : DS.Colors.accent)
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .disabled(chatInput.isEmpty)
        }
    }

    private func submitChat() {
        let text = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        companionManager.sendTextPrompt(text)
        companionManager.setPanelTextInputActive(false)
        isChatInputFocused = false
        chatInput = ""
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Button(action: {
                NSApp.terminate(nil)
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .medium))
                    Text("Quit Gerer Buddy")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(DS.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .pointerCursor()

            if companionManager.hasCompletedOnboarding {
                Spacer()

                Button(action: {
                    companionManager.replayOnboarding()
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.circle")
                            .font(.system(size: 11, weight: .medium))
                        Text("Watch Onboarding Again")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(DS.Colors.textTertiary)
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
    }

    // MARK: - Visual Helpers

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(DS.Colors.background)
            .shadow(color: Color.black.opacity(0.5), radius: 20, x: 0, y: 10)
            .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
    }

    private var statusDotColor: Color {
        if !companionManager.isOverlayVisible {
            return DS.Colors.textTertiary
        }
        switch companionManager.voiceState {
        case .idle:
            return DS.Colors.success
        case .listening, .silentInput:
            return DS.Colors.purple400
        case .processing, .responding:
            return DS.Colors.purple400
        }
    }

    private var statusText: String {
        if !companionManager.hasCompletedOnboarding || !companionManager.allPermissionsGranted {
            return "Setup"
        }
        if !companionManager.isOverlayVisible {
            return "Ready"
        }
        switch companionManager.voiceState {
        case .idle:
            return "Active"
        case .listening:
            return "Listening"
        case .silentInput:
            return "Silent Input"
        case .processing:
            return "Processing"
        case .responding:
            return "Responding"
        }
    }

}
