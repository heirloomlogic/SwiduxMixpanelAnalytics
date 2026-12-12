//
//  RecordingMixpanelAnalyticsService.swift
//  SwiduxMixpanelAnalytics
//
//  Recording stand-in for MixpanelAnalyticsService in previews and tests.
//

public import SwiduxAnalytics
import Synchronization

/// Recording stand-in for ``MixpanelAnalyticsService``, for SwiftUI previews
/// and Swift Testing suites.
///
/// The five `AnalyticsService` calls go to ``recorder``, a
/// `RecordingAnalyticsService` from `SwiduxAnalytics`, so assertions about
/// them read the same as they would for any other provider. This type adds
/// recorded versions of the Mixpanel-only consent controls.
///
/// Opting in or out also records `.setOptedOut(_:)` in `recorder.calls`, so
/// one ordered log shows consent changes next to the service calls. Wire
/// ``setOptedOut(_:)`` as the plugin's `onConsentChange` hook exactly as for
/// the real service.
///
/// Service calls and consent mutations are serialized in FIFO arrival order
/// across both this wrapper and ``recorder``, so concurrent calls never invert
/// ``isOptedOut`` relative to the final `.setOptedOut(_:)` entry in
/// `recorder.calls`.
///
/// The recorder keeps every call, including ones the real service would
/// drop while opted out. Assert consent through ``isOptedOut`` or
/// the `.setOptedOut` entries, not the absence of events.
///
/// > Warning: The recorder's log grows without limit, so this is not a
/// > production service. `RecordingAnalyticsService` logs a fault at init
/// > in Release builds.
public actor RecordingMixpanelAnalyticsService: AnalyticsService {
    /// The arguments of one ``optInTracking(distinctID:properties:)`` call.
    public struct OptInCall: Sendable, Equatable, Hashable {
        /// The distinct ID passed to opt-in, or `nil`.
        public let distinctID: String?
        /// The `$opt_in` event properties passed to opt-in, or `nil`.
        public let properties: [String: AnalyticsValue]?

        /// Creates a record, e.g. as the expected value in an assertion.
        public init(distinctID: String? = nil, properties: [String: AnalyticsValue]? = nil) {
            self.distinctID = distinctID
            self.properties = properties
        }
    }

    /// Records every `AnalyticsService` call and every consent change, in
    /// arrival order.
    public let recorder: RecordingAnalyticsService

    /// Every ``optInTracking(distinctID:properties:)`` call, in order.
    public private(set) var optInCalls: [OptInCall] = []

    /// The state set by the last opt-in or opt-out, or the `optedOut` passed
    /// to init if neither has been called. Synchronous, like
    /// ``MixpanelAnalyticsService/isOptedOut``.
    public nonisolated var isOptedOut: Bool {
        optedOut.withLock { $0 }
    }

    private let optedOut: Mutex<Bool>
    private var pendingOp: Task<Void, Never>?

    /// Creates a recording service.
    ///
    /// - Parameters:
    ///   - optedOut: The initial opt-out state, standing in for the
    ///     real service's `optOutTrackingByDefault`. Defaults to `false`.
    ///   - recorder: Underlying recorder receiving service calls and consent
    ///     events. Defaults to a fresh `RecordingAnalyticsService()`.
    public init(
        optedOut: Bool = false,
        recorder: RecordingAnalyticsService = RecordingAnalyticsService()
    ) {
        self.optedOut = Mutex(optedOut)
        self.recorder = recorder
    }

    /// Records the call in ``recorder``.
    public func track(_ event: AnalyticsEvent) async {
        let recorder = self.recorder
        await serialize {
            await recorder.track(event)
        }
    }

    /// Records the call in ``recorder``.
    public func identify(userID: String, properties: [String: AnalyticsValue]) async {
        let recorder = self.recorder
        await serialize {
            await recorder.identify(userID: userID, properties: properties)
        }
    }

    /// Records the call in ``recorder``.
    public func alias(newID: String, previousID: String?) async {
        let recorder = self.recorder
        await serialize {
            await recorder.alias(newID: newID, previousID: previousID)
        }
    }

    /// Records the call in ``recorder``.
    public func reset() async {
        let recorder = self.recorder
        await serialize {
            await recorder.reset()
        }
    }

    /// Records the call in ``recorder``.
    public func flush() async {
        let recorder = self.recorder
        await serialize {
            await recorder.flush()
        }
    }

    /// Calls ``optOutTracking()`` for `true` and ``optInTracking(distinctID:properties:)``
    /// for `false`, as the real service does.
    public func setOptedOut(_ optedOut: Bool) async {
        if optedOut {
            await optOutTracking()
        } else {
            await optInTracking()
        }
    }

    /// Sets ``isOptedOut`` and records `.setOptedOut(true)` in ``recorder``.
    public func optOutTracking() async {
        await serialize {
            await self.recordOptOut()
        }
    }

    /// Appends to ``optInCalls``, clears ``isOptedOut``, and records
    /// `.setOptedOut(false)` in ``recorder``.
    public func optInTracking(
        distinctID: String? = nil,
        properties: [String: AnalyticsValue]? = nil
    ) async {
        let call = OptInCall(distinctID: distinctID, properties: properties)
        await serialize {
            await self.recordOptIn(call)
        }
    }

    /// Clears recorded ``optInCalls`` and clears ``recorder`` so tests can
    /// isolate phases. Does not change ``isOptedOut``.
    public func clear() async {
        await serialize {
            await self.performClear()
        }
    }

    // MARK: - Helpers

    private func recordOptOut() async {
        optedOut.withLock { $0 = true }
        await recorder.setOptedOut(true)
    }

    private func recordOptIn(_ call: OptInCall) async {
        optInCalls.append(call)
        optedOut.withLock { $0 = false }
        await recorder.setOptedOut(false)
    }

    private func performClear() async {
        optInCalls.removeAll()
        await recorder.clear()
    }

    private func serialize(_ work: @escaping @Sendable () async -> Void) async {
        let previous = pendingOp
        let task = Task {
            await previous?.value
            await work()
        }
        pendingOp = task
        await task.value
        if pendingOp == task {
            pendingOp = nil
        }
    }
}
