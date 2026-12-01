import Foundation

public enum OpenAIClientError: LocalizedError {
    case invalidResponse
    case api(statusCode: Int, message: String)
    case stream(String)
    /// The request that creates a background response ended without a response ID, so OpenAI
    /// may or may not have started the job.
    case creationOutcomeUnknown(reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "OpenAI returned an unrecognized response."
        case .api(let statusCode, let message):
            return "OpenAI API request failed (HTTP \(statusCode)): \(message)"
        case .stream(let message):
            return message
        case .creationOutcomeUnknown(let reason):
            return "OpenAI did not confirm that this Learn request was started (\(reason)). "
                + "It was not sent again automatically, because the first request may still "
                + "be running and sending it again could start a second one."
        }
    }
}

public struct OpenAIClient: Sendable {
    public static let defaultStructuredMaxOutputTokens =
        AppSettings.defaultLearningMaxOutputTokens

    private static let structuredContentRetryInstructions = """


    The previous structured response was incomplete or could not be decoded.
    Return the entire JSON object again from the beginning.
    Keep every string concise. Do not pad any field with spaces, tabs, or blank lines.
    Copy every short ID from the input exactly. Return JSON only.
    """

    /// Waits between attempts to read a background response whose ID is already known.
    public static let defaultBackgroundPollRetryDelayNanoseconds: [UInt64] = [
        500_000_000,
        1_000_000_000,
        2_000_000_000,
        4_000_000_000,
        8_000_000_000,
        10_000_000_000,
        10_000_000_000,
        10_000_000_000,
        10_000_000_000
    ]
    /// Creating a background response only queues it, so the answer normally arrives within
    /// seconds; a longer wait means the request is stuck.
    public static let defaultBackgroundRequestTimeout: TimeInterval = 20
    /// Well above what a slow, high-effort Learn request needs; a response still running
    /// after this is given up and cancelled.
    public static let defaultBackgroundResponseDeadline: TimeInterval = 45 * 60
    public static let defaultRateLimitRetryDelayLimit: TimeInterval = 60

    private let endpoint: URL
    private let transport: OpenAITransport
    private let diagnosticLogger: DiagnosticLogger
    private let learningDebugStore: LearningDebugStore
    private let retryDelayNanoseconds: [UInt64]
    private let backgroundPollIntervalNanoseconds: UInt64
    private let backgroundPollRetryDelayNanoseconds: [UInt64]
    private let backgroundRequestTimeout: TimeInterval
    private let backgroundResponseDeadline: TimeInterval
    private let rateLimitRetryDelayLimit: TimeInterval

    /// `session` pins every request to a session owned by the caller. Without it the client
    /// uses `transport`, by default the app-wide one that replaces its session after an idle
    /// gap.
    public init(
        endpoint: URL = URL(string: "https://api.openai.com/v1/responses")!,
        session: URLSession? = nil,
        diagnosticLogger: DiagnosticLogger = .shared,
        learningDebugStore: LearningDebugStore = .shared,
        retryDelayNanoseconds: [UInt64] = [
            500_000_000,
            1_000_000_000,
            2_000_000_000
        ],
        backgroundPollIntervalNanoseconds: UInt64 = 2_000_000_000,
        transport: OpenAITransport = .shared,
        backgroundPollRetryDelayNanoseconds: [UInt64] =
            OpenAIClient.defaultBackgroundPollRetryDelayNanoseconds,
        backgroundRequestTimeout: TimeInterval = OpenAIClient.defaultBackgroundRequestTimeout,
        backgroundResponseDeadline: TimeInterval =
            OpenAIClient.defaultBackgroundResponseDeadline,
        rateLimitRetryDelayLimit: TimeInterval = OpenAIClient.defaultRateLimitRetryDelayLimit
    ) {
        self.endpoint = endpoint
        self.transport = session.map(OpenAITransport.init(fixedSession:)) ?? transport
        self.diagnosticLogger = diagnosticLogger
        self.learningDebugStore = learningDebugStore
        self.retryDelayNanoseconds = Array(retryDelayNanoseconds.prefix(3))
        self.backgroundPollIntervalNanoseconds = backgroundPollIntervalNanoseconds
        self.backgroundPollRetryDelayNanoseconds = backgroundPollRetryDelayNanoseconds
        self.backgroundRequestTimeout = backgroundRequestTimeout
        self.backgroundResponseDeadline = backgroundResponseDeadline
        self.rateLimitRetryDelayLimit = rateLimitRetryDelayLimit
    }

