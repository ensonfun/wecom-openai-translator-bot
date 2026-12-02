import Foundation

/// Owns the `URLSession` used for OpenAI requests and replaces it after an idle gap.
///
/// A connection that has sat unused in the pool for about a minute is often already gone on the
/// network path, and the first request that reuses it fails. Connection pools belong to a
/// session, so a new session guarantees a new connection.
public final class OpenAITransport: @unchecked Sendable {
    public static let shared = OpenAITransport()
    public static let defaultIdleThreshold: TimeInterval = 45

    public struct Lease: @unchecked Sendable {
        public let session: URLSession
        public let generation: Int
        /// Time since the previous OpenAI network activity; `nil` for the first request.
        public let idleMilliseconds: Int?
        /// Whether this lease was the first one handed out for its session.
        public let openedSession: Bool
    }

    private let lock = NSLock()
    private let makeSession: (@Sendable () -> URLSession)?
    private let now: @Sendable () -> TimeInterval
    private let idleThreshold: TimeInterval
    private var session: URLSession
    private var generation = 1
    private var sessionHasBeenLeased = false
    private var lastActivity: TimeInterval?
    private var leaseCounts: [Int: Int] = [:]
    private var retiredSessions: [Int: URLSession] = [:]

    public init(
        idleThreshold: TimeInterval = OpenAITransport.defaultIdleThreshold,
        now: @escaping @Sendable () -> TimeInterval = OpenAITransport.continuousUptime,
        makeSession: @escaping @Sendable () -> URLSession = {
            URLSession(configuration: .default)
        }
    ) {
        self.idleThreshold = idleThreshold
        self.now = now
        self.makeSession = makeSession
        self.session = makeSession()
    }

    /// Wraps a session owned by the caller. It is never replaced or invalidated.
    public init(fixedSession: URLSession) {
        self.idleThreshold = .infinity
        self.now = OpenAITransport.continuousUptime
        self.makeSession = nil
        self.session = fixedSession
    }

    /// Counts time spent asleep, unlike `ProcessInfo.systemUptime`: no pooled connection
    /// survives a sleep.
    @Sendable
    public static func continuousUptime() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    public var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// Returns the session to send the next request on, replacing it first when the last
    /// activity is older than the idle threshold. Every lease must be released.
    public func acquire() -> Lease {
        lock.lock()
        let timestamp = now()
        let idle = lastActivity.map { max(0, timestamp - $0) }
        var sessionToInvalidate: URLSession?
        if let idle, idle > idleThreshold, sessionHasBeenLeased {
            sessionToInvalidate = replaceSessionLocked()
        }
        lastActivity = timestamp
        let openedSession = !sessionHasBeenLeased
        sessionHasBeenLeased = true
        leaseCounts[generation, default: 0] += 1
        let lease = Lease(
            session: session,
            generation: generation,
            idleMilliseconds: idle.map { Int(($0 * 1_000).rounded()) },
            openedSession: openedSession
        )
        lock.unlock()
        sessionToInvalidate?.finishTasksAndInvalidate()
        return lease
    }

    /// Does not count as activity: a lease can outlive its request, for example across a
    /// retry delay, while the connection sits idle.
    public func release(_ lease: Lease) {
        lock.lock()
        var sessionToInvalidate: URLSession?
        let remaining = (leaseCounts[lease.generation] ?? 1) - 1
        if remaining > 0 {
            leaseCounts[lease.generation] = remaining
        } else {
            leaseCounts[lease.generation] = nil
            sessionToInvalidate = retiredSessions.removeValue(forKey: lease.generation)
        }
        lock.unlock()
        sessionToInvalidate?.finishTasksAndInvalidate()
    }

    public func markActivity() {
        lock.lock()
        lastActivity = now()
        lock.unlock()
    }

