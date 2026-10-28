import Foundation

// =============================================================================
// RateLimiter.swift
//
// Proactive + reactive throttle for the Canvas REST API.
//
// Canvas rate-limits per access token with a leaky bucket. Empirically the
// bucket starts near **700 units** and every call reports:
//
//   X-Rate-Limit-Remaining: 682.4        (units left, refills over time)
//   X-Request-Cost:         0.13         (what THIS call drew, ~0.02–5)
//
// When the bucket is exhausted Canvas answers `403 Forbidden` with the body
// `Rate Limit Exceeded` (note: a *200-style* 403, not an auth failure), and
// under sustained pressure `429 Too Many Requests` with `Retry-After`.
//
// This actor:
//   * throttles *before* sending once `remaining` drops under a low-water mark,
//     so a burst decays into a trickle instead of slamming into a 403 wall;
//   * on 403(rate-limit)/429/503 arms an escalating exponential backoff with
//     jitter, honouring `Retry-After` when present but **clamped** — a hostile
//     `Retry-After: 86400` must not park a sync for a day (matches the Python
//     downloader's `MAX_RETRY_AFTER_SECONDS = 120`).
//
// All mutable state lives on the actor. `now`, `jitter` and `sleeper` are
// injectable `@Sendable` closures so tests can run the whole state machine on a
// virtual clock with zero real sleeping.
// =============================================================================

// MARK: - TokenBucketRateLimiter