    public func streamResponse(
        apiKey: String,
        model: String,
        instructions: String,
        input: String,
        diagnosticContext: DiagnosticRequestContext = DiagnosticRequestContext(flow: "chat")
    ) -> AsyncThrowingStream<String, Error> {
        diagnosticLogger.registerSecret(apiKey)
        let requestContext = DiagnosticRequestContext(
            flow: diagnosticContext.flow,
            operationID: diagnosticContext.operationID,
            details: diagnosticContext.details.merging([
                "endpoint": .string(endpoint.absoluteString),
                "store": .boolean(false),
                "stream": .boolean(true)
            ]) { _, new in new }
        )
        return AsyncThrowingStream { continuation in
            let task = Task {
                let requestID = UUID()
                let startedAt = Date()
                var receivedText = false
                var outputText = ""
                var attempt = 0
                var retriedWithoutDelay = false

                while true {
                    attempt += 1
                    let lease = transport.acquire()
                    defer { transport.release(lease) }
                    var receivedResponse = false
                    diagnosticLogger.requestStarted(
                        requestID: requestID,
                        attempt: attempt,
                        context: Self.context(requestContext, describing: lease),
                        model: model,
                        instructions: attempt == 1 ? instructions : nil,
                        input: attempt == 1 ? input : nil
                    )

                    do {
                        var request = URLRequest(url: endpoint)
                        request.httpMethod = "POST"
                        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.httpBody = try JSONEncoder().encode(
                            ResponseRequest(
                                model: model,
                                instructions: instructions,
                                input: input,
                                store: false,
                                stream: true
                            )
                        )

                        let (bytes, response) = try await lease.session.bytes(
                            for: request,
                            delegate: metricsObserver(
                                kind: "chat_stream",
                                requestID: requestID,
                                attempt: attempt,
                                lease: lease,
                                context: requestContext
                            )
                        )
                        receivedResponse = true
                        transport.markActivity()
                        guard let httpResponse = response as? HTTPURLResponse else {
                            throw OpenAIClientError.invalidResponse
                        }
                        diagnosticLogger.responseReceived(
                            requestID: requestID,
                            attempt: attempt,
                            statusCode: httpResponse.statusCode,
                            openAIRequestID: httpResponse.value(forHTTPHeaderField: "x-request-id"),
                            headers: Self.responseHeaders(httpResponse),
                            context: requestContext
                        )

                        guard (200..<300).contains(httpResponse.statusCode) else {
                            var body = Data()
                            for try await byte in bytes {
                                body.append(byte)
                            }
                            let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: body)
                            let fallback = String(data: body, encoding: .utf8) ?? "Unknown error"
                            throw OpenAIClientError.api(
                                statusCode: httpResponse.statusCode,
                                message: envelope?.error.message ?? fallback
                            )
                        }

                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            transport.markActivity()
                            guard line.hasPrefix("data: ") else { continue }
                            let payload = String(line.dropFirst(6))
                            if payload == "[DONE]" {
                                diagnosticLogger.event(
                                    "stream_done_received",
                                    component: "openai",
                                    operationID: requestContext.operationID,
                                    details: [
                                        "flow": .string(requestContext.flow),
                                        "request_id": .string(requestID.uuidString),
                                        "attempt": .integer(attempt)
                                    ]
                                )
                                continue
                            }
                            guard let data = payload.data(using: .utf8) else { continue }

                            let parsedEvent: OpenAIStreamEventOutcome
                            do {
                                parsedEvent = try OpenAIStreamEventParser.parse(data)
                            } catch {
                                diagnosticLogger.event(
                                    "stream_event_parse_failed",
                                    level: .error,
                                    component: "openai",
                                    operationID: requestContext.operationID,
                                    failure: DiagnosticFailure.from(error),
                                    details: [
                                        "flow": .string(requestContext.flow),
                                        "request_id": .string(requestID.uuidString),
                                        "attempt": .integer(attempt),
                                        "raw_event": .string(payload)
                                    ]
                                )
                                throw error
                            }

                            switch parsedEvent {
                            case .textDelta(let delta):
                                if !delta.isEmpty {
                                    receivedText = true
                                    outputText += delta
                                    continuation.yield(delta)
                                }
                            case .failure(let message):
                                diagnosticLogger.event(
                                    "stream_failure_event_received",
                                    level: .error,
                                    component: "openai",
                                    operationID: requestContext.operationID,
                                    failure: DiagnosticFailure(
                                        statusCode: nil,
                                        errorDomain: "OpenAI.StreamEvent",
                                        errorCode: nil,
                                        message: message
                                    ),
                                    details: [
                                        "flow": .string(requestContext.flow),
                                        "request_id": .string(requestID.uuidString),
                                        "attempt": .integer(attempt),
                                        "raw_event": .string(payload)
                                    ]
                                )
                                throw OpenAIClientError.stream(message)
                            case .ignored:
                                diagnosticLogger.event(
                                    "stream_lifecycle_event_received",
                                    level: .debug,
                                    component: "openai",
                                    operationID: requestContext.operationID,
                                    details: [
                                        "flow": .string(requestContext.flow),
                                        "request_id": .string(requestID.uuidString),
                                        "attempt": .integer(attempt),
                                        "raw_event": .string(payload)
                                    ]
                                )
                                continue
                            }
                        }

                        diagnosticLogger.requestCompleted(
                            requestID: requestID,
                            attempt: attempt,
                            receivedText: receivedText,
                            durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                            outputText: outputText,
                            context: requestContext
                        )
                        continuation.finish()
                        return
                    } catch {
                        let failure = Self.diagnosticFailure(for: error)
                        let retryIndex = attempt - 1
                        let replacedSession = Self.shouldReplaceSession(after: error)
                            && transport.retire(generation: lease.generation)
                        if !receivedText,
                           Self.isRetryable(error),
                           retryIndex < retryDelayNanoseconds.count,
                           !Task.isCancelled {
                            var delay = retryDelayNanoseconds[retryIndex]
                            // A lost connection before any response is the stale-connection
                            // case: the next attempt is on a new session, so waiting buys
                            // nothing. Once only, so a real outage still backs off.
                            if !receivedResponse,
                               !retriedWithoutDelay,
                               (error as? URLError)?.code == .networkConnectionLost {
                                retriedWithoutDelay = true
                                delay = 0
                            }
                            diagnosticLogger.retryScheduled(
                                requestID: requestID,
                                attempt: attempt,
                                delayMilliseconds: Int(delay / 1_000_000),
                                failure: failure,
                                context: DiagnosticRequestContext(
                                    flow: requestContext.flow,
                                    operationID: requestContext.operationID,
                                    details: requestContext.details.merging([
                                        "response_received": .boolean(receivedResponse),
                                        "session_replaced": .boolean(replacedSession)
                                    ]) { _, new in new }
                                )
                            )
                            do {
                                try await Task.sleep(nanoseconds: delay)
                                continue
                            } catch {
                                diagnosticLogger.requestFailed(
                                    requestID: requestID,
                                    attempt: attempt,
                                    receivedText: receivedText,
                                    durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                                    failure: Self.diagnosticFailure(for: error),
                                    outputText: outputText.isEmpty ? nil : outputText,
                                    context: requestContext
                                )
                                continuation.finish(throwing: error)
                                return
                            }
                        }

                        diagnosticLogger.requestFailed(
                            requestID: requestID,
                            attempt: attempt,
                            receivedText: receivedText,
                            durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                            failure: failure,
                            outputText: outputText.isEmpty ? nil : outputText,
                            context: requestContext
                        )
                        continuation.finish(throwing: error)
                        return
                    }
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func structuredResponse<Output: Decodable & Sendable>(
        apiKey: String,
        model: String,
        reasoningEffort: OpenAIReasoningEffort? = nil,
        instructions: String,
        input: String,
        schemaName: String,
        schema: JSONValue,
        maxOutputTokens: Int = OpenAIClient.defaultStructuredMaxOutputTokens,
        diagnosticContext: DiagnosticRequestContext = DiagnosticRequestContext(
            flow: "structured"
        ),
        outputType: Output.Type = Output.self
    ) async throws -> Output {
        diagnosticLogger.registerSecret(apiKey)
        var requestDetails: [String: DiagnosticValue] = [
            "endpoint": .string(endpoint.absoluteString),
            "store": .boolean(false),
            "stream": .boolean(false),
            "background": .boolean(true),
            "max_output_tokens": .integer(maxOutputTokens)
        ]
        if let reasoningEffort {
            requestDetails["reasoning_effort"] = .string(reasoningEffort.rawValue)
        }
        let requestContext = DiagnosticRequestContext(
            flow: diagnosticContext.flow,
            operationID: diagnosticContext.operationID,
            details: diagnosticContext.details.merging(requestDetails) { _, new in new }
        )
        for contentAttempt in 1...2 {
            let retryingContent = contentAttempt == 2
            let attemptInstructions = retryingContent
                ? instructions + Self.structuredContentRetryInstructions
                : instructions
            do {
                let payload = try await structuredResponseData(
                    apiKey: apiKey,
                    model: model,
                    reasoningEffort: reasoningEffort,
                    instructions: attemptInstructions,
                    input: input,
                    schemaName: schemaName,
                    schema: schema,
                    maxOutputTokens: maxOutputTokens,
                    diagnosticContext: requestContext
                )
                do {
                    return try JSONDecoder().decode(Output.self, from: payload.data)
                } catch {
                    let decodingMessage = Self.structuredDecodingFailureDescription(error)
                    diagnosticLogger.event(
                        "structured_output_decode_failed",
                        level: .error,
                        component: "openai",
                        operationID: requestContext.operationID,
                        failure: DiagnosticFailure.from(error),
                        details: [
                            "flow": .string(requestContext.flow),
                            "schema_name": .string(schemaName),
                            "content_attempt": .integer(contentAttempt),
                            "output": .string(
                                String(data: payload.data, encoding: .utf8) ?? ""
                            )
                        ]
                    )
                    learningDebugStore.requestFailed(
                        requestID: payload.requestID,
                        response: String(data: payload.data, encoding: .utf8),
                        attempt: payload.transportAttempt,
                        durationMilliseconds: payload.durationMilliseconds,
                        errorMessage: decodingMessage
                    )
                    if !retryingContent {
                        logStructuredContentRetry(
                            context: requestContext,
                            schemaName: schemaName,
                            reason: decodingMessage
                        )
                        continue
                    }
                    throw OpenAIClientError.stream(
                        "\(decodingMessage) The app retried once, but the second response "
                            + "was also invalid. Open Learn Debug for the raw response."
                    )
                }
            } catch let failure as StructuredContentFailure {
                if !retryingContent {
                    logStructuredContentRetry(
                        context: requestContext,
                        schemaName: schemaName,
                        reason: failure.localizedDescription
                    )
                    continue
                }
                throw OpenAIClientError.stream(
                    "\(failure.localizedDescription) The app retried once, but the second "
                        + "response was also incomplete. Open Learn Debug for the raw response."
                )
            }
        }
        throw OpenAIClientError.invalidResponse
    }

    private func structuredResponseData(
        apiKey: String,
        model: String,
        reasoningEffort: OpenAIReasoningEffort?,
        instructions: String,
        input: String,
        schemaName: String,
        schema: JSONValue,
        maxOutputTokens: Int,
        diagnosticContext: DiagnosticRequestContext
    ) async throws -> StructuredResponsePayload {
        let requestID = UUID()
        let startedAt = Date()
        var attempt = 0
        var responseText: String?
        var outputText: String?
        var tokenUsage: LearningTokenUsage?
        var openAIResponseID: String?
        var openAIStatus: String?
        var pollCount = 0
        let schemaText = (try? JSONEncoder().encode(schema))
            .flatMap { String(data: $0, encoding: .utf8) }

        do {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(
                StructuredResponseRequest(
                    model: model,
                    reasoning: reasoningEffort.map(ReasoningConfiguration.init),
                    instructions: instructions,
                    input: input,
                    store: false,
                    background: true,
                    maxOutputTokens: maxOutputTokens,
                    text: StructuredTextConfiguration(
                        format: StructuredTextFormat(
                            type: "json_schema",
                            name: schemaName,
                            strict: true,
                            schema: schema
                        )
                    )
                )
            )

            request.timeoutInterval = backgroundRequestTimeout

            var createdResult: BackgroundResponseResult?
            while createdResult == nil {
                attempt += 1
                let lease = transport.acquire()
                defer { transport.release(lease) }
                diagnosticLogger.requestStarted(
                    requestID: requestID,
                    attempt: attempt,
                    context: Self.context(diagnosticContext, describing: lease),
                    model: model,
                    instructions: attempt == 1 ? instructions : nil,
                    input: attempt == 1 ? input : nil,
                    schemaName: attempt == 1 ? schemaName : nil,
                    schema: attempt == 1 ? schemaText : nil
                )
                learningDebugStore.requestStarted(
                    requestID: requestID,
                    flow: diagnosticContext.flow,
                    model: model,
                    instructions: instructions,
                    input: input,
                    attempt: attempt
                )
                let retryIndex = attempt - 1
                let resendDelay: UInt64
                let resendFailure: DiagnosticFailure
                do {
                    let (data, response) = try await sendData(
                        request,
                        lease: lease,
                        metricsObserver: metricsObserver(
                            kind: "background_create",
                            requestID: requestID,
                            attempt: attempt,
                            lease: lease,
                            context: diagnosticContext
                        )
                    )
                    responseText = String(data: data, encoding: .utf8)
                    diagnosticLogger.responseReceived(
                        requestID: requestID,
                        attempt: attempt,
                        statusCode: response.statusCode,
                        openAIRequestID: response.value(
                            forHTTPHeaderField: "x-request-id"
                        ),
                        headers: Self.responseHeaders(response),
                        context: diagnosticContext
                    )
                    if (200..<300).contains(response.statusCode) {
                        createdResult = BackgroundResponseResult(
                            data: data,
                            response: response,
                            envelope: try JSONDecoder().decode(
                                StructuredResponseEnvelope.self,
                                from: data
                            )
                        )
                        continue
                    }
                    let rejection = Self.apiError(response, data: data)
                    switch Self.createRejectionDisposition(
                        response,
                        data: data,
                        fallbackDelay: retryIndex < retryDelayNanoseconds.count
                            ? retryDelayNanoseconds[retryIndex]
                            : nil,
                        delayLimit: rateLimitRetryDelayLimit
                    ) {
                    case .fail:
                        throw rejection
                    case .outcomeUnknown:
                        throw creationOutcomeUnknown(
                            reason: "HTTP \(response.statusCode)",
                            failure: Self.diagnosticFailure(for: rejection),
                            requestID: requestID,
                            attempt: attempt,
                            context: diagnosticContext
                        )
                    case .resend(let delay):
                        resendDelay = delay
                        resendFailure = Self.diagnosticFailure(for: rejection)
                    }
                } catch let error as URLError where !Task.isCancelled {
                    switch Self.createTransportFailureDisposition(error) {
                    case .fail:
                        throw error
                    case .outcomeUnknown:
                        throw creationOutcomeUnknown(
                            reason: error.code == .timedOut
                                ? "no answer within \(Int(backgroundRequestTimeout)) seconds"
                                : "the connection was lost",
                            failure: Self.diagnosticFailure(for: error),
                            requestID: requestID,
                            attempt: attempt,
                            context: diagnosticContext
                        )
                    case .resend:
                        guard retryIndex < retryDelayNanoseconds.count else {
                            throw error
                        }
                        resendDelay = retryDelayNanoseconds[retryIndex]
                        resendFailure = Self.diagnosticFailure(for: error)
                    }
                }
                diagnosticLogger.retryScheduled(
                    requestID: requestID,
                    attempt: attempt,
                    delayMilliseconds: Int(resendDelay / 1_000_000),
                    failure: resendFailure,
                    context: diagnosticContext
                )
                try await Task.sleep(nanoseconds: resendDelay)
            }
            guard let initialResult = createdResult else {
                throw OpenAIClientError.invalidResponse
            }

            var envelope = initialResult.envelope
            openAIResponseID = envelope.id
            openAIStatus = envelope.status
            updateBackgroundStatus(
                requestID: requestID,
                responseID: openAIResponseID,
                status: openAIStatus,
                pollCount: pollCount,
                startedAt: startedAt,
                context: diagnosticContext
            )

            while Self.isBackgroundResponsePending(envelope.status) {
                guard let responseID = envelope.id ?? openAIResponseID else {
                    throw OpenAIClientError.invalidResponse
                }
                openAIResponseID = responseID
                try Task.checkCancellation()
                // Checked only right after OpenAI reported the response as still pending, so a
                // Mac that slept through the limit reads the result once before giving up.
                let elapsed = Date().timeIntervalSince(startedAt)
                if elapsed > backgroundResponseDeadline {
                    diagnosticLogger.event(
                        "background_response_deadline_exceeded",
                        level: .warning,
                        component: "openai",
                        operationID: diagnosticContext.operationID,
                        details: [
                            "flow": .string(diagnosticContext.flow),
                            "request_id": .string(requestID.uuidString),
                            "response_id": .string(responseID),
                            "status": .string(envelope.status ?? "unknown"),
                            "poll_count": .integer(pollCount),
                            "elapsed_ms": .integer(Int(elapsed * 1_000)),
                            "deadline_ms": .integer(Int(backgroundResponseDeadline * 1_000))
                        ]
                    )
                    throw OpenAIClientError.stream(
                        "OpenAI did not finish this Learn request within "
                            + "\(Self.durationDescription(backgroundResponseDeadline)). "
                            + "The app stopped waiting and asked OpenAI to cancel it."
                    )
                }
                if backgroundPollIntervalNanoseconds > 0 {
                    try await Task.sleep(
                        nanoseconds: backgroundPollIntervalNanoseconds
                    )
                }
                try Task.checkCancellation()
                pollCount += 1
                let pollResult = try await retrieveBackgroundResponse(
                    responseID: responseID,
                    apiKey: apiKey,
                    requestID: requestID,
                    pollCount: pollCount,
                    context: diagnosticContext
                )
                responseText = String(data: pollResult.data, encoding: .utf8)
                envelope = pollResult.envelope
                openAIStatus = envelope.status
                updateBackgroundStatus(
                    requestID: requestID,
                    responseID: responseID,
                    status: envelope.status,
                    pollCount: pollCount,
                    startedAt: startedAt,
                    context: diagnosticContext
                )
            }

            tokenUsage = Self.learningTokenUsage(from: envelope.usage)
            outputText = Self.structuredOutputText(from: envelope)
            if let error = envelope.error {
                throw OpenAIClientError.stream(error.message)
            }
            switch envelope.status {
            case "incomplete":
                let reason = envelope.incompleteDetails?.reason ?? "unknown reason"
                throw StructuredContentFailure.incomplete(reason: reason)
            case "failed":
                throw OpenAIClientError.stream(
                    "OpenAI could not complete the background response."
                )
            case "cancelled", "canceled":
                throw OpenAIClientError.stream(
                    "The OpenAI background response was cancelled."
                )
            case "queued", "in_progress":
                throw OpenAIClientError.invalidResponse
            default:
                break
            }

            for output in envelope.output {
                guard output.type == "message" else { continue }
                for content in output.content {
                    if content.type == "refusal", let refusal = content.refusal {
                        throw OpenAIClientError.stream(refusal)
                    }
                    if content.type == "output_text", let text = content.text,
                       let outputData = text.data(using: .utf8) {
                        let durationMilliseconds = Self.elapsedMilliseconds(
                            since: startedAt
                        )
                        diagnosticLogger.requestCompleted(
                            requestID: requestID,
                            attempt: attempt,
                            receivedText: true,
                            durationMilliseconds: durationMilliseconds,
                            outputText: text,
                            tokenUsage: tokenUsage,
                            context: diagnosticContext
                        )
                        learningDebugStore.requestCompleted(
                            requestID: requestID,
                            response: text,
                            tokenUsage: tokenUsage,
                            attempt: attempt,
                            durationMilliseconds: durationMilliseconds
                        )
                        return StructuredResponsePayload(
                            requestID: requestID,
                            data: outputData,
                            transportAttempt: attempt,
                            durationMilliseconds: durationMilliseconds
                        )
                    }
                }
            }
            throw OpenAIClientError.invalidResponse
        } catch {
            let wasCancelled = Task.isCancelled || error is CancellationError
            // The app stops reading a response that OpenAI is still working on when the user
            // cancels, when polling could not be resumed, or when the deadline passes.
            let abandonedWhilePending = Self.isBackgroundResponsePending(openAIStatus)
            if wasCancelled || abandonedWhilePending, let openAIResponseID {
                await cancelBackgroundResponse(
                    responseID: openAIResponseID,
                    apiKey: apiKey,
                    requestID: requestID,
                    reason: wasCancelled ? "cancelled" : "abandoned",
                    context: diagnosticContext
                )
            }
            let reportedError: Error = wasCancelled ? CancellationError() : error
            let failure = Self.diagnosticFailure(for: reportedError)
            diagnosticLogger.requestFailed(
                requestID: requestID,
                attempt: attempt,
                receivedText: outputText?.isEmpty == false,
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                failure: failure,
                outputText: outputText ?? responseText,
                context: diagnosticContext
            )
            learningDebugStore.requestFailed(
                requestID: requestID,
                response: outputText ?? responseText,
                tokenUsage: tokenUsage,
                attempt: attempt,
                durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                errorMessage: wasCancelled
                    ? "The Learn background request was cancelled."
                    : error.localizedDescription
            )
            throw reportedError
        }
    }

    /// Sends one request on the leased session. A lost or silent connection retires that
    /// session, so whatever is sent next opens a new connection.
    private func sendData(
        _ request: URLRequest,
        lease: OpenAITransport.Lease,
        metricsObserver: OpenAITaskMetricsObserver
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await lease.session.data(
                for: request,
                delegate: metricsObserver
            )
            transport.markActivity()
            guard let httpResponse = response as? HTTPURLResponse else {
                throw OpenAIClientError.invalidResponse
            }
            return (data, httpResponse)
        } catch {
            if Self.shouldReplaceSession(after: error) {
                transport.retire(generation: lease.generation)
            }
            throw error
        }
    }

    private func metricsObserver(
        kind: String,
        requestID: UUID,
        attempt: Int,
        lease: OpenAITransport.Lease,
        context: DiagnosticRequestContext,
        details: [String: DiagnosticValue] = [:]
    ) -> OpenAITaskMetricsObserver {
        let diagnosticLogger = diagnosticLogger
        let operationID = context.operationID
        let level: DiagnosticLogLevel = kind == "background_poll" ? .debug : .info
        var requestDetails = Self.sessionDetails(lease).merging(details) { _, new in new }
        requestDetails["flow"] = .string(context.flow)
        requestDetails["request_id"] = .string(requestID.uuidString)
        requestDetails["attempt"] = .integer(attempt)
        requestDetails["request_kind"] = .string(kind)
        let baseDetails = requestDetails
        return OpenAITaskMetricsObserver { metrics in
            for transaction in OpenAITransactionMetrics.details(from: metrics) {
                diagnosticLogger.event(
                    "request_transaction_metrics",
                    level: level,
                    component: "openai",
                    operationID: operationID,
                    details: baseDetails.merging(transaction) { _, new in new }
                )
            }
        }
    }

    private static func sessionDetails(
        _ lease: OpenAITransport.Lease
    ) -> [String: DiagnosticValue] {
        var details: [String: DiagnosticValue] = [
            "session_generation": .integer(lease.generation),
            "new_session": .boolean(lease.openedSession)
        ]
        if let idleMilliseconds = lease.idleMilliseconds {
            details["idle_before_ms"] = .integer(idleMilliseconds)
        }
        return details
    }

    private static func context(
        _ context: DiagnosticRequestContext,
        describing lease: OpenAITransport.Lease
    ) -> DiagnosticRequestContext {
        DiagnosticRequestContext(
            flow: context.flow,
            operationID: context.operationID,
            details: context.details.merging(sessionDetails(lease)) { _, new in new }
        )
    }

    private static func shouldReplaceSession(after error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return code == .networkConnectionLost || code == .timedOut
    }

    private func creationOutcomeUnknown(
        reason: String,
        failure: DiagnosticFailure,
        requestID: UUID,
        attempt: Int,
        context: DiagnosticRequestContext
    ) -> OpenAIClientError {
        diagnosticLogger.event(
            "background_response_creation_outcome_unknown",
            level: .warning,
            component: "openai",
            operationID: context.operationID,
            failure: failure,
            details: [
                "flow": .string(context.flow),
                "request_id": .string(requestID.uuidString),
                "attempt": .integer(attempt),
                "automatic_resend": .boolean(false)
            ]
        )
        return .creationOutcomeUnknown(reason: reason)
    }

    /// What to do when the create request ended without a response ID. It is sent again
    /// automatically only when that cannot start a second background response.
    private enum CreateFailureDisposition {
        case fail
        case outcomeUnknown
        case resend(delayNanoseconds: UInt64)
    }

    private static func createTransportFailureDisposition(
        _ error: URLError
    ) -> CreateFailureDisposition {
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet:
            // No connection was made, so nothing reached OpenAI.
            return .resend(delayNanoseconds: 0)
        case .timedOut, .networkConnectionLost, .resourceUnavailable:
            return .outcomeUnknown
        default:
            return .fail
        }
    }

