# SwiduxMixpanelAnalytics

**Mixpanel adapter for Swidux's `AnalyticsPlugin`.** Implements `AnalyticsService` against a Mixpanel SDK instance it initializes and owns, ships a recording stand-in for previews and tests, and translates `AnalyticsValue` into Mixpanel's `Properties` payload with no app-level bridging code.

## Why this package

- **Drop-in `AnalyticsService` conformance.** `MixpanelAnalyticsService` forwards `track` / `identify` / `alias` / `reset` / `flush` to the Mixpanel SDK. Empty (or all-null) property dicts are passed as `nil`; nested arrays and dicts are translated recursively. `identify` sends nothing for profile properties it omits, so their saved values stay, and unsets those passed as `.null`.
- **The adapter is the configuration boundary.** Pass the token and any Mixpanel knobs (EU/India residency via HTTPS `serverURL`, opt-out by default, flush interval, automatic events, gzip, super properties, custom device IDs via `deviceIdProvider:`) to `MixpanelAnalyticsService.init`. The adapter owns `Mixpanel.initialize` internally so apps never `import Mixpanel`. Swapping to a different analytics provider is a one-import, one-line change.
- **GDPR controls without re-coupling.** `setOptedOut(_:)` plugs straight into the plugin's `onConsentChange` hook so Mixpanel's own consent switch follows the plugin's gate, and it returns only once the SDK has applied the change. Opting out deletes persisted SQLite event, People, and group queues instead of sending them or leaving them behind on disk; an in-flight batch is not cancelled, and remaining queued batches are stopped. `isOptedOut` answers synchronously, so the plugin's consent state can start out matching Mixpanel's. Logging and geolocation by IP are initializer parameters, and `excludeProperties:` strips named property keys from every event before they are stored or sent.
- **Tests that don't mention Mixpanel.** Test against `SwiduxAnalytics`'s `RecordingAnalyticsService` and your tests stay the same if you change provider. Where code calls Mixpanel's consent controls, `RecordingMixpanelAnalyticsService` records those too and puts opt-ins and opt-outs in the same ordered log as the service calls. No Mixpanel SDK runtime needed.
- **Corrects the SDK's sharp edges.** The Mixpanel SDK applies consent changes late, sends only 50 records per flush, forgets the consent choice on `reset()`, retains queued SQLite records across `reset()` in 6.8.0+, drops super properties after logout, and turns `NSNull` into `"<null>"`. The adapter handles each of these so apps don't have to; the [Service Reference](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/servicereference) has the details.
- **Multiple instances supported.** Pass a unique `instanceName:` to each `MixpanelAnalyticsService` for fan-out to multiple Mixpanel projects. For apps that need to build a `MixpanelInstance` themselves (e.g., `ProxyServerConfig`), `MixpanelAnalyticsService(instance:)` is the documented escape hatch.

## Installation

**Xcode.** File > Add Package Dependencies, paste `https://github.com/HeirloomLogic/SwiduxMixpanelAnalytics`. Add the `SwiduxMixpanelAnalytics` product to your target.

**Package.swift.**

```swift
.package(url: "https://github.com/HeirloomLogic/SwiduxMixpanelAnalytics", from: "2.0.0"),
```

```swift
.product(name: "SwiduxMixpanelAnalytics", package: "SwiduxMixpanelAnalytics"),
```

## Quickstart

Construct the service with your token, wire `AnalyticsPlugin` into `Store(initialState:reducer:plugins:)`, and dispatch events through Swidux — no `import Mixpanel` required.

```swift
import Swidux
import SwiduxAnalytics
import SwiduxMixpanelAnalytics

// 1. Build the service. The adapter owns `Mixpanel.initialize` internally.
let analyticsService = MixpanelAnalyticsService(
    token: "your-mixpanel-token",
    optOutTrackingByDefault: true  // nothing is sent until the user consents
)

// 2. Wire the plugin into the Store. `onConsentChange` keeps Mixpanel's
//    own consent switch in step with `.analytics(.setOptedOut(_:))`.
let analyticsPlugin = AnalyticsPlugin<AppState, AppAction>(
    state: \.analytics,
    extractAction: { if case .analytics(let a) = $0 { a } else { nil } },
    service: analyticsService,
    mapper: analyticsMapper,
    identity: analyticsIdentity,
    onConsentChange: { await analyticsService.setOptedOut($0) }
)

let store = Store(
    initialState: AppState(),
    reducer: appReducer,
    plugins: [analyticsPlugin]
)

// 3. Dispatch
store.send(.analytics(.screenView("Home")))
```

See the [Getting Started](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/gettingstarted) guide for the full walk-through.

## Documentation

Full DocC reference at https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/. Starting points by intent:

- **I want the shortest path to events in Mixpanel** — [Getting Started](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/gettingstarted)
- **I need EU residency, opt-out by default, or multiple instances** — [How to Implement the Service](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/howtoimplementservice)
- **I want to preview / test without Mixpanel** — [How to Preview and Test](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/howtopreviewandtest)
- **I want the API** — [Service Reference](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/servicereference), [Recording Service Reference](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/recordingservicereference)
- **I want to know how `AnalyticsValue` cases land in Mixpanel** — [Value Translation](https://heirloomlogic.github.io/SwiduxMixpanelAnalytics/documentation/swiduxmixpanelanalytics/valuetranslation)

## Requirements

- Swift 6.2 / Xcode 26+
- iOS 18 / macOS 15 / tvOS 18 / watchOS 11 / visionOS 2 / Mac Catalyst 18
- [Swidux](https://github.com/HeirloomLogic/Swidux) 3.0+ (`SwiduxAnalytics` product)
- [Mixpanel Swift SDK](https://github.com/mixpanel/mixpanel-swift) 7.2.0+

## License

MIT — see [LICENSE](LICENSE).
