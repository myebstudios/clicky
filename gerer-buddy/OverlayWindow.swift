//
//  OverlayWindow.swift
//  gerer-buddy
//
//  System-wide transparent overlay window for blue glowing cursor.
//  One OverlayWindow is created per screen so the cursor buddy
//  seamlessly follows the cursor across multiple monitors.
//

import AppKit
import AVFoundation
import SwiftUI

extension Notification.Name {
    static let gererBuddyActivateSilentInput = Notification.Name("gererBuddyActivateSilentInput")
}

class OverlayWindow: NSWindow {
    var allowKey: Bool = false {
        didSet {
            // When key is allowed, we must also allow mouse events so the text field can be clicked/focused
            self.ignoresMouseEvents = !allowKey
        }
    }

    init(screen: NSScreen) {
        // Create window covering entire screen
        super.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        // Make window transparent and non-interactive
        self.isOpaque = false
        self.backgroundColor = .clear
        self.level = .screenSaver  // Always on top, above submenus and popups
        self.ignoresMouseEvents = true  // Click-through
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.hasShadow = false

        // Important: Allow the window to appear even when app is not active
        self.hidesOnDeactivate = false

        // Cover the entire screen
        self.setFrame(screen.frame, display: true)

        // Make sure it's on the right screen
        if let screenForWindow = NSScreen.screens.first(where: { $0.frame == screen.frame }) {
            self.setFrameOrigin(screenForWindow.frame.origin)
        }
    }

    // Prevent window from becoming key (no focus stealing) unless silent input is active
    override var canBecomeKey: Bool {
        return allowKey
    }

    override var canBecomeMain: Bool {
        return false
    }
}

// Cursor-like triangle shape (equilateral)
struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let size = min(rect.width, rect.height)
        let height = size * sqrt(3.0) / 2.0

        // Top vertex
        path.move(to: CGPoint(x: rect.midX, y: rect.midY - height / 1.5))
        // Bottom left vertex
        path.addLine(to: CGPoint(x: rect.midX - size / 2, y: rect.midY + height / 3))
        // Bottom right vertex
        path.addLine(to: CGPoint(x: rect.midX + size / 2, y: rect.midY + height / 3))
        path.closeSubpath()
        return path
    }
}

// PreferenceKey for tracking bubble size
struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct NavigationBubbleSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

/// The buddy's behavioral mode. Controls whether it follows the cursor,
/// is flying toward a detected UI element, or is pointing at an element.
enum BuddyNavigationMode {
    /// Default — buddy follows the mouse cursor with spring animation
    case followingCursor
    /// Buddy is animating toward a detected UI element location
    case navigatingToTarget
    /// Buddy has arrived at the target and is pointing at it with a speech bubble
    case pointingAtTarget
}

// SwiftUI view for the blue glowing cursor pointer.
// Each screen gets its own GererBuddyCursorView. The view checks whether
// the cursor is currently on THIS screen and only shows the buddy
// triangle when it is. During voice interaction, the triangle is
// replaced by a waveform (listening), spinner (processing), or
// streaming text bubble (responding).
struct GererBuddyCursorView: View {
    let screenFrame: CGRect
    let isFirstAppearance: Bool
    @ObservedObject var companionManager: CompanionManager

    @State private var cursorPosition: CGPoint
    @State private var isCursorOnThisScreen: Bool

    init(screenFrame: CGRect, isFirstAppearance: Bool, companionManager: CompanionManager) {
        self.screenFrame = screenFrame
        self.isFirstAppearance = isFirstAppearance
        self.companionManager = companionManager

        // Seed the cursor position from the current mouse location so the
        // buddy doesn't flash at (0,0) before onAppear fires.
        let mouseLocation = NSEvent.mouseLocation
        let localX = mouseLocation.x - screenFrame.origin.x
        let localY = screenFrame.height - (mouseLocation.y - screenFrame.origin.y)
        _cursorPosition = State(initialValue: CGPoint(x: localX + 35, y: localY + 25))
        _isCursorOnThisScreen = State(initialValue: screenFrame.contains(mouseLocation))
    }
    @State private var timer: Timer?
    @State private var characterEffectsTimer: Timer?
    @State private var blinkTimer: Timer?
    @State private var welcomeText: String = ""
    @State private var showWelcome: Bool = true
    @State private var bubbleSize: CGSize = .zero
    @State private var bubbleOpacity: Double = 1.0
    @State private var cursorOpacity: Double = 0.0

    // MARK: - Silent Input State
    @FocusState private var isSilentInputFocused: Bool

    // MARK: - Buddy Navigation State

    /// The buddy's current behavioral mode (following cursor, navigating, or pointing).
    @State private var buddyNavigationMode: BuddyNavigationMode = .followingCursor

    /// The rotation angle of the triangle in degrees. Default is -35° (cursor-like).
    /// Changes to face the direction of travel when navigating to a target.
    @State private var triangleRotationDegrees: Double = -35.0

    /// Speech bubble text shown when pointing at a detected element.
    @State private var navigationBubbleText: String = ""
    @State private var navigationBubbleOpacity: Double = 0.0
    @State private var navigationBubbleSize: CGSize = .zero

    /// The cursor position at the moment navigation started, used to detect
    /// if the user moves the cursor enough to cancel the navigation.
    @State private var cursorPositionWhenNavigationStarted: CGPoint = .zero

    /// Timer driving the frame-by-frame bezier arc flight animation.
    /// Invalidated when the flight completes, is canceled, or the view disappears.
    @State private var navigationAnimationTimer: Timer?