    private static func createRejectionDisposition(
        _ response: HTTPURLResponse,
        data: Data,
        fallbackDelay: UInt64?,
        delayLimit: TimeInterval
    ) -> CreateFailureDisposition {
        switch response.statusCode {
        case 429:
            // A rate limit means the request was declined and may be sent again; an exhausted
            // quota or a billing problem needs the user.
            let detail = (try? JSONDecoder().decode(APIErrorEnvelope.self, from: data))?.error
            let markers = [detail?.code, detail?.type].compactMap { $0?.lowercased() }
            if markers.contains(where: { $0.contains("quota") || $0.contains("billing") }) {
                return .fail
            }
            guard let fallbackDelay else { return .fail }
            guard let retryAfter = retryAfterSeconds(response) else {
                return .resend(delayNanoseconds: fallbackDelay)
            }
            guard retryAfter <= delayLimit else { return .fail }
            return .resend(delayNanoseconds: UInt64(retryAfter * 1_000_000_000))
        case 408, 500...599:
            return .outcomeUnknown
        default:
            return .fail
        }
    }

    static func retryAfterSeconds(
        _ response: HTTPURLResponse,
        now: Date = Date()
    ) -> TimeInterval? {
        if let milliseconds = response.value(forHTTPHeaderField: "retry-after-ms")
            .flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) {
            return max(0, milliseconds / 1_000)
        }
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        if let seconds = Double(value) {
            return max(0, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    private static func durationDescription(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 1 ? "\(minutes) minutes" : "\(Int(seconds)) seconds"
    }

    private func retrieveBackgroundResponse(
        responseID: String,
        apiKey: String,
        requestID: UUID,
        pollCount: Int,
        context: DiagnosticRequestContext
    ) async throws -> BackgroundResponseResult {
        let responseURL = endpoint.appendingPathComponent(responseID)
        var transportAttempt = 0

        while true {
            transportAttempt += 1
            do {
                var request = URLRequest(url: responseURL)
                request.httpMethod = "GET"
                request.timeoutInterval = backgroundRequestTimeout
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                let lease = transport.acquire()
                defer { transport.release(lease) }
                let (data, response) = try await sendData(
                    request,
                    lease: lease,
                    metricsObserver: metricsObserver(
                        kind: "background_poll",
                        requestID: requestID,
                        attempt: transportAttempt,
                        lease: lease,
                        context: context,
                        details: [
                            "response_id": .string(responseID),
                            "poll_count": .integer(pollCount)
                        ]
                    )
                )
                guard (200..<300).contains(response.statusCode) else {
                    throw Self.apiError(response, data: data)
                }
                let result = BackgroundResponseResult(
                    data: data,
                    response: response,
                    envelope: try JSONDecoder().decode(
                        StructuredResponseEnvelope.self,
                        from: data
                    )
                )
                diagnosticLogger.event(
                    "background_response_poll_received",
                    level: .debug,
                    component: "openai",
                    operationID: context.operationID,
                    details: [
                        "flow": .string(context.flow),
                        "request_id": .string(requestID.uuidString),
                        "response_id": .string(responseID),
                        "status": .string(result.envelope.status ?? "unknown"),
                        "poll_count": .integer(pollCount),
                        "transport_attempt": .integer(transportAttempt),
                        "http_status": .integer(result.response.statusCode)
                    ]
                )
                return result
            } catch {
                // The response ID is known, so reading it again cannot start a second job.
                // The limit is a number of attempts, not elapsed time, so that a Mac waking
                // from sleep still gets its attempts.
                let retryIndex = transportAttempt - 1
                guard Self.isRetryable(error),
                      retryIndex < backgroundPollRetryDelayNanoseconds.count,
                      !Task.isCancelled else {
                    throw error
                }
                let delay = backgroundPollRetryDelayNanoseconds[retryIndex]
                diagnosticLogger.event(
                    "background_response_poll_retry_scheduled",
                    level: .warning,
                    component: "openai",
                    operationID: context.operationID,
                    failure: Self.diagnosticFailure(for: error),
                    details: [
                        "flow": .string(context.flow),
                        "request_id": .string(requestID.uuidString),
                        "response_id": .string(responseID),
                        "poll_count": .integer(pollCount),
                        "transport_attempt": .integer(transportAttempt),
                        "delay_ms": .integer(Int(delay / 1_000_000))
                    ]
                )
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    private func updateBackgroundStatus(
        requestID: UUID,
        responseID: String?,
        status: String?,
        pollCount: Int,
        startedAt: Date,
        context: DiagnosticRequestContext
    ) {
        learningDebugStore.backgroundStatusUpdated(
            requestID: requestID,
            responseID: responseID,
            status: status,
            pollCount: pollCount,
            durationMilliseconds: Self.elapsedMilliseconds(since: startedAt)
        )
        diagnosticLogger.event(
            pollCount == 0
                ? "background_response_created"
                : "background_response_status_updated",
            component: "openai",
            operationID: context.operationID,
            details: [
                "flow": .string(context.flow),
                "request_id": .string(requestID.uuidString),
                "response_id": .string(responseID ?? "unknown"),
                "status": .string(status ?? "unknown"),
                "poll_count": .integer(pollCount)
            ]
        )
    }

    private func cancelBackgroundResponse(
        responseID: String,
        apiKey: String,
        requestID: UUID,
        reason: String,
        context: DiagnosticRequestContext
    ) async {
        let cancelURL = endpoint
            .appendingPathComponent(responseID)
            .appendingPathComponent("cancel")
        let client = self
        let diagnosticLogger = diagnosticLogger
        let operationID = context.operationID
        let details: [String: DiagnosticValue] = [
            "flow": .string(context.flow),
            "request_id": .string(requestID.uuidString),
            "response_id": .string(responseID),
            "reason": .string(reason)
        ]
        let timeout = backgroundRequestTimeout
        // Detached so that the cancel request is still sent when the caller was cancelled.
        await Task.detached(priority: .utility) {
            do {
                var request = URLRequest(url: cancelURL)
                request.httpMethod = "POST"
                request.timeoutInterval = timeout
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                let lease = client.transport.acquire()
                defer { client.transport.release(lease) }
                let (data, response) = try await client.sendData(
                    request,
                    lease: lease,
                    metricsObserver: client.metricsObserver(
                        kind: "background_cancel",
                        requestID: requestID,
                        attempt: 1,
                        lease: lease,
                        context: context,
                        details: ["response_id": .string(responseID)]
                    )
                )
                guard (200..<300).contains(response.statusCode) else {
                    throw Self.apiError(response, data: data)
                }
                diagnosticLogger.event(
                    "background_response_cancel_requested",
                    component: "openai",
                    operationID: operationID,
                    details: details.merging([
                        "http_status": .integer(response.statusCode)
                    ]) { _, new in new }
                )
            } catch {
                var failureDetails = details
                if case .api(let statusCode, _) = error as? OpenAIClientError {
                    failureDetails["http_status"] = .integer(statusCode)
                }
                diagnosticLogger.event(
                    "background_response_cancel_failed",
                    level: .warning,
                    component: "openai",
                    operationID: operationID,
                    failure: Self.diagnosticFailure(for: error),
                    details: failureDetails
                )
            }
        }.value
    }

    private static func apiError(
        _ response: HTTPURLResponse,
        data: Data
    ) -> OpenAIClientError {
        let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data)
        let fallback = String(data: data, encoding: .utf8) ?? "Unknown error"
        return .api(
            statusCode: response.statusCode,
            message: envelope?.error.message ?? fallback
        )
    }

    private static func isBackgroundResponsePending(_ status: String?) -> Bool {
        status == "queued" || status == "in_progress"
    }

    public static func isRetryable(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return [
                .timedOut,
                .cannotFindHost,
                .cannotConnectToHost,
                .networkConnectionLost,
                .dnsLookupFailed,
                .notConnectedToInternet,
                .resourceUnavailable
            ].contains(urlError.code)
        }

        if case .api(let statusCode, _) = error as? OpenAIClientError {
            return statusCode == 408
                || statusCode == 409
                || statusCode == 429
                || (500...599).contains(statusCode)
        }
        return false
    }

    private static func diagnosticFailure(for error: Error) -> DiagnosticFailure {
        if case .api(let statusCode, _) = error as? OpenAIClientError {
            return DiagnosticFailure(
                statusCode: statusCode,
                errorDomain: "OpenAIClientError",
                errorCode: statusCode,
                message: error.localizedDescription
            )
        }
        let nsError = error as NSError
        return DiagnosticFailure(
            statusCode: nil,
            errorDomain: nsError.domain,
            errorCode: nsError.code,
            message: error.localizedDescription
        )
    }

    private static func elapsedMilliseconds(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1_000))
    }

    private func logStructuredContentRetry(
        context: DiagnosticRequestContext,
        schemaName: String,
        reason: String
    ) {
        diagnosticLogger.event(
            "structured_content_retry_scheduled",
            level: .warning,
            component: "openai",
            operationID: context.operationID,
            details: [
                "flow": .string(context.flow),
                "schema_name": .string(schemaName),
                "reason": .string(reason),
                "next_content_attempt": .integer(2),
                // Not a resend: the first response finished, and this asks for a second one.
                "starts_new_background_response": .boolean(true)
            ]
        )
    }

    private static func learningTokenUsage(
        from usage: StructuredResponseUsage?
    ) -> LearningTokenUsage? {
        usage.map {
            LearningTokenUsage(
                inputTokens: $0.inputTokens,
                outputTokens: $0.outputTokens,
                totalTokens: $0.totalTokens,
                cachedInputTokens: $0.inputTokensDetails?.cachedTokens,
                reasoningOutputTokens: $0.outputTokensDetails?.reasoningTokens
            )
        }
    }

    private static func structuredOutputText(
        from envelope: StructuredResponseEnvelope
    ) -> String? {
        envelope.output.lazy
            .filter { $0.type == "message" }
            .flatMap(\.content)
            .first { $0.type == "output_text" }?
            .text
    }

    private static func structuredDecodingFailureDescription(_ error: Error) -> String {
        let prefix = "The structured response could not be decoded"
        guard let decodingError = error as? DecodingError else {
            return "\(prefix): \(error.localizedDescription)"
        }
        switch decodingError {
        case .keyNotFound(let key, let context):
            return "\(prefix): missing required field "
                + "'\(codingPath(context.codingPath + [key]))'."
        case .typeMismatch(let type, let context):
            return "\(prefix): field '\(codingPath(context.codingPath))' "
                + "was not a \(String(describing: type))."
        case .valueNotFound(let type, let context):
            return "\(prefix): field '\(codingPath(context.codingPath))' "
                + "was null instead of \(String(describing: type))."
        case .dataCorrupted(let context):
            return "\(prefix) at '\(codingPath(context.codingPath))': "
                + context.debugDescription
        @unknown default:
            return "\(prefix): \(error.localizedDescription)"
        }
    }

    private static func codingPath(_ keys: [any CodingKey]) -> String {
        guard !keys.isEmpty else { return "<root>" }
        var result = ""
        for key in keys {
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                if !result.isEmpty { result += "." }
                result += key.stringValue
            }
        }
        return result
    }

