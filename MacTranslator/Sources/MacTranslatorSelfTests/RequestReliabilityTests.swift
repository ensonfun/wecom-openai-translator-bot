import Darwin
import Foundation
import MacTranslatorCore

private struct ReliabilityOutput: Decodable {
    let value: String
}

/// Answers each request with the next scripted step, then with `fallback`.
final class ReliabilityStubURLProtocol: URLProtocol {
    enum Step {
        case fail(URLError.Code)
        case http(status: Int, headers: [String: String], body: String)
    }

    struct Recorded {
        let method: String
        let path: String
        let timeout: TimeInterval
    }

    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var fallback: Step?
    private static var recorded: [Recorded] = []

    static func script(_ newSteps: [Step], thenRepeat newFallback: Step? = nil) {
        lock.lock()
        steps = newSteps
        fallback = newFallback
        recorded = []
        lock.unlock()
    }

    static var requests: [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    static var methods: [String] { requests.map(\.method) }

    static func stream(_ text: String) -> Step {
        .http(
            status: 200,
            headers: ["Content-Type": "text/event-stream"],
            body: ReliabilityBodies.stream(text)
        )
    }

    static func background(id: String, status: String, value: String? = nil) -> Step {
        .http(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: ReliabilityBodies.background(id: id, status: status, value: value)
        )
    }

    static func rejection(
        status: Int,
        code: String? = nil,
        headers: [String: String] = [:]
    ) -> Step {
        let codeText = code.map { "\"\($0)\"" } ?? "null"
        return .http(
            status: status,
            headers: headers.merging(["Content-Type": "application/json"]) { _, new in new },
            body: #"{"error":{"message":"scripted rejection","type":"scripted","code":\#(codeText)}}"#
        )
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recorded.append(
            Recorded(
                method: request.httpMethod ?? "GET",
                path: request.url?.path ?? "",
                timeout: request.timeoutInterval
            )
        )
        let step = Self.steps.isEmpty
            ? (Self.fallback ?? .fail(.networkConnectionLost))
            : Self.steps.removeFirst()
        Self.lock.unlock()

        switch step {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .http(let status, let headers, let body):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private enum ReliabilityBodies {
    static func stream(_ text: String) -> String {
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\(quoted(text))}\n\n"
            + "data: [DONE]\n\n"
    }

    static func background(
        id: String,
        status: String,
        value: String?,
        outputText: String? = nil
    ) -> String {
        let text = outputText ?? value.map { #"{"value":\#(quoted($0))}"# }
        let output = text.map {
            #"[{"type":"message","content":[{"type":"output_text","text":"#
                + quoted($0)
                + "}]}]"
        } ?? "[]"
        return #"{"id":\#(quoted(id)),"status":\#(quoted(status)),"error":null,"#
            + #""incomplete_details":null,"output":\#(output),"usage":null}"#
    }

    private static func quoted(_ text: String) -> String {
        String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    }
}

private final class ReliabilityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 1_000

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return seconds
    }

    func advance(_ interval: TimeInterval) {
        lock.lock()
        seconds += interval
        lock.unlock()
    }
}

/// Creates the sessions for a rotating transport and counts those that were invalidated.
private final class ReliabilitySessionFactory: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let protocolClasses: [AnyClass]?
    private let lock = NSLock()
    private var createdCount = 0
    private var invalidatedCount = 0

    init(protocolClasses: [AnyClass]?) {
        self.protocolClasses = protocolClasses
    }

    var created: Int {
        lock.lock()
        defer { lock.unlock() }
        return createdCount
    }

    var invalidated: Int {
        lock.lock()
        defer { lock.unlock() }
        return invalidatedCount
    }

    func make() -> URLSession {
        lock.lock()
        createdCount += 1
        lock.unlock()
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        invalidatedCount += 1
        lock.unlock()
    }
}

/// HTTP/1.1 keep-alive server on 127.0.0.1 that records which connection carried each request.
/// With `dropsReusedConnections` it resets a connection when a second request arrives on it,
/// which is what a client sees after the network path discarded an idle connection.
private final class LoopbackOpenAIServer: @unchecked Sendable {
    struct Request {
        let connection: Int
        let indexOnConnection: Int
        let method: String
        let path: String
        let dropped: Bool
    }

    let port: UInt16
    private let listenDescriptor: Int32
    private let lock = NSLock()
    private var connectionCount = 0
    private var recorded: [Request] = []
    private var dropping = false

    init?() {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard bound == 0, named == 0, listen(descriptor, 16) == 0 else {
            close(descriptor)
            return nil
        }
        listenDescriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in acceptConnections() }
    }