    /// Scale factor applied to the buddy triangle during flight. Grows to ~1.3x
    /// at the midpoint of the arc and shrinks back to 1.0x on landing, creating
    /// an energetic "swooping" feel.
    @State private var buddyFlightScale: CGFloat = 1.0

    /// Scale factor for the navigation speech bubble's pop-in entrance.
    /// Starts at 0.5 and springs to 1.0 when the first character appears.
    @State private var navigationBubbleScale: CGFloat = 1.0

    /// True when the buddy is flying BACK to the cursor after pointing.
    /// Only during the return flight can cursor movement cancel the animation.
    @State private var isReturningToCursor: Bool = false

    // MARK: - Buddy Character Animation State

    /// Continuous rotation angle of the buddy cloud (0-360 degrees).
    @State private var buddyRotation: Double = 0.0
    /// Controls eye blinking (0 = open, 1 = closed).
    @State private var blinkFactor: CGFloat = 0.0

    // MARK: - Idle Personality State

    /// The last recorded mouse location to detect inactivity.
    @State private var lastMouseLocation: CGPoint = .zero
    /// The timestamp of the last mouse movement.
    @State private var lastMouseMovementDate: Date = Date()
    /// True when the buddy is currently wandering the screen independently.
    @State private var isIdleWandering: Bool = false
    /// The timestamp of when the current wandering session started.
    @State private var idleWanderStartDate: Date? = nil
    /// Prevents a completed/cancelled idle session from immediately
    /// re-starting while the mouse remains untouched.
    @State private var hasMouseMovedSinceLastIdleWanderingSession: Bool = true
    /// Phrase queue generated once per idle wandering session.
    @State private var idleWanderingSessionPhrases: [String] = []
    @State private var idleWanderingPhraseIndex: Int = 0
    @State private var isGeneratingIdleWanderingSessionPhrases: Bool = false

    // MARK: - Character Animation Secondary Effects

    /// Pulse scale factor used during the listening state.
    @State private var buddyPulseScale: CGFloat = 1.0
    /// Random offset used to create a "vibrating" effect during processing.
    @State private var buddyVibrateOffset: CGSize = .zero

    // MARK: - Onboarding Video Layout

    private let onboardingVideoPlayerWidth: CGFloat = 330
    private let onboardingVideoPlayerHeight: CGFloat = 186

    private let fullWelcomeMessage = "hey! i'm gerer buddy"

    private let navigationPointerPhrases = [
        "right here!",
        "this one!",
        "over here!",
        "click this!",
        "here it is!",
        "found it!"
    ]