    private static func responseHeaders(
        _ response: HTTPURLResponse
    ) -> [String: String] {
        Dictionary(uniqueKeysWithValues: response.allHeaderFields.map {
            (String(describing: $0.key), String(describing: $0.value))
        })
    }
}

public enum OpenAIStreamEventOutcome: Equatable, Sendable {
    case textDelta(String)
    case failure(String)
    case ignored
}

public enum OpenAIStreamEventParser {
    public static func parse(_ data: Data) throws -> OpenAIStreamEventOutcome {
        let event = try JSONDecoder().decode(StreamEvent.self, from: data)
        switch event.type {
        case "response.output_text.delta":
            return .textDelta(event.delta ?? "")
        case "response.failed":
            return .failure(event.response?.error?.message ?? "OpenAI could not generate a response.")
        case "error":
            return .failure(
                event.error?.message
                    ?? event.message
                    ?? "The OpenAI response stream failed."
            )
        default:
            return .ignored
        }
    }
}

private struct ResponseRequest: Encodable {
    let model: String
    let instructions: String
    let input: String
    let store: Bool
    let stream: Bool
}

private struct StructuredResponseRequest: Encodable {
    let model: String
    let reasoning: ReasoningConfiguration?
    let instructions: String
    let input: String
    let store: Bool
    let background: Bool
    let maxOutputTokens: Int
    let text: StructuredTextConfiguration