    var endpoint: URL { URL(string: "http://127.0.0.1:\(port)/v1/responses")! }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var dropsReusedConnections: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return dropping
        }
        set {
            lock.lock()
            dropping = newValue
            lock.unlock()
        }
    }

    func reset() {
        lock.lock()
        recorded = []
        lock.unlock()
    }

    func stop() {
        close(listenDescriptor)
    }

    private func acceptConnections() {
        while true {
            let descriptor = accept(listenDescriptor, nil, nil)
            guard descriptor >= 0 else { return }
            var enabled: Int32 = 1
            setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &enabled,
                socklen_t(MemoryLayout<Int32>.size)
            )
            lock.lock()
            connectionCount += 1
            let connection = connectionCount
            lock.unlock()
            Thread.detachNewThread { [self] in serve(descriptor, connection: connection) }
        }
    }

    private func serve(_ descriptor: Int32, connection: Int) {
        defer { close(descriptor) }
        var buffer = Data()
        var indexOnConnection = 0
        while true {
            guard let (head, body) = readRequest(descriptor, buffer: &buffer) else { return }
            indexOnConnection += 1
            let requestLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = requestLine.split(separator: " ").map(String.init)
            let method = parts.first ?? ""
            let path = parts.count > 1 ? parts[1] : ""
            let dropped = dropsReusedConnections && indexOnConnection > 1
            lock.lock()
            recorded.append(
                Request(
                    connection: connection,
                    indexOnConnection: indexOnConnection,
                    method: method,
                    path: path,
                    dropped: dropped
                )
            )
            lock.unlock()
            if dropped {
                var lingerOption = linger(l_onoff: 1, l_linger: 0)
                setsockopt(
                    descriptor,
                    SOL_SOCKET,
                    SO_LINGER,
                    &lingerOption,
                    socklen_t(MemoryLayout<linger>.size)
                )
                return
            }
            let streaming = body.contains("\"stream\":true")
            let payload = streaming
                ? ReliabilityBodies.stream("loopback")
                : ReliabilityBodies.background(
                    id: "resp_loopback",
                    status: "completed",
                    value: "loopback"
                )
            let response = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: \(streaming ? "text/event-stream" : "application/json")\r\n"
                + "Content-Length: \(payload.utf8.count)\r\n"
                + "Connection: keep-alive\r\n\r\n"
                + payload
            guard writeAll(descriptor, Data(response.utf8)) else { return }
        }
    }

    private func readRequest(_ descriptor: Int32, buffer: inout Data) -> (String, String)? {
        let separator = Data("\r\n\r\n".utf8)
        while true {
            if let headEnd = buffer.range(of: separator) {
                let head = String(decoding: buffer[buffer.startIndex..<headEnd.lowerBound], as: UTF8.self)
                let contentLength = head.split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) }
                    ?? 0
                while buffer.distance(from: headEnd.upperBound, to: buffer.endIndex) < contentLength {
                    guard readMore(descriptor, into: &buffer) else { return nil }
                }
                let bodyEnd = buffer.index(headEnd.upperBound, offsetBy: contentLength)
                let body = String(decoding: buffer[headEnd.upperBound..<bodyEnd], as: UTF8.self)
                buffer = Data(buffer[bodyEnd...])
                return (head, body)
            }
            guard readMore(descriptor, into: &buffer) else { return nil }
        }
    }

    private func readMore(_ descriptor: Int32, into buffer: inout Data) -> Bool {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let count = read(descriptor, &chunk, chunk.count)
        guard count > 0 else { return false }
        buffer.append(chunk, count: count)
        return true
    }

    private func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes {
                write(descriptor, $0.baseAddress, $0.count)
            }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }
}

