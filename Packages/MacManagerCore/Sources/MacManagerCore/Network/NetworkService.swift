import Foundation
import Observation

@MainActor @Observable
public final class NetworkService {
    public private(set) var environment = NetworkEnvironment(online: false)
    public private(set) var state: PublicIPState = .waiting
    public private(set) var publicAddress: String?
    public private(set) var observedAt: Date?
    public private(set) var enabled: Bool
    public private(set) var refreshIntervalSeconds: Double = 900
    private enum Deadline { case fixed, periodic, failureRetry }
    @ObservationIgnored private var deadline = Deadline.fixed
    public var nextRefreshDeadline: TimeInterval? {
        enabled && !suspended && receivedEnvironment && environment.online && request == nil ? nextAttempt : nil
    }
    /// Updates the regular lookup cadence without replacing a route-change or cancellation deadline.
    /// A failure retry can only move earlier, so that it never waits longer than the new cadence.
    public func setRefreshInterval(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 30 else { return }
        refreshIntervalSeconds = seconds
        guard let lastAttempt else { return }
        switch deadline {
        case .fixed: break
        case .periodic: nextAttempt = lastAttempt + seconds
        case .failureRetry: nextAttempt = min(nextAttempt, lastAttempt + seconds)
        }
    }
    @ObservationIgnored private let lookup: @Sendable () async throws -> String
    @ObservationIgnored private let diagnostics: DiagnosticsStore?
    @ObservationIgnored private var request: Task<String, Error>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastAttempt: TimeInterval?
    @ObservationIgnored private var nextAttempt: TimeInterval = 0
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var receivedEnvironment = false
    @ObservationIgnored private var suspended = false

    /// Accepts an injectable public address lookup and optional diagnostic recorder.
    public init(enabled: Bool = true, diagnostics: DiagnosticsStore? = nil,
                lookup: @escaping @Sendable () async throws -> String = PublicIPClient.lookup) {
        self.enabled = enabled; self.diagnostics = diagnostics; self.lookup = lookup
        if !enabled { state = .disabled }
    }

    public func update(_ environment: NetworkEnvironment, now: TimeInterval) {
        guard !receivedEnvironment || environment != self.environment else { return }
        let first = !receivedEnvironment
        let routeChanged = !self.environment.sharesPublicRoute(with: environment)
        receivedEnvironment = true
        self.environment = environment
        guard first || routeChanged else { return }
        invalidate()
        state = restingState
        nextAttempt = max(now + (first ? 0 : 2), (lastAttempt ?? -.infinity) + 30)
    }

    /// Clears route-dependent public data immediately while keeping the last local interface snapshot.
    public func pathChanged(now: TimeInterval, online: Bool? = nil) {
        if let online, online != environment.online {
            environment = NetworkEnvironment(online: online, addresses: environment.addresses,
                                             primary: environment.primary, tunnels: environment.tunnels,
                                             route: environment.route, vpnIPv4State: environment.vpnIPv4State)
        }
        invalidate(); state = restingState
        nextAttempt = max(now + 2, (lastAttempt ?? -.infinity) + 30)
    }

    public func setEnabled(_ enabled: Bool, now: TimeInterval) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        invalidate(); state = restingState
        nextAttempt = max(now, (lastAttempt ?? -.infinity) + 30)
    }

    public func setSuspended(_ suspended: Bool, now: TimeInterval) {
        guard suspended != self.suspended else { return }
        self.suspended = suspended
        invalidate(); state = restingState
        nextAttempt = max(now + 2, (lastAttempt ?? -.infinity) + 30)
    }

    public func refreshIsDue(at now: TimeInterval) -> Bool {
        enabled && !suspended && receivedEnvironment && environment.online && request == nil && now >= nextAttempt
    }

    /// Starts one lookup for the current online environment. Publishes only validated results
    /// from the current generation and treats cancellation as a deferred retry.
    public func refresh(now: TimeInterval, manual: Bool = false) async {
        guard !Task.isCancelled, enabled, !suspended, receivedEnvironment, environment.online, request == nil,
              manual || now >= nextAttempt else { return }
        lastAttempt = now; nextAttempt = now + refreshIntervalSeconds; deadline = .periodic
        publicAddress = nil; observedAt = nil; state = .loading
        let token = generation
        let task = Task {
            try Task.checkCancellation()
            return try await lookup()
        }
        request = task
        defer { if generation == token { request = nil } }
        do {
            let address = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard generation == token else { return }
            try Task.checkCancellation()
            guard IPv4.isPublic(address) else { throw PublicIPClient.Failure.invalidResponse }
            publicAddress = address; observedAt = Date(); state = .available
            consecutiveFailures = 0
        } catch {
            guard generation == token else { return }
            if Task.isCancelled || task.isCancelled {
                deadline = .fixed
                nextAttempt = now + 30
                state = restingState
                return
            }
            let kind: String
            if error is PublicIPClient.Failure { kind = "invalidResponse" }
            else if let error = error as? URLError, error.code == .timedOut { kind = "timeout" }
            else if let error = error as? URLError, [.notConnectedToInternet, .networkConnectionLost].contains(error.code) {
                kind = "offline"
            } else { kind = "transport" }
            diagnostics?.record(.network, kind: kind)
            MacManagerLog.network.error("Public address lookup failed: \(kind, privacy: .public)")
            state = .failed
            scheduleFailureRetry(after: now)
        }
    }

    /// Retries after 60, 120, 240... seconds, never waiting longer than the regular interval.
    private func scheduleFailureRetry(after now: TimeInterval) {
        let delay = 60 * pow(2, Double(min(consecutiveFailures, 10)))
        consecutiveFailures += 1
        deadline = .failureRetry
        nextAttempt = now + min(delay, refreshIntervalSeconds)
    }

    private var restingState: PublicIPState {
        if !enabled { return .disabled }
        if suspended { return .suspended }
        return environment.online ? .waiting : .offline
    }

    private func invalidate() {
        deadline = .fixed; consecutiveFailures = 0
        generation += 1; request?.cancel(); request = nil
        publicAddress = nil; observedAt = nil
    }
}