    enum CodingKeys: String, CodingKey {
        case model
        case reasoning
        case instructions
        case input
        case store
        case background
        case maxOutputTokens = "max_output_tokens"
        case text
    }
}

private struct ReasoningConfiguration: Encodable {
    let effort: OpenAIReasoningEffort
}

private struct StructuredTextConfiguration: Encodable {
    let format: StructuredTextFormat
}

private struct StructuredTextFormat: Encodable {
    let type: String
    let name: String
    let strict: Bool
    let schema: JSONValue
}

private struct StructuredResponseEnvelope: Decodable {
    let id: String?
    let status: String?
    let error: APIErrorDetail?
    let incompleteDetails: StructuredIncompleteDetails?
    let output: [StructuredOutputItem]
    let usage: StructuredResponseUsage?

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case error
        case incompleteDetails = "incomplete_details"
        case output
        case usage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        error = try container.decodeIfPresent(APIErrorDetail.self, forKey: .error)
        incompleteDetails = try container.decodeIfPresent(
            StructuredIncompleteDetails.self,
            forKey: .incompleteDetails
        )
        output = try container.decodeIfPresent(
            [StructuredOutputItem].self,
            forKey: .output
        ) ?? []
        usage = try container.decodeIfPresent(
            StructuredResponseUsage.self,
            forKey: .usage
        )
    }
}