@MainActor
private final class ReliabilityHarness {
    let directory: URL
    let logger: DiagnosticLogger
    let debugStore: LearningDebugStore

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MacTranslatorReliabilityTests-\(UUID().uuidString)",
            isDirectory: true
        )
        logger = DiagnosticLogger(
            directoryURL: directory,
            maxFileSize: 20_000_000,
            retainedFileCount: 1
        )
        debugStore = LearningDebugStore(
            maxEntries: 10,
            directoryURL: directory.appendingPathComponent("learning-debug", isDirectory: true)
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Transaction metrics are delivered on the session's delegate queue, so they can arrive
    /// just after the request returned.
    func events(_ name: String, atLeast count: Int = 0) async -> [[String: Any]] {
        var matching: [[String: Any]] = []
        for _ in 0..<40 {
            logger.flush()
            let text = (try? String(contentsOf: logger.logFileURL, encoding: .utf8)) ?? ""
            matching = text.split(separator: "\n").compactMap { line in
                (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            }.filter { $0["event"] as? String == name }
            if matching.count >= count { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return matching
    }

    func client(
        session: URLSession? = nil,
        transport: OpenAITransport = .shared,
        endpoint: URL = URL(string: "https://self-test.invalid/v1/responses")!,
        retryDelays: [UInt64] = [0, 0, 0],
        pollInterval: UInt64 = 0,
        pollRetryDelays: [UInt64] = Array(repeating: 0, count: 9),
        deadline: TimeInterval = OpenAIClient.defaultBackgroundResponseDeadline
    ) -> OpenAIClient {
        OpenAIClient(
            endpoint: endpoint,
            session: session,
            diagnosticLogger: logger,
            learningDebugStore: debugStore,
            retryDelayNanoseconds: retryDelays,
            backgroundPollIntervalNanoseconds: pollInterval,
            transport: transport,
            backgroundPollRetryDelayNanoseconds: pollRetryDelays,
            backgroundResponseDeadline: deadline
        )
    }
}

private func details(_ event: [String: Any]) -> [String: Any] {
    event["details"] as? [String: Any] ?? [:]
}

private func chat(_ client: OpenAIClient, flow: String = "chat") async throws -> String {
    var output = ""
    for try await delta in client.streamResponse(
        apiKey: "sk-reliability-self-test",
        model: "self-test-model",
        instructions: "instructions",
        input: "input",
        diagnosticContext: DiagnosticRequestContext(flow: flow)
    ) {
        output += delta
    }
    return output
}

private func learn(_ client: OpenAIClient, flow: String = "learning_reliability") async throws -> String {
    let output: ReliabilityOutput = try await client.structuredResponse(
        apiKey: "sk-reliability-self-test",
        model: "self-test-model",
        instructions: "Return structured JSON.",
        input: "input",
        schemaName: "reliability_self_test",
        schema: .strictObject(properties: [
            "value": .object(["type": .string("string")])
        ]),
        diagnosticContext: DiagnosticRequestContext(flow: flow)
    )
    return output.value
}

private func learnFailure(_ client: OpenAIClient) async -> Error? {
    do {
        _ = try await learn(client)
        return nil
    } catch {
        return error
    }
}

private func isCreationOutcomeUnknown(_ error: Error?) -> Bool {
    if case .creationOutcomeUnknown = error as? OpenAIClientError {
        return true
    }
    return false
}

private func apiStatus(_ error: Error?) -> Int? {
    if case .api(let statusCode, _) = error as? OpenAIClientError {
        return statusCode
    }
    return nil
}

@MainActor
func runRequestReliabilityTests() async {
    await testTransportRotation()
    await testChatRetriesOnFreshSession()
    await testCreateIsNotResentWhenOutcomeIsUnknown()
    await testCreateIsResentOnlyAfterKnownRejection()
    await testPollingResumesAndAbandons()
    await testLoopbackConnections()
}

@MainActor
private func testTransportRotation() async {
    let clock = ReliabilityClock()
    let factory = ReliabilitySessionFactory(protocolClasses: [ReliabilityStubURLProtocol.self])
    let transport = OpenAITransport(
        idleThreshold: 45,
        now: { clock.now() },
        makeSession: { factory.make() }
    )

    let first = transport.acquire()
    transport.release(first)
    expect(
        first.generation == 1 && first.openedSession && first.idleMilliseconds == nil,
        "首个请求使用第一代 session，没有空闲时间"
    )

    clock.advance(30)
    let second = transport.acquire()
    transport.release(second)
    expect(
        second.generation == 1 && !second.openedSession && second.idleMilliseconds == 30_000,
        "空闲 30 秒时继续复用同一个 session"
    )

    clock.advance(46)
    let third = transport.acquire()
    expect(
        third.generation == 2 && third.openedSession && third.idleMilliseconds == 46_000
            && factory.created == 2,
        "空闲超过 45 秒时换用新的 session"
    )

    clock.advance(40)
    transport.markActivity()
    clock.advance(40)
    let fourth = transport.acquire()
    transport.release(fourth)
    expect(fourth.generation == 2, "流式响应期间的网络活动会重置空闲计时")

    clock.advance(100)
    let fifth = transport.acquire()
    expect(fifth.generation == 3, "release 不算网络活动，空闲超时后仍会换 session")

    // `third` is still leased on generation 2: its session must stay usable until released.
    ReliabilityStubURLProtocol.script([ReliabilityStubURLProtocol.stream("old session")])
    var request = URLRequest(url: URL(string: "https://self-test.invalid/v1/responses")!)
    request.httpMethod = "POST"
    let oldSessionWorked = (try? await third.session.data(for: request)) != nil
    expect(oldSessionWorked, "轮换后，旧 session 上尚未结束的请求仍可完成")
    // Generation 1 had no request in flight when it was replaced; generation 2 still has one.
    for _ in 0..<40 where factory.invalidated < 1 {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    let invalidatedWhileLeased = factory.invalidated
    transport.release(third)
    for _ in 0..<40 where factory.invalidated < 2 {
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    expect(
        invalidatedWhileLeased == 1 && factory.invalidated == 2,
        "旧 session 在最后一个请求结束后才失效"
    )

    let replaced = transport.retire(generation: fifth.generation)
    let replacedAgain = transport.retire(generation: fifth.generation)
    transport.release(fifth)
    expect(
        replaced && replacedAgain && transport.currentGeneration == 4 && factory.created == 4,
        "多个请求报告同一个 session 失败时只换一次"
    )

    let fixed = OpenAITransport(fixedSession: third.session)
    expect(
        !fixed.retire(generation: fixed.acquire().generation) && fixed.currentGeneration == 1,
        "注入的 session 不会被替换"
    )
}

@MainActor
private func testChatRetriesOnFreshSession() async {
    let harness = ReliabilityHarness()
    defer { harness.remove() }
    let clock = ReliabilityClock()
    let factory = ReliabilitySessionFactory(protocolClasses: [ReliabilityStubURLProtocol.self])
    let transport = OpenAITransport(
        idleThreshold: 45,
        now: { clock.now() },
        makeSession: { factory.make() }
    )
    let client = harness.client(
        transport: transport,
        retryDelays: [50_000_000, 70_000_000, 90_000_000]
    )

    do {
        ReliabilityStubURLProtocol.script([
            ReliabilityStubURLProtocol.stream("one"),
            ReliabilityStubURLProtocol.stream("two"),
            ReliabilityStubURLProtocol.stream("three")
        ])
        _ = try await chat(client, flow: "chat_idle")
        clock.advance(20)
        _ = try await chat(client, flow: "chat_idle")
        clock.advance(90)
        let output = try await chat(client, flow: "chat_idle")
        let started = await harness.events("request_started").map(details)
            .filter { $0["flow"] as? String == "chat_idle" }
        expect(
            output == "three" && started.map { $0["session_generation"] as? Int } == [1, 1, 2],
            "Chat 空闲 90 秒后的请求在新的 session 上发出"
        )
        expect(
            started.last?["idle_before_ms"] as? Int == 90_000
                && started.last?["new_session"] as? Bool == true,
            "request_started 记录空闲时长和是否新 session"
        )
        let idleRetries = await harness.events("retry_scheduled")
        expect(idleRetries.isEmpty, "换用新 session 的请求第一次尝试就成功")
    } catch {
        failures += 1
        print("✗ Chat 空闲换 session 自检出错：\(error.localizedDescription)")
    }

    do {
        ReliabilityStubURLProtocol.script([
            .fail(.networkConnectionLost),
            .fail(.networkConnectionLost),
            ReliabilityStubURLProtocol.stream("recovered")
        ])
        let generationBefore = transport.currentGeneration
        let output = try await chat(client, flow: "chat_connection_lost")
        let retries = await harness.events("retry_scheduled").map(details)
            .filter { $0["flow"] as? String == "chat_connection_lost" }
        expect(
            output == "recovered" && retries.map { $0["retry_delay_ms"] as? Int } == [0, 70],
            "Chat 首次 -1005 立即重试，再次断线才按原延迟退避"
        )
        expect(
            retries.allSatisfy { $0["session_replaced"] as? Bool == true }
                && transport.currentGeneration == generationBefore + 2,
            "Chat 每次 -1005 之后的重试都换用新的 session"
        )
        let started = await harness.events("request_started").map(details)
            .filter { $0["flow"] as? String == "chat_connection_lost" }
        expect(
            started.map { $0["session_generation"] as? Int }
                == [generationBefore, generationBefore + 1, generationBefore + 2],
            "重试的请求确实在新 session 上发出"
        )
    } catch {
        failures += 1
        print("✗ Chat 断线换 session 自检出错：\(error.localizedDescription)")
    }

    do {
        ReliabilityStubURLProtocol.script([
            .fail(.timedOut),
            ReliabilityStubURLProtocol.stream("after timeout")
        ])
        let generationBefore = transport.currentGeneration
        _ = try await chat(client, flow: "chat_timeout")
        let retries = await harness.events("retry_scheduled").map(details)
            .filter { $0["flow"] as? String == "chat_timeout" }
        expect(
            retries.map { $0["retry_delay_ms"] as? Int } == [50]
                && transport.currentGeneration == generationBefore + 1,
            "Chat 超时后换 session，但保留原有重试延迟"
        )
    } catch {
        failures += 1
        print("✗ Chat 超时换 session 自检出错：\(error.localizedDescription)")
    }

    ReliabilityStubURLProtocol.script([], thenRepeat: .fail(.networkConnectionLost))
    let exhausted = (try? await chat(client, flow: "chat_exhausted")) == nil
    expect(
        exhausted && ReliabilityStubURLProtocol.requests.count == 4,
        "Chat 换 session 重试仍受三次重试上限约束"
    )

    let metrics = await harness.events("request_transaction_metrics", atLeast: 1).map(details)
    expect(
        metrics.contains {
            $0["request_kind"] as? String == "chat_stream"
                && $0["request_id"] is String
                && $0["attempt"] is Int
                && $0["reused_connection"] is Bool
                && $0["session_generation"] is Int
        },
        "每次尝试都按请求 ID 和 attempt 记录连接指标"
    )
}

@MainActor
private func testCreateIsNotResentWhenOutcomeIsUnknown() async {
    let harness = ReliabilityHarness()
    defer { harness.remove() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ReliabilityStubURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = harness.client(session: session)

    let unknownOutcomes: [(String, ReliabilityStubURLProtocol.Step)] = [
        ("连接断开", .fail(.networkConnectionLost)),
        ("超时", .fail(.timedOut)),
        ("HTTP 503", ReliabilityStubURLProtocol.rejection(status: 503)),
        ("HTTP 500", ReliabilityStubURLProtocol.rejection(status: 500))
    ]
    for (name, step) in unknownOutcomes {
        ReliabilityStubURLProtocol.script(
            [step],
            thenRepeat: ReliabilityStubURLProtocol.background(
                id: "resp_second_job",
                status: "completed",
                value: "a second job must not be started"
            )
        )
        let error = await learnFailure(client)
        expect(
            isCreationOutcomeUnknown(error) && ReliabilityStubURLProtocol.methods == ["POST"],
            "Learn 创建请求\(name)后结果未知，不会自动重发 POST"
        )
    }

    let description = OpenAIClientError.creationOutcomeUnknown(reason: "test").localizedDescription
    expect(
        description.contains("not sent again automatically") && description.contains("second"),
        "结果未知的错误信息说明没有自动重发以及重发的风险"
    )
    let unknownEvents = await harness.events("background_response_creation_outcome_unknown")
    expect(
        unknownEvents.count == unknownOutcomes.count
            && unknownEvents.allSatisfy { details($0)["automatic_resend"] as? Bool == false },
        "诊断日志记录每一次创建结果未知"
    )
    let unknownRetries = await harness.events("retry_scheduled")
    expect(unknownRetries.isEmpty, "创建结果未知时不安排自动重试")

    ReliabilityStubURLProtocol.script([
        ReliabilityStubURLProtocol.background(id: "resp_timeout", status: "completed", value: "ok")
    ])
    _ = try? await learn(client)
    expect(
        ReliabilityStubURLProtocol.requests.first?.timeout == 20,
        "Learn 创建请求的超时为 20 秒"
    )

    do {
        ReliabilityStubURLProtocol.script([
            .http(
                status: 200,
                headers: ["Content-Type": "application/json"],
                body: ReliabilityBodies.background(
                    id: "resp_undecodable",
                    status: "completed",
                    value: nil,
                    outputText: #"{"wrong":"cannot decode"}"#
                )
            ),
            ReliabilityStubURLProtocol.background(
                id: "resp_regenerated",
                status: "completed",
                value: "second generation"
            )
        ])
        let value = try await learn(client)
        let contentRetries = await harness.events("structured_content_retry_scheduled")
        expect(
            value == "second generation"
                && contentRetries.count == 1
                && details(contentRetries[0])["starts_new_background_response"] as? Bool == true,
            "结构化输出不可用时的第二次生成在日志里标为新的后台任务"
        )
    } catch {
        failures += 1
        print("✗ 结构化输出重新生成自检出错：\(error.localizedDescription)")
    }
}

@MainActor
private func testCreateIsResentOnlyAfterKnownRejection() async {
    let harness = ReliabilityHarness()
    defer { harness.remove() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ReliabilityStubURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = harness.client(session: session)
    let created = ReliabilityStubURLProtocol.background(
        id: "resp_created",
        status: "completed",
        value: "created"
    )

    do {
        ReliabilityStubURLProtocol.script([
            ReliabilityStubURLProtocol.rejection(
                status: 429,
                code: "rate_limit_exceeded",
                headers: ["Retry-After": "1"]
            ),
            created
        ])
        let startedAt = Date()
        let value = try await learn(client)
        let waited = Date().timeIntervalSince(startedAt)
        expect(
            value == "created" && ReliabilityStubURLProtocol.methods == ["POST", "POST"]
                && waited >= 1,
            "限流 429 按 Retry-After 等待后重发创建请求"
        )

        ReliabilityStubURLProtocol.script([
            ReliabilityStubURLProtocol.rejection(
                status: 429,
                code: "rate_limit_exceeded",
                headers: ["retry-after-ms": "120"]
            ),
            created
        ])
        _ = try await learn(client)
        let delays = await harness.events("retry_scheduled").map {
            details($0)["retry_delay_ms"] as? Int
        }
        expect(delays == [1_000, 120], "限流重试的等待时间取自 Retry-After 和 retry-after-ms")
    } catch {
        failures += 1
        print("✗ 限流重试自检出错：\(error.localizedDescription)")
    }

    ReliabilityStubURLProtocol.script([
        ReliabilityStubURLProtocol.rejection(
            status: 429,
            code: "rate_limit_exceeded",
            headers: ["Retry-After": "120"]
        ),
        created
    ])
    let retryAfterTooLong = await learnFailure(client)
    expect(
        apiStatus(retryAfterTooLong) == 429
            && ReliabilityStubURLProtocol.methods == ["POST"],
        "Retry-After 超过上限时直接报告限流，不等待也不重发"
    )

    ReliabilityStubURLProtocol.script([
        ReliabilityStubURLProtocol.rejection(status: 429, code: "insufficient_quota"),
        created
    ])
    let quotaExhausted = await learnFailure(client)
    expect(
        apiStatus(quotaExhausted) == 429
            && ReliabilityStubURLProtocol.methods == ["POST"],
        "额度用尽的 429 需要用户处理，不会重发"
    )

    ReliabilityStubURLProtocol.script(
        [],
        thenRepeat: ReliabilityStubURLProtocol.rejection(status: 429, code: "rate_limit_exceeded")
    )
    let rateLimitedThroughout = await learnFailure(client)
    expect(
        apiStatus(rateLimitedThroughout) == 429
            && ReliabilityStubURLProtocol.methods.count == 4,
        "持续限流时最多重发三次"
    )

    ReliabilityStubURLProtocol.script([
        ReliabilityStubURLProtocol.rejection(status: 400),
        created
    ])
    let rejected = await learnFailure(client)
    expect(
        apiStatus(rejected) == 400
            && ReliabilityStubURLProtocol.methods == ["POST"],
        "明确被拒绝的 4xx 不会重发"
    )

    do {
        ReliabilityStubURLProtocol.script([
            .fail(.cannotConnectToHost),
            .fail(.notConnectedToInternet),
            .fail(.dnsLookupFailed),
            created
        ])
        let value = try await learn(client)
        expect(
            value == "created" && ReliabilityStubURLProtocol.methods.count == 4,
            "连接从未建立（请求未发出）时仍自动重试创建"
        )
    } catch {
        failures += 1
        print("✗ 未建立连接的创建重试自检出错：\(error.localizedDescription)")
    }

    ReliabilityStubURLProtocol.script([], thenRepeat: .fail(.cannotConnectToHost))
    let neverConnected = await learnFailure(client)
    expect(
        (neverConnected as? URLError)?.code == .cannotConnectToHost
            && ReliabilityStubURLProtocol.methods.count == 4,
        "连接一直无法建立时在三次重试后报告原始错误"
    )
}

@MainActor
private func testPollingResumesAndAbandons() async {
    let harness = ReliabilityHarness()
    defer { harness.remove() }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ReliabilityStubURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = harness.client(session: session)
    let responseID = "resp_polling"
    let queued = ReliabilityStubURLProtocol.background(id: responseID, status: "queued")
    let inProgress = ReliabilityStubURLProtocol.background(id: responseID, status: "in_progress")
    let completed = ReliabilityStubURLProtocol.background(
        id: responseID,
        status: "completed",
        value: "polled"
    )
    let pollPath = "/v1/responses/\(responseID)"
    let cancelPath = "/v1/responses/\(responseID)/cancel"

    do {
        ReliabilityStubURLProtocol.script(
            [queued] + Array(repeating: .fail(.networkConnectionLost), count: 9) + [completed]
        )
        let value = try await learn(client)
        let requests = ReliabilityStubURLProtocol.requests
        expect(
            value == "polled"
                && requests.map(\.method) == ["POST"] + Array(repeating: "GET", count: 10)
                && requests.dropFirst().allSatisfy { $0.path == pollPath },
            "轮询连续失败九次后仍用同一个 response ID 续接，不重新创建"
        )
        expect(
            requests.dropFirst().allSatisfy { $0.timeout == 20 },
            "轮询请求的超时为 20 秒"
        )
        expect(
            OpenAIClient.defaultBackgroundPollRetryDelayNanoseconds.count == 9
                && OpenAIClient.defaultBackgroundPollRetryDelayNanoseconds
                    .reduce(0, +) == 55_500_000_000,
            "默认的轮询续接退避为九次、共 55.5 秒"
        )
    } catch {
        failures += 1
        print("✗ 轮询续接自检出错：\(error.localizedDescription)")
    }

    ReliabilityStubURLProtocol.script(
        [queued] + Array(repeating: .fail(.networkConnectionLost), count: 10) + [inProgress]
    )
    let abandoned = await learnFailure(client)
    var requests = ReliabilityStubURLProtocol.requests
    expect(
        (abandoned as? URLError)?.code == .networkConnectionLost
            && requests.map(\.method) == ["POST"] + Array(repeating: "GET", count: 10) + ["POST"]
            && requests.last?.path == cancelPath,
        "轮询重试用尽后放弃，并请求 OpenAI 取消仍在运行的任务"
    )
    var cancelRequested = await harness.events("background_response_cancel_requested")
    expect(
        cancelRequested.count == 1
            && details(cancelRequested[0])["reason"] as? String == "abandoned"
            && details(cancelRequested[0])["http_status"] as? Int == 200,
        "放弃时的取消请求成功后记录 cancel_requested"
    )

    ReliabilityStubURLProtocol.script([
        queued,
        ReliabilityStubURLProtocol.rejection(status: 401),
        ReliabilityStubURLProtocol.rejection(status: 404)
    ])
    _ = await learnFailure(client)
    let cancelFailed = await harness.events("background_response_cancel_failed")
    cancelRequested = await harness.events("background_response_cancel_requested")
    expect(
        cancelFailed.count == 1
            && details(cancelFailed[0])["http_status"] as? Int == 404
            && cancelRequested.count == 1,
        "取消接口返回非 2xx 时记为 cancel_failed，而不是 cancel_requested"
    )

    ReliabilityStubURLProtocol.script([
        queued,
        ReliabilityStubURLProtocol.background(id: responseID, status: "failed"),
        completed
    ])
    _ = await learnFailure(client)
    expect(
        ReliabilityStubURLProtocol.methods == ["POST", "GET"],
        "任务已到终态时不再发送取消请求"
    )

    let deadlineClient = harness.client(session: session, pollInterval: 20_000_000, deadline: 0.1)
    ReliabilityStubURLProtocol.script([queued], thenRepeat: inProgress)
    let deadlineError = await learnFailure(deadlineClient)
    requests = ReliabilityStubURLProtocol.requests
    expect(
        deadlineError?.localizedDescription.contains("did not finish") == true
            && requests.last?.method == "POST" && requests.last?.path == cancelPath
            && requests.filter { $0.method == "POST" }.count == 2,
        "超过总时限后停止轮询并取消后台任务"
    )
    let deadlineEvents = await harness.events("background_response_deadline_exceeded")
    expect(deadlineEvents.count == 1, "诊断日志记录超过总时限")

    do {
        let slowPollClient = harness.client(
            session: session,
            pollInterval: 300_000_000,
            deadline: 0.1
        )
        ReliabilityStubURLProtocol.script([queued, completed])
        let value = try await learn(slowPollClient)
        expect(
            value == "polled" && ReliabilityStubURLProtocol.methods == ["POST", "GET"],
            "时限在等待期间过去时，先读取一次结果再决定是否放弃"
        )
    } catch {
        failures += 1
        print("✗ 总时限后读取结果自检出错：\(error.localizedDescription)")
    }

    let cancelClient = harness.client(session: session, pollInterval: 20_000_000)
    ReliabilityStubURLProtocol.script([queued], thenRepeat: inProgress)
    let task = Task { try await learn(cancelClient) }
    try? await Task.sleep(nanoseconds: 150_000_000)
    task.cancel()
    let cancelledError: Error?
    do {
        _ = try await task.value
        cancelledError = nil
    } catch {
        cancelledError = error
    }
    requests = ReliabilityStubURLProtocol.requests
    cancelRequested = await harness.events("background_response_cancel_requested")
    expect(
        cancelledError is CancellationError
            && requests.last?.path == cancelPath
            && details(cancelRequested.last ?? [:])["reason"] as? String == "cancelled",
        "用户取消时仍会取消 OpenAI 后台任务"
    )
}

/// Real `URLSession` connections against a loopback server: shows that a new session opens a
/// new connection, and what a dropped pooled connection does with and without the rotation.
@MainActor
private func testLoopbackConnections() async {
    guard let server = LoopbackOpenAIServer() else {
        failures += 1
        print("✗ 无法在 127.0.0.1 上启动自检用 HTTP 服务")
        return
    }
    defer { server.stop() }
    let harness = ReliabilityHarness()
    defer { harness.remove() }

    func rotatingTransport(_ clock: ReliabilityClock) -> OpenAITransport {
        let factory = ReliabilitySessionFactory(protocolClasses: nil)
        return OpenAITransport(
            idleThreshold: 45,
            now: { clock.now() },
            makeSession: { factory.make() }
        )
    }

    do {
        let clock = ReliabilityClock()
        let client = harness.client(transport: rotatingTransport(clock), endpoint: server.endpoint)
        _ = try await chat(client, flow: "loopback_rotation")
        clock.advance(20)
        _ = try await chat(client, flow: "loopback_rotation")
        clock.advance(90)
        _ = try await chat(client, flow: "loopback_rotation")
        let requests = server.requests
        expect(
            requests.map(\.connection) == [1, 1, 2]
                && requests.map(\.indexOnConnection) == [1, 2, 1],
            "真实连接：空闲 20 秒复用连接，空闲 90 秒换 session 后新建连接"
        )
        let metrics = await harness.events("request_transaction_metrics", atLeast: 3).map(details)
            .filter { $0["flow"] as? String == "loopback_rotation" }
        expect(
            metrics.map { $0["reused_connection"] as? Bool } == [false, true, false]
                && metrics.map { $0["session_generation"] as? Int } == [1, 1, 2],
            "真实连接：连接指标如实记录是否复用连接"
        )
        expect(
            metrics.allSatisfy {
                ($0["request_body_bytes_sent"] as? Int ?? 0) > 0
                    && ($0["response_body_bytes_received"] as? Int ?? 0) > 0
                    && $0["protocol"] as? String == "http/1.1"
                    && $0["time_to_first_byte_ms"] is Int
            },
            "真实连接：连接指标包含协议、收发字节数和耗时"
        )
    } catch {
        failures += 1
        print("✗ 真实连接轮换自检出错：\(error.localizedDescription)")
    }

    do {
        // Baseline without rotation: one pinned session, as with `URLSession.shared` before.
        server.reset()
        server.dropsReusedConnections = false
        let pinnedSession = URLSession(configuration: .ephemeral)
        defer { pinnedSession.invalidateAndCancel() }
        let client = harness.client(session: pinnedSession, endpoint: server.endpoint)
        _ = try await chat(client, flow: "loopback_pinned")
        server.dropsReusedConnections = true
        _ = try await chat(client, flow: "loopback_pinned")
        let retries = await harness.events("retry_scheduled")
            .filter { details($0)["flow"] as? String == "loopback_pinned" }
        let failure = retries.first?["failure"] as? [String: Any]
        expect(
            server.requests.map(\.dropped) == [false, true, false]
                && retries.count == 1
                && failure?["errorCode"] as? Int == URLError.Code.networkConnectionLost.rawValue,
            "真实连接：不换 session 时，被丢弃的连接会让第一次尝试以 -1005 失败"
        )
    } catch {
        failures += 1
        print("✗ 真实连接基线自检出错：\(error.localizedDescription)")
    }

    do {
        // The connection is dropped while the app thinks it is fresh enough to reuse.
        server.reset()
        server.dropsReusedConnections = false
        let clock = ReliabilityClock()
        let client = harness.client(
            transport: rotatingTransport(clock),
            endpoint: server.endpoint,
            retryDelays: [400_000_000, 400_000_000, 400_000_000]
        )
        _ = try await chat(client, flow: "loopback_drop_chat")
        server.dropsReusedConnections = true
        clock.advance(20)
        let output = try await chat(client, flow: "loopback_drop_chat")
        let retries = await harness.events("retry_scheduled").map(details)
            .filter { $0["flow"] as? String == "loopback_drop_chat" }
        expect(
            output == "loopback"
                && server.requests.map(\.dropped) == [false, true, false]
                && retries.map { $0["retry_delay_ms"] as? Int } == [0]
                && retries.first?["session_replaced"] as? Bool == true,
            "真实连接：复用的连接被丢弃时，Chat 立即在新 session 上重试并成功"
        )

        server.reset()
        server.dropsReusedConnections = false
        _ = try await chat(client, flow: "loopback_drop_idle")
        server.dropsReusedConnections = true
        clock.advance(90)
        _ = try await chat(client, flow: "loopback_drop_idle")
        let idleRetries = await harness.events("retry_scheduled").map(details)
            .filter { $0["flow"] as? String == "loopback_drop_idle" }
        expect(
            server.requests.map(\.dropped) == [false, false] && idleRetries.isEmpty,
            "真实连接：空闲超过阈值后先换 session，被丢弃的连接不会再被用到"
        )
    } catch {
        failures += 1
        print("✗ 真实连接断线自检出错：\(error.localizedDescription)")
    }

    do {
        server.reset()
        server.dropsReusedConnections = false
        let clock = ReliabilityClock()
        let client = harness.client(transport: rotatingTransport(clock), endpoint: server.endpoint)
        _ = try await learn(client)
        server.dropsReusedConnections = true
        clock.advance(90)
        let value = try await learn(client)
        expect(
            value == "loopback" && server.requests.map(\.dropped) == [false, false],
            "真实连接：空闲超过阈值后，Learn 创建请求走新连接并一次成功"
        )

        clock.advance(20)
        let error = await learnFailure(client)
        expect(
            isCreationOutcomeUnknown(error)
                && server.requests.map(\.dropped) == [false, false, true],
            "真实连接：创建请求已到达服务端但没有响应时，不会重发第二个 POST"
        )
    } catch {
        failures += 1
        print("✗ 真实连接创建请求自检出错：\(error.localizedDescription)")
    }
}