public actor TokenBucketRateLimiter {

    // MARK: Configuration

    public struct Configuration: Sendable {
        /// Nominal full bucket size. Informational — used only to bound
        /// `remaining` readings that look corrupt.
        public var fullBucket: Double
        /// Start throttling proactively once `remaining` falls below this.
        public var lowRemaining: Double
        /// Below this, apply the maximum proactive delay to every call.
        public var criticalRemaining: Double
        /// Ceiling on a single proactive (pre-send) sleep.
        public var maxProactiveDelay: TimeInterval
        /// First step of the reactive exponential backoff (`base * 2^(n-1)`).
        public var baseDelay: TimeInterval
        /// Hard ceiling on any reactive backoff / `Retry-After` wait.
        public var maxBackoff: TimeInterval
        /// Jitter as a fraction of the computed backoff (`0.3` → up to +30%).
        public var jitterFraction: Double

        public init(fullBucket: Double = 700,
                    lowRemaining: Double = 150,
                    criticalRemaining: Double = 50,
                    maxProactiveDelay: TimeInterval = 10,
                    baseDelay: TimeInterval = 1,
                    maxBackoff: TimeInterval = 120,
                    jitterFraction: Double = 0.3) {
            self.fullBucket = fullBucket
            self.lowRemaining = lowRemaining
            self.criticalRemaining = criticalRemaining
            self.maxProactiveDelay = maxProactiveDelay
            self.baseDelay = baseDelay
            self.maxBackoff = maxBackoff
            self.jitterFraction = jitterFraction
        }

        public static let `default` = Configuration()
    }

    // MARK: Stored state

    private let configuration: Configuration
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double            // returns 0...1
    private let sleeper: @Sendable (TimeInterval) async throws -> Void

    private var remaining: Double?
    private var lastRequestCost: Double?
    private var lastRetryAfter: TimeInterval?
    private var observedAt: Date
    private var requestsSent = 0
    /// Wall-clock instant before which `willSend()` must block. Set by a 403/429/503.
    private var penaltyUntil: Date?
    /// Count of consecutive throttling responses; drives backoff escalation.
    private var escalation: Int = 0

    // MARK: Init

    public init(configuration: Configuration = .default,
                now: @Sendable @escaping () -> Date = { Date() },
                jitter: @Sendable @escaping () -> Double = { Double.random(in: 0...1) },
                sleeper: (@Sendable (TimeInterval) async throws -> Void)? = nil) {
        self.configuration = configuration
        self.now = now
        self.jitter = jitter
        self.sleeper = sleeper ?? { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
        self.observedAt = now()
    }

    // MARK: Snapshot

    /// Current observed rate-limit state, safe to surface in the UI.
    public var snapshot: RateLimitSnapshot {
        RateLimitSnapshot(remaining: remaining,
                          lastRequestCost: lastRequestCost,
                          retryAfter: lastRetryAfter,
                          observedAt: observedAt,
                          requestsSent: requestsSent)
    }

    // MARK: Pre-send gate

    /// Call immediately before issuing a request. Blocks for:
    ///   1. any armed penalty window from a prior 403/429/503, then
    ///   2. a proactive slice sized to how close the bucket is to empty.
    ///
    /// Never throws: a cancelled sleep simply returns early, and callers are
    /// expected to `try Task.checkCancellation()` around their request anyway.
    ///
    /// A served penalty window short-circuits the proactive slice: Canvas's own
    /// `Retry-After` (or our escalating backoff) already over-covers the
    /// recovery, so stacking another proactive pause on top just wastes time.
    public func willSend() async {
        requestsSent += 1
        if let until = penaltyUntil {
            penaltyUntil = nil
            let delta = until.timeIntervalSince(now())
            if delta > 0 {
                await sleep(min(delta, configuration.maxBackoff))
            }
            return
        }

        guard let remaining else { return }
        let cfg = configuration
        if remaining <= cfg.criticalRemaining {
            await sleep(cfg.maxProactiveDelay)
        } else if remaining < cfg.lowRemaining {
            let span = max(1, cfg.lowRemaining - cfg.criticalRemaining)
            let fraction = max(0, min(1, (cfg.lowRemaining - remaining) / span))
            let delay = fraction * cfg.maxProactiveDelay
            if delay > 0.001 { await sleep(delay) }
        }
    }

    // MARK: Response observation

    /// Fold a Canvas response's headers/status into the limiter state.
    ///
    /// - Parameters:
    ///   - response: the `HTTPURLResponse` for the just-completed call.
    ///   - body: response body, when available — needed to recognise the
    ///     `403 Forbidden` + `Rate Limit Exceeded` shape (a 403 without that
    ///     marker is a genuine permission error and is left alone here).
    public func observe(_ response: HTTPURLResponse, body: Data?) {
        observedAt = now()

        if let raw = response.value(forHTTPHeaderField: "X-Rate-Limit-Remaining"),
           let value = Double(raw.trimmingCharacters(in: .whitespaces)) {
            remaining = min(value, configuration.fullBucket * 2)
        }
        if let raw = response.value(forHTTPHeaderField: "X-Request-Cost"),
           let value = Double(raw.trimmingCharacters(in: .whitespaces)) {
            lastRequestCost = value
        }

        let status = response.statusCode
        let throttled = status == 429
            || (status == 403 && Self.isRateLimitBody(body, response: response))

        if throttled {
            escalation += 1
            let headerRetry = response.value(forHTTPHeaderField: "Retry-After")
                .flatMap { Self.parseRetryAfter($0, relativeTo: now()) }
            lastRetryAfter = headerRetry
            let base = headerRetry ?? exponentialBackoff(attempt: escalation)
            // Add jitter only to our *own* computed backoff; a server-chosen
            // Retry-After is taken as-is (then clamped).
            let withJitter = headerRetry == nil
                ? base + base * configuration.jitterFraction * clampedJitter()
                : base
            armPenalty(seconds: withJitter)
        } else if (200...299).contains(status) {
            escalation = 0
            lastRetryAfter = nil
        }
        // 5xx (non-503): escalation is left intact; the client calls
        // `registerRetryableFailure` when it decides to retry.
    }

    /// Arm a backoff before the next retry of a transport error or a plain 5xx.
    /// `attempt` is 1-based (first retry == 1).
    public func registerRetryableFailure(attempt: Int, retryAfter: TimeInterval? = nil) {
        escalation = max(escalation, attempt)
        let base = retryAfter ?? exponentialBackoff(attempt: attempt)
        lastRetryAfter = retryAfter
        let withJitter = retryAfter == nil
            ? base + base * configuration.jitterFraction * clampedJitter()
            : base
        armPenalty(seconds: withJitter)
    }

    /// Forget all observed state (e.g. when switching accounts).
    public func reset() {
        remaining = nil
        lastRequestCost = nil
        lastRetryAfter = nil
        penaltyUntil = nil
        escalation = 0
        observedAt = now()
    }

    // MARK: Internals

    private func armPenalty(seconds: TimeInterval) {
        let clamped = min(max(0, seconds), configuration.maxBackoff)
        let until = now().addingTimeInterval(clamped)
        penaltyUntil = penaltyUntil.map { max($0, until) } ?? until
    }

    private func exponentialBackoff(attempt: Int) -> TimeInterval {
        let raw = configuration.baseDelay * pow(2, Double(max(0, attempt - 1)))
        return min(raw, configuration.maxBackoff)
    }

    private func clampedJitter() -> Double {
        max(0, min(1, jitter()))
    }

    private func sleep(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        // Cancellation surfaces to callers via their own `Task.checkCancellation`.
        try? await sleeper(seconds)
    }

    // MARK: Header parsing (pure, static — reused by CanvasAPIClient)

    /// True when a response is Canvas's "bucket empty" signal:
    /// `429`, or `403` whose body contains `Rate Limit Exceeded`, or any status
    /// carrying `X-Rate-Limit-Remaining: 0`.
    public static func isRateLimitBody(_ body: Data?, response: HTTPURLResponse) -> Bool {
        if let raw = response.value(forHTTPHeaderField: "X-Rate-Limit-Remaining"),
           let value = Double(raw.trimmingCharacters(in: .whitespaces)),
           value <= 0 {
            return true
        }
        guard let body, let text = String(data: body, encoding: .utf8) else { return false }
        return text.range(of: "Rate Limit Exceeded", options: .caseInsensitive) != nil
    }

    /// Whole/fractional seconds to wait from a `Retry-After` header.
    ///
    /// RFC 7231 allows either a delta-seconds integer or an HTTP-date. A value
    /// that is not a usable positive number returns `nil` so the caller falls
    /// back to its own backoff. **Not** clamped here — the caller clamps to
    /// `Configuration.maxBackoff`.
    public static func parseRetryAfter(_ raw: String, relativeTo reference: Date = Date()) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = TimeInterval(trimmed) {
            return seconds > 0 ? seconds : nil
        }

        if let date = Self.httpDateFormatter.date(from: trimmed) {
            let delta = date.timeIntervalSince(reference)
            return delta > 0 ? delta : nil
        }
        return nil
    }

    /// RFC 7231 IMF-fixdate. `DateFormatter` is thread-safe for concurrent
    /// parsing, so a single shared instance is fine here.
    private static let httpDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
}