    var body: some View {
        ZStack {
            // Nearly transparent background (helps with compositing)
            Color.black.opacity(0.001)

            // Welcome speech bubble (first launch only)
            if isCursorOnThisScreen && showWelcome && !welcomeText.isEmpty {
                Text(welcomeText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorPurple)
                            .shadow(color: DS.Colors.overlayCursorPurple.opacity(0.5), radius: 6, x: 0, y: 0)
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: SizePreferenceKey.self, value: geo.size)
                        }
                    )
                    .opacity(bubbleOpacity)
                    .position(x: cursorPosition.x + 10 + (bubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .animation(.easeOut(duration: 0.5), value: bubbleOpacity)
                    .onPreferenceChange(SizePreferenceKey.self) { newSize in
                        bubbleSize = newSize
                    }
            }

            // Onboarding video — always in the view tree so opacity animation works
            // reliably. When no player exists or opacity is 0, nothing is visible.
            // allowsHitTesting(false) prevents it from intercepting clicks.
            OnboardingVideoPlayerView(player: companionManager.onboardingVideoPlayer)
                .frame(width: onboardingVideoPlayerWidth, height: onboardingVideoPlayerHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: Color.black.opacity(0.4 * companionManager.onboardingVideoOpacity), radius: 12, x: 0, y: 6)
                .opacity(isCursorOnThisScreen ? companionManager.onboardingVideoOpacity : 0)
                .position(
                    x: cursorPosition.x + 10 + (onboardingVideoPlayerWidth / 2),
                    y: cursorPosition.y + 18 + (onboardingVideoPlayerHeight / 2)
                )
                .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                .animation(.easeInOut(duration: 2.0), value: companionManager.onboardingVideoOpacity)
                .allowsHitTesting(false)

            // Onboarding prompt — "press control + option and say hi" streamed after video ends
            if isCursorOnThisScreen && companionManager.showOnboardingPrompt && !companionManager.onboardingPromptText.isEmpty {
                Text(companionManager.onboardingPromptText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorPurple)
                            .shadow(color: DS.Colors.overlayCursorPurple.opacity(0.5), radius: 6, x: 0, y: 0)
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: SizePreferenceKey.self, value: geo.size)
                        }
                    )
                    .opacity(companionManager.onboardingPromptOpacity)
                    .position(x: cursorPosition.x + 10 + (bubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .animation(.easeOut(duration: 0.4), value: companionManager.onboardingPromptOpacity)
                    .onPreferenceChange(SizePreferenceKey.self) { newSize in
                        bubbleSize = newSize
                    }
            }

            // Navigation pointer bubble — shown when buddy arrives at a detected element.
            // Pops in with a scale-bounce (0.5x → 1.0x spring) and a bright initial
            // glow that settles, creating a "materializing" effect.
            if buddyNavigationMode == .pointingAtTarget && !navigationBubbleText.isEmpty {
                Text(navigationBubbleText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorPurple)
                            .shadow(
                                color: DS.Colors.overlayCursorPurple.opacity(0.5 + (1.0 - navigationBubbleScale) * 1.0),
                                radius: 6 + (1.0 - navigationBubbleScale) * 16,
                                x: 0, y: 0
                            )
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: NavigationBubbleSizePreferenceKey.self, value: geo.size)
                        }
                    )
                    .scaleEffect(navigationBubbleScale)
                    .opacity(navigationBubbleOpacity)
                    .position(x: cursorPosition.x + 10 + (navigationBubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .animation(.spring(response: 0.4, dampingFraction: 0.6), value: navigationBubbleScale)
                    .animation(.easeOut(duration: 0.5), value: navigationBubbleOpacity)
                    .onPreferenceChange(NavigationBubbleSizePreferenceKey.self) { newSize in
                        navigationBubbleSize = newSize
                    }
            }

            // Blue triangle cursor — shown when idle or while TTS is playing (responding).
            // All three states (triangle, waveform, spinner) stay in the view tree
            // permanently and cross-fade via opacity so SwiftUI doesn't remove/re-insert
            // them (which caused a visible cursor "pop").
            //
            // During cursor following: fast spring animation for snappy tracking.
            // During navigation: NO implicit animation — the frame-by-frame bezier
            // timer controls position directly at 60fps for a smooth arc flight.
            // SILENT INPUT: Show on all screens if active
            if companionManager.voiceState == .silentInput {
                silentInputSection
                    .position(cursorPosition)
            } else if isCursorOnThisScreen {
                // MARK: - Main Buddy View
                ZStack {
                    buddyVisuals
                }
                .position(cursorPosition)
                .animation(
                    buddyNavigationMode == .followingCursor
                        ? .spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0)
                        : nil,
                    value: cursorPosition
                )
                .animation(.easeIn(duration: 0.25), value: companionManager.voiceState)
            }

            if let activeAgentTask = companionManager.activeAgentTask,
               companionManager.voiceState != .silentInput,
               isCursorOnThisScreen {
                WorkerBuddyView(task: activeAgentTask)
                    .position(workerBuddyPosition)
                    .transition(.scale(scale: 0.82).combined(with: .opacity))
                    .animation(.spring(response: 0.28, dampingFraction: 0.72), value: activeAgentTask)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .ignoresSafeArea()
        .onAppear {
            // Set initial cursor position immediately before starting animation
            let mouseLocation = NSEvent.mouseLocation
            isCursorOnThisScreen = screenFrame.contains(mouseLocation)

            let swiftUIPosition = convertScreenPointToSwiftUICoordinates(mouseLocation)
            self.cursorPosition = CGPoint(x: swiftUIPosition.x + 35, y: swiftUIPosition.y + 25)

            startTrackingCursor()

            // Only show welcome message on first appearance (app start)
            // and only if the cursor starts on this screen
            if isFirstAppearance && isCursorOnThisScreen {
                withAnimation(.easeIn(duration: 2.0)) {
                    self.cursorOpacity = 1.0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.bubbleOpacity = 0.0
                    startWelcomeAnimation()
                }
            } else {
                self.cursorOpacity = 1.0
            }

            // Start the cloud buddy's character animations
            startBuddyAnimations()
        }
        .onDisappear {
            timer?.invalidate()
            navigationAnimationTimer?.invalidate()
            characterEffectsTimer?.invalidate()
            blinkTimer?.invalidate()
            timer = nil
            navigationAnimationTimer = nil
            characterEffectsTimer = nil
            blinkTimer = nil
            companionManager.tearDownOnboardingVideo()
        }
        .onChange(of: companionManager.detectedElementScreenLocation) { newLocation in
            // When a UI element location is detected, navigate the buddy to
            // that position so it points at the element.
            guard let screenLocation = newLocation,
                  let displayFrame = companionManager.detectedElementDisplayFrame else {
                return
            }

            // Only navigate if the target is on THIS screen
            guard screenFrame.contains(CGPoint(x: displayFrame.midX, y: displayFrame.midY))
                  || displayFrame == screenFrame else {
                return
            }

            startNavigatingToElement(screenLocation: screenLocation)
        }
    }

    /// Whether the buddy triangle should be visible on this screen.
    /// True when cursor is on this screen during normal following, or
    /// when navigating/pointing at a target on this screen. When another
    /// screen is navigating (detectedElementScreenLocation is set but this
    /// screen isn't the one animating), hide the cursor so only one buddy
    /// is ever visible at a time.
    private var buddyIsVisibleOnThisScreen: Bool {
        switch buddyNavigationMode {
        case .followingCursor:
            // If another screen's GererBuddyCursorView is navigating to an element,
            // hide the cursor on this screen to prevent a duplicate buddy
            if companionManager.detectedElementScreenLocation != nil {
                return false
            }
            return isCursorOnThisScreen
        case .navigatingToTarget, .pointingAtTarget:
            return true
        }
    }

    // MARK: - Cursor Tracking

    private func startTrackingCursor() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { _ in
            let mouseLocation = NSEvent.mouseLocation
            let cursorIsCurrentlyOnThisScreen = self.screenFrame.contains(mouseLocation)
            if self.isCursorOnThisScreen != cursorIsCurrentlyOnThisScreen {
                self.isCursorOnThisScreen = cursorIsCurrentlyOnThisScreen
            }

            // Detect mouse movement to reset idle timer
            let distanceMoved = hypot(mouseLocation.x - self.lastMouseLocation.x, mouseLocation.y - self.lastMouseLocation.y)
            if distanceMoved > 2.0 {
                self.lastMouseLocation = mouseLocation
                self.lastMouseMovementDate = Date()
                self.hasMouseMovedSinceLastIdleWanderingSession = true

                // If we were wandering because of inactivity, fly back to the user
                if self.isIdleWandering {
                    self.stopIdleWanderingAndResumeFollowing()
                }
            } else if !self.companionManager.shouldAllowIdleWandering {
                if self.isIdleWandering {
                    self.stopIdleWanderingAndResumeFollowing()
                }
                self.lastMouseMovementDate = Date()
            } else if self.isCursorOnThisScreen
                        && self.hasMouseMovedSinceLastIdleWanderingSession
                        && !self.isIdleWandering
                        && self.buddyNavigationMode == .followingCursor
                        && Date().timeIntervalSince(self.lastMouseMovementDate) > 30.0 {
                // 30 seconds of inactivity: start wandering!
                self.startIdleWandering()
            }

            // During forward flight or pointing, the buddy is NOT interrupted by
            // mouse movement — it completes its full animation and return flight.
            // Only during the RETURN flight do we allow cursor movement to cancel
            // (so the buddy snaps to following if the user moves while it's flying back).
            if self.buddyNavigationMode == .navigatingToTarget && self.isReturningToCursor {
                let currentMouseInSwiftUI = self.convertScreenPointToSwiftUICoordinates(mouseLocation)
                let distanceFromNavigationStart = hypot(
                    currentMouseInSwiftUI.x - self.cursorPositionWhenNavigationStarted.x,
                    currentMouseInSwiftUI.y - self.cursorPositionWhenNavigationStarted.y
                )
                if distanceFromNavigationStart > 100 {
                    cancelNavigationAndResumeFollowing()
                }
                return
            }

            // During forward navigation or pointing, just skip cursor tracking
            if self.buddyNavigationMode != .followingCursor {
                return
            }

            // Normal cursor following
            let swiftUIPosition = self.convertScreenPointToSwiftUICoordinates(mouseLocation)
            let buddyX = swiftUIPosition.x + 35
            let buddyY = swiftUIPosition.y + 25
            let nextCursorPosition = CGPoint(x: buddyX, y: buddyY)
            if hypot(nextCursorPosition.x - self.cursorPosition.x, nextCursorPosition.y - self.cursorPosition.y) > 0.5 {
                self.cursorPosition = nextCursorPosition
            }
        }
    }

    /// Converts a macOS screen point (AppKit, bottom-left origin) to SwiftUI
    /// coordinates (top-left origin) relative to this screen's overlay window.
    private func convertScreenPointToSwiftUICoordinates(_ screenPoint: CGPoint) -> CGPoint {
        let x = screenPoint.x - screenFrame.origin.x
        let y = (screenFrame.origin.y + screenFrame.height) - screenPoint.y
        return CGPoint(x: x, y: y)
    }

    // MARK: - Element Navigation

    /// Starts animating the buddy toward a detected UI element location.
    private func startNavigatingToElement(screenLocation: CGPoint) {
        // Don't interrupt welcome animation
        guard !showWelcome || welcomeText.isEmpty else { return }

        // Convert the AppKit screen location to SwiftUI coordinates for this screen
        let targetInSwiftUI = convertScreenPointToSwiftUICoordinates(screenLocation)

        // Offset the target so the buddy sits beside the element rather than
        // directly on top of it — 8px to the right, 12px below.
        let offsetTarget = CGPoint(
            x: targetInSwiftUI.x + 8,
            y: targetInSwiftUI.y + 12
        )

        // Clamp target to screen bounds with padding
        let clampedTarget = CGPoint(
            x: max(20, min(offsetTarget.x, screenFrame.width - 20)),
            y: max(20, min(offsetTarget.y, screenFrame.height - 20))
        )

        // Record the current cursor position so we can detect if the user
        // moves the mouse enough to cancel the return flight
        let mouseLocation = NSEvent.mouseLocation
        cursorPositionWhenNavigationStarted = convertScreenPointToSwiftUICoordinates(mouseLocation)

        // Enter navigation mode — stop cursor following
        buddyNavigationMode = .navigatingToTarget
        isReturningToCursor = false

        animateBezierFlightArc(to: clampedTarget) {
            guard self.buddyNavigationMode == .navigatingToTarget else { return }
            self.startPointingAtElement()
        }
    }

    /// Animates the buddy along a quadratic bezier arc from its current position
    /// to the specified destination. The triangle rotates to face its direction
    /// of travel (tangent to the curve) each frame, scales up at the midpoint
    /// for a "swooping" feel, and the glow intensifies during flight.
    private func animateBezierFlightArc(
        to destination: CGPoint,
        onComplete: @escaping () -> Void
    ) {
        navigationAnimationTimer?.invalidate()

        let startPosition = cursorPosition
        let endPosition = destination

        let deltaX = endPosition.x - startPosition.x
        let deltaY = endPosition.y - startPosition.y
        let distance = hypot(deltaX, deltaY)

        // Flight duration scales with distance: short hops are quick, long
        // flights are more dramatic. Clamped to 0.6s–1.4s.
        let flightDurationSeconds = min(max(distance / 800.0, 0.6), 1.4)
        let frameInterval: Double = 1.0 / 60.0
        let totalFrames = Int(flightDurationSeconds / frameInterval)
        var currentFrame = 0

        // Control point for the quadratic bezier arc. Offset the midpoint
        // upward (negative Y in SwiftUI) so the buddy flies in a parabolic arc.
        let midPoint = CGPoint(
            x: (startPosition.x + endPosition.x) / 2.0,
            y: (startPosition.y + endPosition.y) / 2.0
        )
        let arcHeight = min(distance * 0.2, 80.0)
        let controlPoint = CGPoint(x: midPoint.x, y: midPoint.y - arcHeight)

        navigationAnimationTimer = Timer.scheduledTimer(withTimeInterval: frameInterval, repeats: true) { _ in
            currentFrame += 1

            if currentFrame > totalFrames {
                self.navigationAnimationTimer?.invalidate()
                self.navigationAnimationTimer = nil
                self.cursorPosition = endPosition
                self.buddyFlightScale = 1.0
                onComplete()
                return
            }

            // Linear progress 0→1 over the flight duration
            let linearProgress = Double(currentFrame) / Double(totalFrames)

            // Smoothstep easeInOut: 3t² - 2t³ (Hermite interpolation)
            let t = linearProgress * linearProgress * (3.0 - 2.0 * linearProgress)

            // Quadratic bezier: B(t) = (1-t)²·P0 + 2(1-t)t·P1 + t²·P2
            let oneMinusT = 1.0 - t
            let bezierX = oneMinusT * oneMinusT * startPosition.x
                        + 2.0 * oneMinusT * t * controlPoint.x
                        + t * t * endPosition.x
            let bezierY = oneMinusT * oneMinusT * startPosition.y
                        + 2.0 * oneMinusT * t * controlPoint.y
                        + t * t * endPosition.y

            self.cursorPosition = CGPoint(x: bezierX, y: bezierY)

            // Rotation: face the direction of travel by computing the tangent
            // to the bezier curve. B'(t) = 2(1-t)(P1-P0) + 2t(P2-P1)
            let tangentX = 2.0 * oneMinusT * (controlPoint.x - startPosition.x)
                         + 2.0 * t * (endPosition.x - controlPoint.x)
            let tangentY = 2.0 * oneMinusT * (controlPoint.y - startPosition.y)
                         + 2.0 * t * (endPosition.y - controlPoint.y)
            // +90° offset because the triangle's "tip" points up at 0° rotation,
            // and atan2 returns 0° for rightward movement
            self.triangleRotationDegrees = atan2(tangentY, tangentX) * (180.0 / .pi) + 90.0

            // Scale pulse: sin curve peaks at midpoint of the flight.
            // Buddy grows to ~1.3x at the apex, then shrinks back to 1.0x on landing.
            let scalePulse = sin(linearProgress * .pi)
            self.buddyFlightScale = 1.0 + scalePulse * 0.3
        }
    }

    /// Transitions to pointing mode — shows a speech bubble with a bouncy
    /// scale-in entrance and variable-speed character streaming.
    private func startPointingAtElement() {
        buddyNavigationMode = .pointingAtTarget

        // Rotate back to default pointer angle now that we've arrived
        triangleRotationDegrees = -35.0

        // Reset navigation bubble state — start small for the scale-bounce entrance
        navigationBubbleText = ""
        navigationBubbleOpacity = 1.0
        navigationBubbleSize = .zero
        navigationBubbleScale = 0.5

        // Use custom bubble text from the companion manager (e.g. onboarding demo)
        // if available, otherwise fall back to a random pointer phrase
        let pointerPhrase = companionManager.detectedElementBubbleText
            ?? navigationPointerPhrases.randomElement()
            ?? "right here!"

        streamNavigationBubbleCharacter(phrase: pointerPhrase, characterIndex: 0) {
            // All characters streamed — hold for 3 seconds, then fly back
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                guard self.buddyNavigationMode == .pointingAtTarget else { return }
                self.navigationBubbleOpacity = 0.0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard self.buddyNavigationMode == .pointingAtTarget else { return }
                    self.startFlyingBackToCursor()
                }
            }
        }
    }

    /// Streams the navigation bubble text one character at a time with variable
    /// delays (30–60ms) for a natural "speaking" rhythm.
    private func streamNavigationBubbleCharacter(
        phrase: String,
        characterIndex: Int,
        onComplete: @escaping () -> Void
    ) {
        guard buddyNavigationMode == .pointingAtTarget else { return }
        guard characterIndex < phrase.count else {
            onComplete()
            return
        }

        let charIndex = phrase.index(phrase.startIndex, offsetBy: characterIndex)
        navigationBubbleText.append(phrase[charIndex])

        // On the first character, trigger the scale-bounce entrance
        if characterIndex == 0 {
            navigationBubbleScale = 1.0
        }

        let characterDelay = Double.random(in: 0.03...0.06)
        DispatchQueue.main.asyncAfter(deadline: .now() + characterDelay) {
            self.streamNavigationBubbleCharacter(
                phrase: phrase,
                characterIndex: characterIndex + 1,
                onComplete: onComplete
            )
        }
    }

    /// Flies the buddy back to the current cursor position after pointing is done.
    private func startFlyingBackToCursor() {
        let mouseLocation = NSEvent.mouseLocation
        let cursorInSwiftUI = convertScreenPointToSwiftUICoordinates(mouseLocation)
        let cursorWithTrackingOffset = CGPoint(x: cursorInSwiftUI.x + 35, y: cursorInSwiftUI.y + 25)

        cursorPositionWhenNavigationStarted = cursorInSwiftUI

        buddyNavigationMode = .navigatingToTarget
        isReturningToCursor = true

        animateBezierFlightArc(to: cursorWithTrackingOffset) {
            self.finishNavigationAndResumeFollowing()
        }
    }

    /// Cancels an in-progress navigation because the user moved the cursor.
    private func cancelNavigationAndResumeFollowing() {
        navigationAnimationTimer?.invalidate()
        navigationAnimationTimer = nil
        navigationBubbleText = ""
        navigationBubbleOpacity = 0.0
        navigationBubbleScale = 1.0
        buddyFlightScale = 1.0
        finishNavigationAndResumeFollowing()
    }

    /// Returns the buddy to normal cursor-following mode after navigation completes.
    private func finishNavigationAndResumeFollowing() {
        navigationAnimationTimer?.invalidate()
        navigationAnimationTimer = nil
        buddyNavigationMode = .followingCursor
        isReturningToCursor = false
        triangleRotationDegrees = -35.0
        buddyFlightScale = 1.0
        navigationBubbleText = ""
        navigationBubbleOpacity = 0.0
        navigationBubbleScale = 1.0
        companionManager.clearDetectedElementLocation()
    }

    // MARK: - Buddy Character Animation Logic

    /// Pick a random spot on the screen and a fun message to show while the user is away.
    private func startIdleWandering() {
        // Ensure we aren't already busy with something else
        guard buddyNavigationMode == .followingCursor else { return }
        guard companionManager.shouldAllowIdleWandering else { return }

        // Track when this wandering session started. It stays the same
        // session until real mouse movement interrupts it.
        if idleWanderStartDate == nil {
            idleWanderStartDate = Date()
            hasMouseMovedSinceLastIdleWanderingSession = false
            prepareIdleWanderingSessionPhrases()
        }

        self.isIdleWandering = true
        self.buddyNavigationMode = .navigatingToTarget

        // Pick a random point on this screen, avoiding the very edges
        let edgePadding: CGFloat = 120
        let randomX = CGFloat.random(in: edgePadding...(screenFrame.width - edgePadding))
        let randomY = CGFloat.random(in: edgePadding...(screenFrame.height - edgePadding))
        let destination = CGPoint(x: randomX, y: randomY)

        animateBezierFlightArc(to: destination) {
            self.buddyNavigationMode = .pointingAtTarget
            self.navigationBubbleText = ""
            self.navigationBubbleOpacity = 0.0
            self.navigationBubbleScale = 0.5

            self.showIdleWanderingBubble(phrase: self.nextIdleWanderingPhrase())

            // Hold each idle position for 30 seconds before choosing a new
            // position in the same wandering session. A new session only
            // starts after actual mouse movement re-arms the idle timer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 30.0) {
                if self.isIdleWandering && !self.companionManager.shouldAllowIdleWandering {
                    self.stopIdleWanderingAndResumeFollowing()
                    return
                }

                if self.isIdleWandering && self.buddyNavigationMode == .pointingAtTarget {
                    withAnimation(.easeOut(duration: 0.5)) {
                        self.navigationBubbleOpacity = 0.0
                    }

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if self.isIdleWandering {
                            // Reset to following mode before choosing the next
                            // idle destination; otherwise startIdleWandering's
                            // busy guard sees pointingAtTarget and leaves the
                            // buddy parked at the old idle spot.
                            self.buddyNavigationMode = .followingCursor
                            self.navigationBubbleText = ""
                            self.navigationBubbleScale = 1.0
                            self.startIdleWandering()
                        }
                    }
                }
            }
        }
    }

    private func prepareIdleWanderingSessionPhrases() {
        idleWanderingPhraseIndex = 0

        if companionManager.isScreenAwareWanderingEnabled {
            idleWanderingSessionPhrases = []
            guard !isGeneratingIdleWanderingSessionPhrases else { return }
            isGeneratingIdleWanderingSessionPhrases = true
            Task { @MainActor in
                let phrases = await companionManager.generateScreenAwareWanderingPhrases(count: 5)
                isGeneratingIdleWanderingSessionPhrases = false
                guard isIdleWandering else { return }
                idleWanderingSessionPhrases = phrases.isEmpty ? ["I'm looking at what's on screen."] : phrases
            }
        } else {
            idleWanderingSessionPhrases = Array(companionManager.personalityPhrases.shuffled().prefix(6))
            if idleWanderingSessionPhrases.isEmpty {
                idleWanderingSessionPhrases = ["Just lookin' around..."]
            }
        }
    }

    private func nextIdleWanderingPhrase() -> String {
        if idleWanderingSessionPhrases.isEmpty {
            return companionManager.isScreenAwareWanderingEnabled
                ? "I'm taking in what's on screen."
                : "Just lookin' around..."
        }

        let phrase = idleWanderingSessionPhrases[idleWanderingPhraseIndex % idleWanderingSessionPhrases.count]
        idleWanderingPhraseIndex += 1
        return phrase
    }

    private func showIdleWanderingBubble(phrase: String) {
        navigationBubbleText = phrase
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            navigationBubbleOpacity = 1.0
            navigationBubbleScale = 1.0
        }
    }

    /// Cancels wandering and flies the buddy back to the current mouse position.
    private func stopIdleWanderingAndResumeFollowing() {
        self.isIdleWandering = false
        self.idleWanderStartDate = nil // Reset timeout
        self.idleWanderingSessionPhrases = []
        self.idleWanderingPhraseIndex = 0
        self.isGeneratingIdleWanderingSessionPhrases = false
        self.navigationAnimationTimer?.invalidate()
        self.navigationAnimationTimer = nil

        withAnimation(.easeOut(duration: 0.3)) {
            self.navigationBubbleOpacity = 0.0
        }

        // Initiate a return flight to where the cursor is NOW
        let mouseLocation = NSEvent.mouseLocation
        guard screenFrame.contains(mouseLocation) else {
            finishNavigationAndResumeFollowing()
            return
        }

        let destination = convertScreenPointToSwiftUICoordinates(mouseLocation)
        let buddyDest = CGPoint(x: destination.x + 35, y: destination.y + 25)

        self.isReturningToCursor = true
        animateBezierFlightArc(to: buddyDest) {
            self.finishNavigationAndResumeFollowing()
        }
    }

    /// Starts the continuous rotation and random periodic blinking.
    private func startBuddyAnimations() {
        characterEffectsTimer?.invalidate()
        blinkTimer?.invalidate()

        // Drive rotation from the same durable timer as the secondary
        // effects. A repeatForever SwiftUI animation can be interrupted
        // when the overlay switches modes; timer-driven rotation keeps the
        // body moving across wandering, pointing, and response transitions.
        characterEffectsTimer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
            self.buddyRotation = (self.buddyRotation + 0.48).truncatingRemainder(dividingBy: 360.0)

            let voiceState = companionManager.voiceState

            if voiceState == .listening {
                let pulse = sin(Date().timeIntervalSince1970 * 4.0)
                self.buddyPulseScale = 1.0 + pulse * 0.08
            } else if self.buddyPulseScale != 1.0 {
                self.buddyPulseScale = 1.0
            }

            if voiceState == .processing {
                let randomX = CGFloat.random(in: -1.2...1.2)
                let randomY = CGFloat.random(in: -1.2...1.2)
                self.buddyVibrateOffset = CGSize(width: randomX, height: randomY)
            } else if self.buddyVibrateOffset != .zero {
                self.buddyVibrateOffset = .zero
            }
        }
        RunLoop.main.add(characterEffectsTimer!, forMode: .common)

        blinkTimer = Timer(timeInterval: 5.0, repeats: true) { _ in
            // Blink during normal following and idle wandering. Skip only
            // deliberate element-navigation/pointing so the focused
            // "look here" animation stays crisp.
            guard buddyNavigationMode == .followingCursor || isIdleWandering else { return }

            withAnimation(.easeIn(duration: 0.1)) {
                blinkFactor = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.easeOut(duration: 0.12)) {
                    blinkFactor = 0.0
                }
            }
        }
        RunLoop.main.add(blinkTimer!, forMode: .common)
    }

    // MARK: - Welcome Animation

    private func startWelcomeAnimation() {
        withAnimation(.easeIn(duration: 0.4)) {
            self.bubbleOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < self.fullWelcomeMessage.count else {
                timer.invalidate()
                // Hold the text for 2 seconds, then fade it out
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.bubbleOpacity = 0.0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    self.showWelcome = false
                    // Start the onboarding video right after the welcome text disappears
                    self.companionManager.setupOnboardingVideo()
                }
                return
            }

            let index = self.fullWelcomeMessage.index(self.fullWelcomeMessage.startIndex, offsetBy: currentIndex)
            self.welcomeText.append(self.fullWelcomeMessage[index])
            currentIndex += 1
        }
    }

    // MARK: - Silent Input View

    private var silentInputSection: some View {
        HStack(spacing: 0) {
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .padding(.leading, 12)

            TextField("Ask Gerer Buddy...", text: $companionManager.silentInputText)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.white)
                .focused($isSilentInputFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(width: 250)
                .onSubmit {
                    submitSilentInput()
                }
                .onExitCommand {
                    closeSilentInput()
                }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.8))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(DS.Colors.overlayCursorPurple.opacity(0.5), lineWidth: 1)
            }
            .shadow(color: DS.Colors.overlayCursorPurple.opacity(0.3), radius: 15, x: 0, y: 0)
        )
        .onTapGesture {
            isSilentInputFocused = true
        }
        .transition(.asymmetric(
            insertion: .scale(scale: 0.8).combined(with: .opacity),
            removal: .scale(scale: 0.9).combined(with: .opacity)
        ))
        .onAppear {
            // Short delay to ensure window focus has propagated
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                if isCursorOnThisScreen {
                    NSApp.activate(ignoringOtherApps: true)
                    isSilentInputFocused = true
                }
            }
        }
    }

    private func submitSilentInput() {
        let text = companionManager.silentInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            companionManager.sendTextPrompt(text)
        }

        closeSilentInput()
    }

    private func closeSilentInput() {
        isSilentInputFocused = false
        // companionManager.silentInputText is cleared in cancelSilentInput()

        // Return window focus
        if let window = NSApp.windows.first(where: { $0.frame == screenFrame }) as? OverlayWindow {
            window.allowKey = false
            window.resignKey()
        }

        companionManager.cancelSilentInput()
    }

    private var buddyVisuals: some View {
        ZStack {
            // Body — rotates continuously + flight tilt
            Image("BuddyCursorBodyIdle")
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
                .rotationEffect(.degrees(buddyRotation))
                .rotationEffect(.degrees(triangleRotationDegrees * 0.5))

            // Eyes — stay fixed upright but blink
            Image("BuddyCursorEyes")
                .resizable()
                .interpolation(.high)
                .frame(width: 14, height: 11)
                .offset(x: -2, y: -2.5)
                .scaleEffect(y: 1.0 - blinkFactor, anchor: .center)
        }
        .scaleEffect(buddyFlightScale)
        .scaleEffect(buddyPulseScale) // Pulse during listening
        .offset(buddyVibrateOffset)  // Vibrate during processing
        .shadow(color: DS.Colors.overlayCursorPurple.opacity(0.4), radius: 8 + (buddyFlightScale - 1.0) * 10, x: 0, y: 0)
        .opacity(buddyIsVisibleOnThisScreen ? cursorOpacity : 0)
        .animation(.easeInOut(duration: 0.3), value: triangleRotationDegrees)
    }

    private var workerBuddyPosition: CGPoint {
        return CGPoint(
            x: max(screenFrame.width - 156, 156),
            y: min(max(cursorPosition.y + 8, 82), screenFrame.height - 82)
        )
    }
}

