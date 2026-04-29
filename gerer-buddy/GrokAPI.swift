//
//  GrokAPI.swift
//  xAI Grok API Implementation with streaming support
//

import Foundation

/// Grok API helper with streaming for progressive text display.
/// Uses OpenAI-compatible format as required by xAI.
class GrokAPI {
    private static let tlsWarmupLock = NSLock()
    private static var hasStartedTLSWarmup = false

    /// Mutable so we can repoint the same client at a different
    /// OpenAI-compatible endpoint (e.g. flipping between the xAI proxy
    /// and a local LM Studio server) without tearing down the URLSession.
    var apiURL: URL
    var model: String
    var proxyAuthorizationToken: String?
    private let session: URLSession

    init(proxyURL: String, model: String = "grok-vision-beta", proxyAuthorizationToken: String? = nil) {
        self.apiURL = URL(string: proxyURL)!
        self.model = model
        self.proxyAuthorizationToken = proxyAuthorizationToken

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 300
        config.waitsForConnectivity = true
        config.urlCache = nil
        config.httpCookieStorage = nil
        self.session = URLSession(configuration: config)

        warmUpTLSConnectionIfNeeded()
    }

    private func makeAPIRequest() -> URLRequest {
        var request = URLRequest(url: apiURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let proxyAuthorizationToken, !proxyAuthorizationToken.isEmpty {
            request.setValue("Bearer \(proxyAuthorizationToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func detectImageMediaType(for imageData: Data) -> String {
        if imageData.count >= 4 {
            let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
            let firstFourBytes = [UInt8](imageData.prefix(4))
            if firstFourBytes == pngSignature {
                return "image/png"
            }
        }
        return "image/jpeg"
    }

    private func warmUpTLSConnectionIfNeeded() {
        Self.tlsWarmupLock.lock()
        let shouldStartTLSWarmup = !Self.hasStartedTLSWarmup
        if shouldStartTLSWarmup {
            Self.hasStartedTLSWarmup = true
        }
        Self.tlsWarmupLock.unlock()

        guard shouldStartTLSWarmup else { return }

        guard var warmupURLComponents = URLComponents(url: apiURL, resolvingAgainstBaseURL: false) else {
            return
        }

        warmupURLComponents.path = "/"
        warmupURLComponents.query = nil
        warmupURLComponents.fragment = nil

        guard let warmupURL = warmupURLComponents.url else {
            return
        }

        var warmupRequest = URLRequest(url: warmupURL)
        warmupRequest.httpMethod = "HEAD"
        warmupRequest.timeoutInterval = 10
        session.dataTask(with: warmupRequest) { _, _, _ in }.resume()
    }

    /// Send a vision request to Grok with streaming.
    func analyzeImageStreaming(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        tools: [[String: Any]]? = nil,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> (text: String, toolCalls: [[String: Any]]?, duration: TimeInterval) {
        let startTime = Date()

        var request = makeAPIRequest()

        // Build OpenAI-style messages array
        var messages: [[String: Any]] = []
        messages.append(["role": "system", "content": systemPrompt])

        for (userPlaceholder, assistantResponse) in conversationHistory {
            messages.append(["role": "user", "content": userPlaceholder])
            messages.append(["role": "assistant", "content": assistantResponse])
        }

        // Build current message with all labeled images + prompt
        var contentBlocks: [[String: Any]] = []
        for image in images {
            let base64Image = image.data.base64EncodedString()
            let mediaType = detectImageMediaType(for: image.data)
            contentBlocks.append([
                "type": "image_url",
                "image_url": [
                    "url": "data:\(mediaType);base64,\(base64Image)"
                ]
            ])
            contentBlocks.append([
                "type": "text",
                "text": image.label
            ])
        }
        contentBlocks.append([
            "type": "text",
            "text": userPrompt
        ])
        messages.append(["role": "user", "content": contentBlocks])

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "stream": true,
            "messages": messages
        ]

        if let tools = tools, !tools.isEmpty {
            body["tools"] = tools
        }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = bodyData
        let payloadMB = Double(bodyData.count) / 1_048_576.0
        // Log host so the provider (xAI proxy vs local LM Studio etc.) is
        // obvious from the trace; the user shouldn't have to remember
        // which provider was selected.
        print("🌐 LLM streaming request (\(apiURL.host ?? "?"):\(apiURL.port.map(String.init) ?? "?") • \(model)): \(String(format: "%.1f", payloadMB))MB, \(images.count) image(s)")

        let (byteStream, response) = try await session.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "GrokAPI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response"])
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            var errorBodyChunks: [String] = []
            for try await line in byteStream.lines {
                errorBodyChunks.append(line)
            }
            let errorBody = errorBodyChunks.joined(separator: "\n")
            throw NSError(domain: "GrokAPI", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "API Error (\(httpResponse.statusCode)): \(errorBody)"])
        }

