//
//  GererBuddyTests.swift
//  gerer-buddyTests
//
//  Created by thorfinn on 3/2/26.
//

import Testing
import CoreGraphics
import Foundation
@testable import Gerer_Buddy

struct GererBuddyTests {

    @Test func firstPermissionRequestUsesSystemPromptOnly() async throws {
        let presentationDestination = WindowPositionManager.permissionRequestPresentationDestination(
            hasPermissionNow: false,
            hasAttemptedSystemPrompt: false
        )

        #expect(presentationDestination == .systemPrompt)
    }

    @Test func repeatedPermissionRequestOpensSystemSettings() async throws {
        let presentationDestination = WindowPositionManager.permissionRequestPresentationDestination(
            hasPermissionNow: false,
            hasAttemptedSystemPrompt: true
        )

        #expect(presentationDestination == .systemSettings)
    }

    @Test func knownGrantedScreenRecordingPermissionSkipsTheGate() async throws {
        let shouldTreatPermissionAsGranted = WindowPositionManager.shouldTreatScreenRecordingPermissionAsGrantedForSessionLaunch(
            hasScreenRecordingPermissionNow: false,
            hasPreviouslyConfirmedScreenRecordingPermission: true
        )

        #expect(shouldTreatPermissionAsGranted)
    }

    @MainActor
    @Test func responseParserHandlesBrowserTagBeforeClickTag() async throws {
        let result = CompanionManager.parseResponseTags(
            from: "opening it. [BROWSER:https://example.com] [CLICK:120,240:open button:screen2] [POINT:none]"
        )

        #expect(result.spokenText == "opening it.")
        #expect(result.browserURLs == ["https://example.com"])
        #expect(result.mouseAction == "click")
        #expect(result.mouseCoordinate?.x == 120)
        #expect(result.mouseCoordinate?.y == 240)
        #expect(result.mouseScreenNumber == 2)
        #expect(result.coordinate == nil)
        #expect(result.elementLabel == "none")
    }

    @MainActor
    @Test func responseParserExtractsShellCommandWithoutSpokenTag() async throws {
        let responseText = "checking downloads. [SHELL:ls ~/Downloads]"

        #expect(CompanionManager.extractShellCommand(from: responseText) == "ls ~/Downloads")
        #expect(CompanionManager.stripShellTag(from: responseText) == "checking downloads.")
    }

    @MainActor
    @Test func requestIntentClassifierSeparatesAdviceTutorialAndWorkerTasks() async throws {
        #expect(CompanionManager.classifyRequestIntent(transcript: "how do i make this design better") == .conversationalQuestion)
        #expect(CompanionManager.classifyRequestIntent(transcript: "how do i add a cube to this scene") == .guidedTutorial)
        #expect(CompanionManager.classifyRequestIntent(transcript: "organize my Documents folder") == .backgroundSystemTask)
        #expect(CompanionManager.classifyRequestIntent(transcript: "open Slack") == .backgroundSystemTask)
        #expect(CompanionManager.classifyRequestIntent(transcript: "what is this button?") == .conversationalQuestion)
    }

    @MainActor
    @Test func tutorialParserExtractsStepPointWaitAndDirective() async throws {
        let responseText = "[TUTORIAL_STEP:1/3:first, open the add menu.] [POINT:82,24:add menu:screen1] [WAIT:5000] [CONTINUE]"
        let result = CompanionManager.parseTutorialStep(from: responseText)

        #expect(result.spokenText == "first, open the add menu.")
        #expect(result.currentStep == 1)
        #expect(result.totalSteps == 3)
        #expect(result.coordinate?.x == 82)
        #expect(result.coordinate?.y == 24)
        #expect(result.elementLabel == "add menu")
        #expect(result.screenNumber == 1)
        #expect(result.waitMillis == 5000)
        #expect(result.shouldContinue)
        #expect(!result.isDone)
    }

    @MainActor
    @Test func tutorialParserHandlesDoneWithoutPoint() async throws {
        let result = CompanionManager.parseTutorialStep(
            from: "[TUTORIAL_STEP:3/3:that's it, the cube is in the scene.] [POINT:none] [WAIT:3000] [TUTORIAL_DONE]"
        )

        #expect(result.spokenText == "that's it, the cube is in the scene.")
        #expect(result.coordinate == nil)
        #expect(result.elementLabel == "none")
        #expect(result.waitMillis == 3000)
        #expect(!result.shouldContinue)
        #expect(result.isDone)
    }