private struct WorkerBuddyView: View {
    let task: BuddyAgentTask
    @State private var rotationDegrees: Double = 0

    private var statusColor: Color {
        switch task.state {
        case .planning, .running:
            return DS.Colors.overlayCursorPurple
        case .completed:
            return Color.green
        case .failed:
            return Color.orange
        case .cancelled:
            return DS.Colors.textTertiary
        }
    }

    private var statusIconName: String {
        switch task.state {
        case .planning:
            return "sparkles"
        case .running:
            return "arrow.triangle.2.circlepath"
        case .completed:
            return "checkmark"
        case .failed:
            return "exclamationmark"
        case .cancelled:
            return "xmark"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    Image("BuddyCursorBodyIdle")
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 30, height: 30)
                        .rotationEffect(.degrees(rotationDegrees))

                    Image("BuddyCursorEyes")
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 13, height: 10)
                        .offset(x: -2, y: -2)
                }
                .shadow(color: DS.Colors.overlayCursorPurple.opacity(0.32), radius: 8, x: 0, y: 0)

                Image(systemName: statusIconName)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(statusColor))
                    .offset(x: 4, y: -4)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Text(task.statusText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                    .lineLimit(2)

                if task.state == .planning || task.state == .running {
                    Text("Step \(max(task.stepIndex, 1))/\(task.maxStepCount)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(DS.Colors.textTertiary)
                }

                if let latestTimelineEntry = task.timeline.last {
                    Text(latestTimelineEntry.message)
                        .font(.system(size: 9, weight: .regular))
                        .foregroundColor(DS.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 190, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.72))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(statusColor.opacity(0.35), lineWidth: 1)
                )
        )
        .onAppear {
            if task.state == .planning || task.state == .running {
                withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) {
                    rotationDegrees = 360
                }
            }
        }
        .onChange(of: task.state) { newState in
            if newState == .planning || newState == .running {
                withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) {
                    rotationDegrees = 360
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    rotationDegrees = 0
                }
            }
        }
    }
}