        var accumulatedResponseText = ""
        var accumulatedToolCalls: [Int: [String: Any]] = [:]

        for try await line in byteStream.lines {
            guard line.hasPrefix("data: ") else { continue }
            let jsonString = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)

            guard jsonString != "[DONE]" else { break }

            guard let jsonData = jsonString.data(using: .utf8),
                  let eventPayload = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let choices = eventPayload["choices"] as? [[String: Any]],
                  let firstChoice = choices.first,
                  let delta = firstChoice["delta"] as? [String: Any] else {
                continue
            }

            // Handle tool calls in streaming
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for toolCall in toolCalls {
                    guard let index = toolCall["index"] as? Int else { continue }

                    if accumulatedToolCalls[index] == nil {
                        accumulatedToolCalls[index] = [
                            "id": toolCall["id"] as? String ?? "",
                            "type": "function",
                            "function": [
                                "name": "",
                                "arguments": ""
                            ]
                        ]
                    }

                    if let function = toolCall["function"] as? [String: Any] {
                        var currentEntry = accumulatedToolCalls[index]!
                        var currentFunction = currentEntry["function"] as? [String: Any] ?? [
                            "name": "",
                            "arguments": ""
                        ]

                        if let name = function["name"] as? String {
                            let existingName = currentFunction["name"] as? String ?? ""
                            currentFunction["name"] = existingName + name
                        }
                        if let args = function["arguments"] as? String {
                            let existingArguments = currentFunction["arguments"] as? String ?? ""
                            currentFunction["arguments"] = existingArguments + args
                        }

                        currentEntry["function"] = currentFunction
                        accumulatedToolCalls[index] = currentEntry
                    }
                }
            }

            if let textChunk = delta["content"] as? String {
                accumulatedResponseText += textChunk
                let currentAccumulatedText = accumulatedResponseText
                await onTextChunk(currentAccumulatedText)
            }
        }

        let duration = Date().timeIntervalSince(startTime)
        let toolCallsList = accumulatedToolCalls.isEmpty ? nil : accumulatedToolCalls.keys.sorted().map { accumulatedToolCalls[$0]! }
        return (text: accumulatedResponseText, toolCalls: toolCallsList, duration: duration)
    }

    /// Non-streaming fallback.
    func analyzeImage(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        tools: [[String: Any]]? = nil
    ) async throws -> (text: String, toolCalls: [[String: Any]]?, duration: TimeInterval) {
        let startTime = Date()

        var request = makeAPIRequest()

        var messages: [[String: Any]] = []
        messages.append(["role": "system", "content": systemPrompt])

        for (userPlaceholder, assistantResponse) in conversationHistory {
            messages.append(["role": "user", "content": userPlaceholder])
            messages.append(["role": "assistant", "content": assistantResponse])
        }

        var contentBlocks: [[String: Any]] = []
        for image in images {
            let base64Image = image.data.base64EncodedString()
            let mediaType = detectImageMediaType(for: image.data)
            contentBlocks.append([
                "type": "image_url",
                "image_url": [
                    "url": "data:\(mediaType);base64,\(base64Image)"
                ]
            ])
            contentBlocks.append([
                "type": "text",
                "text": image.label
            ])
        }
        contentBlocks.append([
            "type": "text",
            "text": userPrompt
        ])
        messages.append(["role": "user", "content": contentBlocks])

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "messages": messages
        ]

        if let tools = tools, !tools.isEmpty {
            body["tools"] = tools
        }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = bodyData
        let payloadMB = Double(bodyData.count) / 1_048_576.0
        print("🌐 LLM request (\(apiURL.host ?? "?"):\(apiURL.port.map(String.init) ?? "?") • \(model)): \(String(format: "%.1f", payloadMB))MB, \(images.count) image(s)")

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let responseString = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "GrokAPI", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: [NSLocalizedDescriptionKey: "API Error: \(responseString)"])
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let choices = json?["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any] else {
            throw NSError(domain: "GrokAPI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response format"])
        }

        let text = message["content"] as? String ?? ""
        let toolCalls = message["tool_calls"] as? [[String: Any]]

        let duration = Date().timeIntervalSince(startTime)
        return (text: text, toolCalls: toolCalls, duration: duration)
    }
}