private struct BackgroundResponseResult {
    let data: Data
    let response: HTTPURLResponse
    let envelope: StructuredResponseEnvelope
}

private struct StructuredResponsePayload {
    let requestID: UUID
    let data: Data
    let transportAttempt: Int
    let durationMilliseconds: Int
}

private enum StructuredContentFailure: LocalizedError {
    case incomplete(reason: String)

    var errorDescription: String? {
        switch self {
        case .incomplete(let reason):
            if reason == "max_output_tokens" {
                return "The structured response reached its output-token limit and was incomplete."
            }
            return "The structured response was incomplete (\(reason))."
        }
    }
}

private struct StructuredResponseUsage: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let totalTokens: Int?
    let inputTokensDetails: StructuredInputTokenDetails?
    let outputTokensDetails: StructuredOutputTokenDetails?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case totalTokens = "total_tokens"
        case inputTokensDetails = "input_tokens_details"
        case outputTokensDetails = "output_tokens_details"
    }
}

private struct StructuredInputTokenDetails: Decodable {
    let cachedTokens: Int?

    enum CodingKeys: String, CodingKey {
        case cachedTokens = "cached_tokens"
    }
}

private struct StructuredOutputTokenDetails: Decodable {
    let reasoningTokens: Int?

    enum CodingKeys: String, CodingKey {
        case reasoningTokens = "reasoning_tokens"
    }
}

private struct StructuredIncompleteDetails: Decodable {
    let reason: String?
}

private struct StructuredOutputItem: Decodable {
    let type: String
    let content: [StructuredOutputContent]
}

private struct StructuredOutputContent: Decodable {
    let type: String
    let text: String?
    let refusal: String?
}

private struct StreamEvent: Decodable {
    let type: String
    let delta: String?
    let message: String?
    let error: APIErrorDetail?
    let response: StreamResponse?
}

private struct StreamResponse: Decodable {
    let error: APIErrorDetail?
}

private struct APIErrorEnvelope: Decodable {
    let error: APIErrorDetail
}

private struct APIErrorDetail: Decodable {
    let message: String
    let type: String?
    let code: String?

    enum CodingKeys: String, CodingKey {
        case message
        case type
        case code
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try container.decode(String.self, forKey: .message)
        type = (try? container.decodeIfPresent(String.self, forKey: .type)) ?? nil
        code = (try? container.decodeIfPresent(String.self, forKey: .code)) ?? nil
    }
}
