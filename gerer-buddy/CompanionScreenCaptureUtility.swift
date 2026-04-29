//
//  CompanionScreenCaptureUtility.swift
//  gerer-buddy
//
//  Standalone screenshot capture for the companion voice flow.
//  Decoupled from the legacy ScreenshotManager so the companion mode
//  can capture screenshots independently without session state.
//

import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CompanionScreenCapture {
    let imageData: Data
    let label: String
    let isCursorScreen: Bool
    let displayWidthInPoints: Int
    let displayHeightInPoints: Int
    let displayFrame: CGRect
    let screenshotWidth: Int
    let screenshotHeight: Int
    let cgDisplayFrame: CGRect
    let displayID: CGDirectDisplayID
}

@MainActor
enum CompanionScreenCaptureUtility {
    private struct DisplayCaptureRequest {
        let display: SCDisplay
        let excludedWindows: [SCWindow]
        let label: String
        let isCursorScreen: Bool
        let displayWidthInPoints: Int
        let displayHeightInPoints: Int
        let displayFrame: CGRect
        let cgDisplayFrame: CGRect
        let displayID: CGDirectDisplayID
        let maxDimension: Int
    }

    /// Captures all connected displays as JPEG data, labeling each with
    /// whether the user's cursor is on that screen. This gives the AI
    /// full context across multiple monitors.
    static func captureAllScreensAsJPEG() async throws -> [CompanionScreenCapture] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        guard !content.displays.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for capture"])
        }

        let mouseLocation = NSEvent.mouseLocation

        // Exclude all windows belonging to this app so the AI sees
        // only the user's content, not our overlays or panels.
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownAppWindows = content.windows.filter { window in
            window.owningApplication?.bundleIdentifier == ownBundleIdentifier
        }

        // Build a lookup from display ID to NSScreen so we can use AppKit-coordinate
        // frames instead of CG-coordinate frames. NSEvent.mouseLocation and NSScreen.frame
        // both use AppKit coordinates (bottom-left origin), while SCDisplay.frame uses
        // Core Graphics coordinates (top-left origin). On multi-display setups, the Y
        // origins differ for secondary displays, which breaks cursor-contains checks
        // and downstream coordinate conversions.
        var nsScreenByDisplayID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                nsScreenByDisplayID[screenNumber] = screen
            }
        }

        // Sort displays so the cursor screen is always first
        let sortedDisplays = content.displays.sorted { displayA, displayB in
            let frameA = nsScreenByDisplayID[displayA.displayID]?.frame ?? displayA.frame
            let frameB = nsScreenByDisplayID[displayB.displayID]?.frame ?? displayB.frame
            let aContainsCursor = frameA.contains(mouseLocation)
            let bContainsCursor = frameB.contains(mouseLocation)
            if aContainsCursor != bContainsCursor { return aContainsCursor }
            return false
        }

        let captureRequests: [DisplayCaptureRequest] = sortedDisplays.enumerated().map { displayIndex, display in
            // Use NSScreen.frame (AppKit coordinates, bottom-left origin) so
            // displayFrame is in the same coordinate system as NSEvent.mouseLocation
            // and the overlay window's screenFrame in BlueCursorView.
            let displayFrame = nsScreenByDisplayID[display.displayID]?.frame
                ?? CGRect(x: display.frame.origin.x, y: display.frame.origin.y,
                          width: CGFloat(display.width), height: CGFloat(display.height))
            let isCursorScreen = displayFrame.contains(mouseLocation)

            // Keep screenshots high enough resolution that the model can land
            // pixel-accurate clicks. At 1280px on a 14" MacBook (3024×1964),
            // each captured pixel covers ~2.4 real pixels, which makes a small
            // model-coord error blow up into a wrong click. 2048 roughly halves
            // that error budget while keeping JPEG payloads under ~300KB at 0.8.
            let maxDimension = isCursorScreen ? 2048 : 1536
            let screenLabel: String
            if sortedDisplays.count == 1 {
                screenLabel = "user's screen (cursor is here)"
            } else if isCursorScreen {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — cursor is on this screen (primary focus)"
            } else {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — secondary screen"
            }

            return DisplayCaptureRequest(
                display: display,
                excludedWindows: ownAppWindows,
                label: screenLabel,
                isCursorScreen: isCursorScreen,
                displayWidthInPoints: Int(displayFrame.width),
                displayHeightInPoints: Int(displayFrame.height),
                displayFrame: displayFrame,
                cgDisplayFrame: display.frame,
                displayID: display.displayID,
                maxDimension: maxDimension
            )
        }

        let indexedCapturedScreens = try await withThrowingTaskGroup(
            of: (Int, CompanionScreenCapture?).self
        ) { taskGroup in
            for (requestIndex, captureRequest) in captureRequests.enumerated() {
                taskGroup.addTask {
                    let capturedScreen = try await captureDisplayAsJPEG(captureRequest)
                    return (requestIndex, capturedScreen)
                }
            }

            var results: [(Int, CompanionScreenCapture)] = []
            for try await (requestIndex, capturedScreen) in taskGroup {
                if let capturedScreen {
                    results.append((requestIndex, capturedScreen))
                }
            }
            return results
        }

        let capturedScreens = indexedCapturedScreens
            .sorted { $0.0 < $1.0 }
            .map(\.1)

        guard !capturedScreens.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to capture any screen"])
        }

        return capturedScreens
    }

    private nonisolated static func captureDisplayAsJPEG(_ captureRequest: DisplayCaptureRequest) async throws -> CompanionScreenCapture? {
        let filter = SCContentFilter(display: captureRequest.display, excludingWindows: captureRequest.excludedWindows)

        let configuration = SCStreamConfiguration()
        let display = captureRequest.display
        let maxDimension = captureRequest.maxDimension
        let aspectRatio = CGFloat(display.width) / CGFloat(display.height)
        // Don't upscale beyond the display's native pixel size — pointless
        // bytes, and the model gains nothing from interpolated pixels.
        let nativeMaxDimension = max(display.width, display.height)
        let effectiveMaxDimension = min(maxDimension, nativeMaxDimension)
        if display.width >= display.height {
            configuration.width = effectiveMaxDimension
            configuration.height = Int(CGFloat(effectiveMaxDimension) / aspectRatio)
        } else {
            configuration.height = effectiveMaxDimension
            configuration.width = Int(CGFloat(effectiveMaxDimension) * aspectRatio)
        }

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        let actualScreenshotWidth = cgImage.width
        let actualScreenshotHeight = cgImage.height

        guard let jpegData = encodeJPEG(cgImage, compressionQuality: 0.8) else {
            return nil
        }

        return CompanionScreenCapture(
            imageData: jpegData,
            label: captureRequest.label,
            isCursorScreen: captureRequest.isCursorScreen,
            displayWidthInPoints: captureRequest.displayWidthInPoints,
            displayHeightInPoints: captureRequest.displayHeightInPoints,
            displayFrame: captureRequest.displayFrame,
            screenshotWidth: actualScreenshotWidth,
            screenshotHeight: actualScreenshotHeight,
            cgDisplayFrame: captureRequest.cgDisplayFrame,
            displayID: captureRequest.displayID
        )
    }

    private nonisolated static func encodeJPEG(
        _ cgImage: CGImage,
        compressionQuality: CGFloat
    ) -> Data? {
        let imageData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            imageData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return imageData as Data
    }
}