    /// Makes the next request use a new session after a connection on `generation` failed.
    /// Callers that saw the same session fail replace it only once. Returns whether the next
    /// request will run on a different session than `generation`.
    @discardableResult
    public func retire(generation failedGeneration: Int) -> Bool {
        lock.lock()
        var sessionToInvalidate: URLSession?
        if failedGeneration == generation {
            sessionToInvalidate = replaceSessionLocked()
        }
        let replaced = failedGeneration != generation
        lock.unlock()
        sessionToInvalidate?.finishTasksAndInvalidate()
        return replaced
    }

    /// A session is invalidated only once no request is being started on it: creating a task
    /// on an invalidated session raises an exception. Requests already running on it finish.
    private func replaceSessionLocked() -> URLSession? {
        guard let makeSession else { return nil }
        let previous = session
        let previousGeneration = generation
        session = makeSession()
        generation += 1
        sessionHasBeenLeased = false
        if (leaseCounts[previousGeneration] ?? 0) > 0 {
            retiredSessions[previousGeneration] = previous
            return nil
        }
        return previous
    }
}

/// Per-task delegate that forwards the task's metrics; it never sees request or response
/// content.
final class OpenAITaskMetricsObserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let handler: @Sendable (URLSessionTaskMetrics) -> Void

    init(handler: @escaping @Sendable (URLSessionTaskMetrics) -> Void) {
        self.handler = handler
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        handler(metrics)
    }
}

enum OpenAITransactionMetrics {
    /// One entry per transaction: connection reuse, protocol, byte counts and timings only.
    static func details(from metrics: URLSessionTaskMetrics) -> [[String: DiagnosticValue]] {
        // A cache lookup is reported as a transaction of its own; it uses no connection.
        let transactions = metrics.transactionMetrics.filter {
            $0.resourceFetchType != .localCache
        }
        return transactions.enumerated().map { index, transaction in
            var details: [String: DiagnosticValue] = [
                "transaction_index": .integer(index + 1),
                "transaction_count": .integer(transactions.count),
                "redirect_count": .integer(metrics.redirectCount),
                "task_duration_ms": .integer(milliseconds(metrics.taskInterval.duration)),
                "fetch_type": .string(fetchType(transaction.resourceFetchType)),
                "reused_connection": .boolean(transaction.isReusedConnection),
                "proxy_connection": .boolean(transaction.isProxyConnection),
                "protocol": .string(transaction.networkProtocolName ?? "unknown"),
                "request_header_bytes_sent": .integer(
                    Int(transaction.countOfRequestHeaderBytesSent)
                ),
                "request_body_bytes_sent": .integer(
                    Int(transaction.countOfRequestBodyBytesSent)
                ),
                "response_header_bytes_received": .integer(
                    Int(transaction.countOfResponseHeaderBytesReceived)
                ),
                "response_body_bytes_received": .integer(
                    Int(transaction.countOfResponseBodyBytesReceived)
                )
            ]
            if let localPort = transaction.localPort {
                details["local_port"] = .integer(localPort)
            }
            let intervals: [(String, Date?, Date?)] = [
                ("dns_ms", transaction.domainLookupStartDate, transaction.domainLookupEndDate),
                ("connect_ms", transaction.connectStartDate, transaction.connectEndDate),
                (
                    "tls_ms",
                    transaction.secureConnectionStartDate,
                    transaction.secureConnectionEndDate
                ),
                ("request_send_ms", transaction.requestStartDate, transaction.requestEndDate),
                (
                    "time_to_first_byte_ms",
                    transaction.requestStartDate,
                    transaction.responseStartDate
                ),
                ("response_ms", transaction.responseStartDate, transaction.responseEndDate),
                ("transaction_ms", transaction.fetchStartDate, transaction.responseEndDate)
            ]
            for (name, start, end) in intervals {
                if let start, let end {
                    details[name] = .integer(milliseconds(end.timeIntervalSince(start)))
                }
            }
            return details
        }
    }

    private static func fetchType(
        _ type: URLSessionTaskMetrics.ResourceFetchType
    ) -> String {
        switch type {
        case .networkLoad: return "network_load"
        case .serverPush: return "server_push"
        case .localCache: return "local_cache"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int {
        max(0, Int((seconds * 1_000).rounded()))
    }
}
