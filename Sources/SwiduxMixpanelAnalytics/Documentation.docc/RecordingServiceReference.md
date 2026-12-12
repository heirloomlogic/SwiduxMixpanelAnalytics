# Recording Service Reference

API reference for ``RecordingMixpanelAnalyticsService``, the recording stand-in for ``MixpanelAnalyticsService`` in SwiftUI previews and Swift Testing suites.

## Overview

`RecordingMixpanelAnalyticsService` is an actor that conforms to `AnalyticsService`. It sends the five service calls to a `RecordingAnalyticsService` from `SwiduxAnalytics`, exposed as ``RecordingMixpanelAnalyticsService/recorder``, and records the Mixpanel-only consent controls itself. Assertions on `recorder` are the same ones you would write for any other provider, so they don't change if the app moves off Mixpanel.

It never creates a Mixpanel instance, so previews run without a token or network. It is not a production service: the log grows without limit, and `RecordingAnalyticsService` logs a fault at init in Release builds.

For usage examples, see <doc:HowToPreviewAndTest>.

## Types

### ``RecordingMixpanelAnalyticsService``

```swift
public actor RecordingMixpanelAnalyticsService: AnalyticsService {
    public init(
        optedOut: Bool = false,
        recorder: RecordingAnalyticsService = RecordingAnalyticsService()
    )

    public let recorder: RecordingAnalyticsService

    public nonisolated var isOptedOut: Bool { get }
    public func setOptedOut(_ optedOut: Bool) async
    public func optOutTracking() async
    public func optInTracking(distinctID: String? = nil, properties: [String: AnalyticsValue]? = nil) async
    public func clear() async

    public private(set) var optInCalls: [OptInCall]

    public struct OptInCall: Sendable, Equatable, Hashable {
        public init(distinctID: String? = nil, properties: [String: AnalyticsValue]? = nil)
        public let distinctID: String?
        public let properties: [String: AnalyticsValue]?
    }
}
```

#### Recorded state

- `recorder.calls` has every `track`, `identify`, `alias`, `reset`, and `flush` call, plus a `.setOptedOut(_:)` entry for each opt-in and opt-out, in arrival order. The recorder's other properties are in Swidux's [Plugin Analytics Reference](https://heirloomlogic.github.io/Swidux/documentation/swidux/pluginanalyticsreference).
- `optInCalls` has the `(distinctID, properties)` pair from every `optInTracking(distinctID:properties:)` call.
- `isOptedOut` is the state set by the last opt-in or opt-out.
- `clear()` resets both `optInCalls` and `recorder` while keeping `isOptedOut` intact.

`isOptedOut` is synchronous, like the real service's. Every other accessor is `async`, so read those with `await`. The record types have public initializers for building expected values: `#expect(await service.optInCalls == [.init(distinctID: "user-1")])`.

#### Consent and concurrency

`init(optedOut:recorder:)` stands in for the real service's `optOutTrackingByDefault` and optionally accepts an existing `RecordingAnalyticsService`. ``RecordingMixpanelAnalyticsService/setOptedOut(_:)`` routes to `optOutTracking()` or `optInTracking()` as the real service does, so the same `onConsentChange: { await service.setOptedOut($0) }` wiring works for both. Every service call, consent change, and `clear()` runs through a FIFO serialization queue across both `RecordingMixpanelAnalyticsService` and `recorder`, preventing concurrent calls from inverting `isOptedOut` against the final `.setOptedOut(_:)` entry.

#### Determinism

The service holds no buffers and adds no latency. Every call is recorded before it returns. Await the store's `flush()` before asserting, because the plugin queues service calls and runs them one at a time.

The recorder keeps calls the real service drops: a blank `identify` `userID`, a blank `alias` `newID` (see <doc:ServiceReference>), and anything sent while opted out. Assert consent through `isOptedOut` or the `.setOptedOut` entries, not by the absence of events.

## See Also

- <doc:HowToPreviewAndTest>
- <doc:ServiceReference>