    @MainActor
    @Test func textFunctionCallMarkupParsesIntoToolCallAndStripsFromSpeech() async throws {
        let responseText = """
        adding the cube now. <xai:function_call name="execute_blender_code">
        <parameter name="code">bpy.ops.mesh.primitive_cube_add(size=2, location=(0,0,0))</parameter>
        <parameter name="user_prompt">add a cube to this scene</parameter>
        </xai:function_call>
        """

        let toolCalls = CompanionManager.extractTextFunctionCalls(from: responseText)
        #expect(toolCalls.count == 1)

        let function = toolCalls.first?["function"] as? [String: Any]
        #expect(function?["name"] as? String == "execute_blender_code")

        let argumentsString = function?["arguments"] as? String
        let argumentsData = argumentsString?.data(using: .utf8) ?? Data()
        let arguments = try JSONSerialization.jsonObject(with: argumentsData) as? [String: Any]
        #expect(arguments?["code"] as? String == "bpy.ops.mesh.primitive_cube_add(size=2, location=(0,0,0))")
        #expect(arguments?["user_prompt"] as? String == "add a cube to this scene")
        #expect(CompanionManager.stripTextFunctionCallMarkup(from: responseText) == "adding the cube now.")
    }

    @MainActor
    @Test func idleWanderingGateRequiresFullyIdleState() async throws {
        #expect(CompanionManager.shouldAllowIdleWandering(
            voiceState: .idle,
            isPanelTextInputActive: false,
            hasResponseTask: false,
            hasWorkerAgentTask: false,
            isAgentLoopRunning: false,
            isTutorialSequenceRunning: false,
            hasDetectedElement: false
        ))

        #expect(!CompanionManager.shouldAllowIdleWandering(
            voiceState: .silentInput,
            isPanelTextInputActive: false,
            hasResponseTask: false,
            hasWorkerAgentTask: false,
            isAgentLoopRunning: false,
            isTutorialSequenceRunning: false,
            hasDetectedElement: false
        ))

        #expect(!CompanionManager.shouldAllowIdleWandering(
            voiceState: .idle,
            isPanelTextInputActive: true,
            hasResponseTask: false,
            hasWorkerAgentTask: false,
            isAgentLoopRunning: false,
            isTutorialSequenceRunning: false,
            hasDetectedElement: false
        ))

        #expect(!CompanionManager.shouldAllowIdleWandering(
            voiceState: .idle,
            isPanelTextInputActive: false,
            hasResponseTask: false,
            hasWorkerAgentTask: true,
            isAgentLoopRunning: false,
            isTutorialSequenceRunning: false,
            hasDetectedElement: false
        ))

        #expect(!CompanionManager.shouldAllowIdleWandering(
            voiceState: .idle,
            isPanelTextInputActive: false,
            hasResponseTask: false,
            hasWorkerAgentTask: false,
            isAgentLoopRunning: false,
            isTutorialSequenceRunning: true,
            hasDetectedElement: false
        ))
    }

    @MainActor
    @Test func screenshotChangeDetectorRequiresAtLeastOneDisplayChange() async throws {
        let firstDisplay = CGDirectDisplayID(1)
        let secondDisplay = CGDirectDisplayID(2)
        let previousSignatures: [CGDirectDisplayID: AgentRuntime.ScreenshotSignature] = [
            firstDisplay: AgentRuntime.ScreenshotSignature(byteCount: 100, samples: [1, 2, 3]),
            secondDisplay: AgentRuntime.ScreenshotSignature(byteCount: 200, samples: [4, 5, 6])
        ]

        #expect(!AgentRuntime.anyScreenshotChanged(
            previousSignaturesByDisplayID: previousSignatures,
            currentSignaturesByDisplayID: previousSignatures
        ))

        #expect(AgentRuntime.anyScreenshotChanged(
            previousSignaturesByDisplayID: previousSignatures,
            currentSignaturesByDisplayID: [
                firstDisplay: AgentRuntime.ScreenshotSignature(byteCount: 100, samples: [1, 2, 3]),
                secondDisplay: AgentRuntime.ScreenshotSignature(byteCount: 201, samples: [4, 5, 6])
            ]
        ))
    }

    @MainActor
    @Test func agentTurnParserHandlesStructuredShellBrowserAndAbort() async throws {
        let shellTurn = try AgentTurn.parse(from: """
        {"spokenText":"checking files.","plan":"1) list files","directive":"continue","expectedOutcome":"files listed","action":{"type":"shell","command":"ls ~/Downloads"}}
        """)
        #expect(shellTurn.spokenText == "checking files.")
        #expect(shellTurn.plan == "1) list files")
        #expect(shellTurn.directive == .continue)
        #expect(shellTurn.action == .shell(command: "ls ~/Downloads"))

        let browserTurn = try AgentTurn.parse(from: """
        {"spokenText":"opening it.","directive":"continue","action":{"type":"browser","url":"https://example.com"}}
        """)
        #expect(browserTurn.action == .browser(url: "https://example.com"))

        let abortTurn = try AgentTurn.parse(from: """
        {"spokenText":"i can't continue.","directive":"abort","action":{"type":"abort","reason":"login prompt"}}
        """)
        #expect(abortTurn.directive == .abort)
        #expect(abortTurn.action == .abort(reason: "login prompt"))
    }

    @MainActor
    @Test func agentTurnParserRejectsMalformedJSON() async throws {
        do {
            _ = try AgentTurn.parse(from: "checking files. [SHELL:ls]")
            Issue.record("Expected malformed Agent Mode text to fail JSON parsing")
        } catch {
            #expect(true)
        }
    }

    @MainActor
    @Test func agentPolicyClassifiesShellAndMCPActions() async throws {
        let policy = AgentToolPolicy(computerUseExecutor: ComputerUseExecutor())
        #expect(policy.decision(for: .shell(command: "git status")) == .readOnly)
        #expect(policy.decision(for: .shell(command: "git push")) == .requiresCountdown)

        switch policy.decision(for: .shell(command: "sudo rm -rf /")) {
        case .blocked(let reason):
            #expect(reason.contains("sudo"))
        default:
            Issue.record("Expected sudo command to be blocked")
        }

        #expect(policy.decision(for: .mcpTool(name: "execute_blender_code", arguments: [:])) == .mutating)
        #expect(policy.decision(for: .mcpTool(name: "list_scene", arguments: [:])) == .readOnly)
    }

    @MainActor
    @Test func verifierRequiresChecksForMutatingOrExternalActions() async throws {
        #expect(AgentVerifier.requiresVerification(for: .shell(command: "git push"), policyDecision: .requiresCountdown))
        #expect(!AgentVerifier.requiresVerification(for: .shell(command: "git status"), policyDecision: .readOnly))
        #expect(AgentVerifier.requiresVerification(for: .browser(url: "https://example.com"), policyDecision: .mutating))
        #expect(AgentVerifier.requiresVerification(for: .mcpTool(name: "execute_blender_code", arguments: [:]), policyDecision: .mutating))
        #expect(!AgentVerifier.requiresVerification(for: .done, policyDecision: .readOnly))
    }

    @MainActor
    @Test func verifierAcceptsShellAndMCPResults() async throws {
        let shellResult = ComputerUseResult(
            outcome: .ran(exitStatus: 0),
            output: "ok",
            outputTruncated: false,
            summary: "ran ok"
        )
        let shellVerification = AgentVerifier.verify(
            executionResult: AgentActionExecutionResult(
                action: .shell(command: "echo ok"),
                policyDecision: .requiresCountdown,
                shellResult: shellResult,
                mcpResultText: nil,
                mcpErrorText: nil,
                openedBrowserURL: nil
            ),
            previousSignaturesByDisplayID: nil,
            currentSignaturesByDisplayID: [:]
        )
        #expect(shellVerification.passed)

        let mcpVerification = AgentVerifier.verify(
            executionResult: AgentActionExecutionResult(
                action: .mcpTool(name: "execute_blender_code", arguments: [:]),
                policyDecision: .mutating,
                shellResult: nil,
                mcpResultText: "created cube",
                mcpErrorText: nil,
                openedBrowserURL: nil
            ),
            previousSignaturesByDisplayID: nil,
            currentSignaturesByDisplayID: [:]
        )
        #expect(mcpVerification.passed)
    }

    @Test func workspaceContextLoadsFilesAndCapsOutput() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GererBuddyWorkspaceTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let store = AgentWorkspaceStore(baseDirectory: tempDirectory)
        let workspaceDirectory = tempDirectory.appendingPathComponent("AgentWorkspace")
        try "prefers concise actions".write(
            to: workspaceDirectory.appendingPathComponent("USER.md"),
            atomically: true,
            encoding: .utf8
        )
        let context = store.contextForPrompt()
        #expect(context.contains("USER.md"))
        #expect(context.contains("prefers concise actions"))
        #expect(context.count <= 6_040)
    }

    @Test func sessionCompactionSummarizesOlderTurnsDeterministically() async throws {
        let turns = (1...14).map { index in
            BuddySessionTurn(userTranscript: "user \(index)", assistantResponse: "assistant \(index)")
        }
        let summary = BuddySessionStore.compactedSummary(from: turns)
        #expect(summary.contains("Earlier 2 turn(s) omitted."))
        #expect(summary.contains("User: user 14"))
        #expect(summary.contains("Buddy: assistant 14"))
    }

    @MainActor
    @Test func mcpRegistryRecognizesAffinityServer() async throws {
        let affinityEntry = MCPServerEntry(
            id: "custom-affinity-canonical",
            displayName: "Affinity",
            command: "node",
            arguments: ["/Users/example/Library/Application Support/Claude/Claude Extensions/ant.dir.gh.canva.affinity/server/index.js"],
            environmentVariables: ["SSE_URL": "http://localhost:6767/sse"],
            source: .custom,
            transport: .stdio,
            url: nil
        )

        #expect(MCPRegistry.isAffinityServer(affinityEntry))
    }

    @MainActor
    @Test func computerUseClassifierBlocksDangerousCommands() async throws {
        let executor = ComputerUseExecutor()

        switch executor.classify("sudo rm -rf /") {
        case .blocked(let reason):
            #expect(reason.contains("sudo"))
        default:
            Issue.record("Expected sudo command to be blocked")
        }

        switch executor.classify("git status") {
        case .readOnly:
            break
        default:
            Issue.record("Expected git status to be read-only")
        }

        switch executor.classify("git push") {
        case .requiresCountdown:
            break
        default:
            Issue.record("Expected git push to require a countdown")
        }
    }

}