// Manager for overlay windows — creates one per screen so the cursor
// buddy seamlessly follows the cursor across multiple monitors.
@MainActor
class OverlayWindowManager {
    private var overlayWindows: [OverlayWindow] = []
    var hasShownOverlayBefore = false

    func showOverlay(onScreens screens: [NSScreen], companionManager: CompanionManager) {
        // Hide any existing overlays
        hideOverlay()

        // Track if this is the first time showing overlay (welcome message)
        let isFirstAppearance = !hasShownOverlayBefore
        hasShownOverlayBefore = true

        // Create one overlay window per screen
        for screen in screens {
            let window = OverlayWindow(screen: screen)

            let contentView = GererBuddyCursorView(
                screenFrame: screen.frame,
                isFirstAppearance: isFirstAppearance,
                companionManager: companionManager
            )

            let hostingView = NSHostingView(rootView: contentView)
            hostingView.frame = screen.frame
            window.contentView = hostingView

            overlayWindows.append(window)
            window.orderFrontRegardless()
        }
    }

    func hideOverlay() {
        for window in overlayWindows {
            window.orderOut(nil)
            window.contentView = nil
        }
        overlayWindows.removeAll()
    }

    /// Fades out overlay windows over `duration` seconds, then removes them.
    func fadeOutAndHideOverlay(duration: TimeInterval = 0.4) {
        let windowsToFade = overlayWindows
        overlayWindows.removeAll()

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for window in windowsToFade {
                window.animator().alphaValue = 0
            }
        }, completionHandler: {
            for window in windowsToFade {
                window.orderOut(nil)
                window.contentView = nil
            }
        })
    }

    func isShowingOverlay() -> Bool {
        return !overlayWindows.isEmpty
    }

    func focusWindow(onScreen screen: NSScreen) {
        for window in overlayWindows {
            if window.frame == screen.frame {
                window.allowKey = true
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
            } else {
                window.allowKey = false
            }
        }
    }
}

// MARK: - Onboarding Video Player

/// NSViewRepresentable wrapping an AVPlayerLayer so HLS video plays
/// inside SwiftUI. Uses a custom NSView subclass to keep the player
/// layer sized to the view's bounds automatically.
private struct OnboardingVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerNSView {
        let view = AVPlayerNSView()
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerNSView, context: Context) {
        nsView.player = player
    }
}

private class AVPlayerNSView: NSView {
    var player: AVPlayer? {
        didSet { playerLayer.player = player }
    }

    private let playerLayer = AVPlayerLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }
}
