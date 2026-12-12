//
//  MixpanelAnalyticsService.swift
//  SwiduxMixpanelAnalytics
//

import Foundation
public import Mixpanel
import SQLite3
public import SwiduxAnalytics
import Synchronization
import os

/// `AnalyticsService` conformer that owns and forwards to a Mixpanel SDK
/// instance.
///
/// The adapter is the configuration boundary: pass the token and any other
/// Mixpanel knobs to ``init(token:trackAutomaticEvents:flushInterval:instanceName:optOutTrackingByDefault:useUniqueDistinctId:deviceIdProvider:superProperties:serverURL:useGzipCompression:excludeProperties:loggingEnabled:useIPAddressForGeoLocation:)``
/// and the app never needs to `import Mixpanel`. The initializer is the same
/// on every platform; it builds a `MixpanelOptions` and calls
/// `Mixpanel.initialize(options:)`.
///
/// ```swift
/// let service = MixpanelAnalyticsService(
///     token: Secrets.mixpanelAPIKey,
///     optOutTrackingByDefault: true
/// )
/// ```
///
/// The SDK applies most calls later, on its own serial queue, while checking
/// the opt-out flag on the caller's thread. The adapter papers over the gaps
/// that leaves: consent changes take effect before their `async` call
/// returns, `flush()` drains the whole queue, `reset()` keeps both queued
/// events and the user's consent choice, and opting out (as well as opting back
/// in) deletes persisted SQLite queues so withdrawn data cannot ship later.
///
/// The struct is `@unchecked Sendable`: `MixpanelInstance` serializes its
/// tracking work on internal queues, and every copy of the service shares one
/// SDK instance. The exceptions are `loggingEnabled` and
/// `useIPAddressForGeoLocation`: the initializer writes them (when they differ
/// from the instance's current settings) to SDK properties that are not
/// synchronized, while the SDK's queues may still be running work for the
/// instance. To avoid the Debug super-property read inside Mixpanel's logger,
/// init-time `superProperties` are registered after `loggingEnabled` is set.
/// Flushes read the geolocation setting on the SDK's network queue, so a second
/// service with the same name can write it during a flush.
public struct MixpanelAnalyticsService: AnalyticsService, @unchecked Sendable {
    private let instance: MixpanelInstance
    /// Init-time super properties, re-registered whenever the SDK drops them
    /// (it clears them on `reset()` and opt-out, and ignores them when the
    /// instance starts opted out).
    private let superProperties: Properties?
    private let session: Session
    /// Resolves once the SDK has applied `optOutTrackingByDefault`; `nil` when
    /// there is nothing pending. See `awaitDefaultOptOut(of:)`.
    private let defaultOptOut: Task<Void, Never>?

    /// Initializes Mixpanel with the given token and wraps the resulting
    /// instance.
    ///
    /// Parameters mirror `MixpanelOptions`; the `superProperties` map is typed
    /// as `[String: AnalyticsValue]` so the app does not need to reference
    /// `MixpanelType`.
    ///
    /// > Important: The Mixpanel SDK keys instances by `instanceName` (falling
    /// > back to `token`). Constructing a second service with the same name
    /// > returns the *existing* SDK instance, and none of the options passed to
    /// > `Mixpanel.initialize` take effect. The new service is still a separate
    /// > adapter: settings the adapter applies itself do reach the shared
    /// > instance, and the state it keeps is its own, not shared with the first
    /// > service. For example, it writes `loggingEnabled: true` and
    /// > `useIPAddressForGeoLocation: false` to the instance. After its
    /// > `reset()` or opt-in, the instance carries this service's
    /// > `superProperties`, or none. With `optOutTrackingByDefault: true` and
    /// > no stored consent choice, it reports ``isOptedOut`` as `true`, even if
    /// > the instance is opted in, until a flush it starts on the instance
    /// > completes, and its consent, `identify`, `alias`, and `reset()` calls
    /// > wait for that flush. Construct the service once, where the store is
    /// > configured, rather than per view or per preview.
    ///
    /// - Parameters:
    ///   - token: The Mixpanel project token.
    ///   - trackAutomaticEvents: See the Mixpanel SDK docs for the list of
    ///     automatic events. Defaults to `false`.
    ///   - flushInterval: Seconds between automatic flushes; `0` disables the
    ///     timer. Defaults to `60`.
    ///   - instanceName: A name for this Mixpanel instance, allowing the app
    ///     to run multiple Mixpanel projects. Defaults to `nil` (main instance).
    ///   - optOutTrackingByDefault: If `true`, the SDK starts opted out until
    ///     the user has opted in once; the choice then persists across
    ///     launches. Flip with ``setOptedOut(_:)``. Defaults to `false`.
    ///   - useUniqueDistinctId: If `true`, the default anonymous ID is the
    ///     device's own identifier — the IDFV on iOS, the **hardware serial
    ///     number** on macOS — instead of a random UUID. Leave it `false`
    ///     unless you need an ID that survives reinstalls. Defaults to `false`.
    ///   - deviceIdProvider: Supplies a custom device ID instead of the SDK
    ///     default. The SDK calls it synchronously on every launch, on
    ///     `reset()`, and on opt-out — some of those calls hold the SDK's
    ///     internal lock — so it must return a value cached at app launch
    ///     (e.g. a Keychain-minted UUID), never do I/O inline, and never call
    ///     back into this service or Mixpanel, which would deadlock. Return
    ///     `nil` or a blank string to fall back to the SDK default. Defaults
    ///     to `nil`.
    ///   - superProperties: Properties attached to every event. They are
    ///     re-applied after `reset()` and after opting back in. Defaults to
    ///     `nil`.
    ///   - serverURL: Override the Mixpanel API base URL (e.g. EU residency).
    ///     Must be an absolute `https` URL with a host and no embedded
    ///     credentials (`https://api-eu.mixpanel.com`). Invalid values fail an
    ///     assertion in Debug builds and fall back to an inert loopback URL in
    ///     Release builds so traffic never leaks or blocks on malformed hosts.
    ///     Defaults to `nil`.
    ///   - useGzipCompression: Compress outbound requests with gzip. Defaults
    ///     to `true`, matching `MixpanelOptions`.
    ///   - excludeProperties: Property keys stripped from outgoing events and
    ///     People `$set` / `$set_once` updates before they are stored or sent
    ///     — e.g. keys that may carry PII. Other People operators pass through
    ///     unfiltered, and keys Mixpanel requires for ingestion
    ///     (`distinct_id`, `token`, …) are never stripped. Defaults to empty.
    ///   - loggingEnabled: If `true`, turns on the SDK's logging. The SDK's
    ///     logger is shared by every Mixpanel instance in the process, so this
    ///     turns it on for all of them; `false` leaves it as it is (off unless
    ///     something else turned it on). Defaults to `false`.
    ///   - useIPAddressForGeoLocation: If `false`, Mixpanel does not use the
    ///     request's IP address to work out the user's location. Defaults to
    ///     `true`, the SDK's default.
    public init(
        token: String,
        trackAutomaticEvents: Bool = false,
        flushInterval: Double = 60,
        instanceName: String? = nil,
        optOutTrackingByDefault: Bool = false,
        useUniqueDistinctId: Bool = false,
        deviceIdProvider: (@Sendable () -> String?)? = nil,
        superProperties: [String: AnalyticsValue]? = nil,
        serverURL: String? = nil,
        useGzipCompression: Bool = true,
        excludeProperties: Set<String> = [],
        loggingEnabled: Bool = false,
        useIPAddressForGeoLocation: Bool = true
    ) {
        assert(
            Self.normalizedID(token) != nil,
            "Mixpanel project token must not be blank"
        )
        let normalizedName = Self.normalizedID(instanceName)
        let name = normalizedName ?? token
        assert(
            !Self.sanitizedDatabaseToken(name).isEmpty,
            "Mixpanel instance name must contain at least one alphanumeric character"
        )
        let validatedServerURL = Self.validatedServerURL(serverURL)
        #if !DEBUG
        if loggingEnabled {
            Self.logger.fault(
                "MixpanelAnalyticsService initialized with loggingEnabled: true in a Release build"
            )
        }
        #endif
        let superProperties = Self.nonEmptyProperties(superProperties)
        let consentPending =
            optOutTrackingByDefault && !Self.hasPersistedConsentChoice(instanceName: name)
        let initialized = Mixpanel.initialize(
            options: MixpanelOptions(
                token: token,
                flushInterval: flushInterval,
                instanceName: normalizedName,
                trackAutomaticEvents: trackAutomaticEvents,
                optOutTrackingByDefault: optOutTrackingByDefault,
                useUniqueDistinctId: useUniqueDistinctId,
                superProperties: nil,
                serverURL: validatedServerURL,
                useGzipCompression: useGzipCompression,
                deviceIdProvider: deviceIdProvider,
                excludeProperties: excludeProperties
            )
        )
        // `initialize` returns the SDK's shared "main instance" after leaving
        // its lock, so a service built concurrently with another could get
        // the other project's instance. The by-name lookup is locked.
        let instance = Mixpanel.getInstance(name: name) ?? initialized
        // The SDK has no options for these. Only values that differ from the
        // instance's current state are written, leaving existing instances and
        // the process-wide logger untouched unless requested. Registering
        // super properties afterwards keeps them off the initialization path
        // until logging is configured.
        if loggingEnabled, !instance.loggingEnabled {
            instance.loggingEnabled = true
        }
        if !useIPAddressForGeoLocation, instance.useIPAddressForGeoLocation {
            instance.useIPAddressForGeoLocation = false
        }
        if let superProperties, !consentPending, !instance.hasOptedOutTracking() {
            instance.registerSuperProperties(superProperties)
        }
        let session = Session(awaitingDefaultOptOut: consentPending)
        self.instance = instance
        self.superProperties = superProperties
        self.session = session
        self.defaultOptOut =
            consentPending
            ? Self.awaitDefaultOptOut(of: UncheckedInstance(instance), session: session)
            : nil
    }

    /// Escape hatch for apps that need to construct their own `MixpanelInstance`
    /// (for example, to use `ProxyServerConfig`). Most apps should prefer the
    /// token-based initializer above and never `import Mixpanel`.
    ///
    /// Inspects `instance.getOptions()` for `superProperties` and
    /// `optOutTrackingByDefault`, so ``reset()``, opt-in, and ``isOptedOut``
    /// mirror the token-based initializer. Super properties added directly to
    /// `instance` afterwards via `registerSuperProperties(_:)` are the app's
    /// to manage and are not re-applied after `reset()` or opt-in.
    public init(instance: MixpanelInstance) {
        let options = instance.getOptions()
        let consentPending =
            options.optOutTrackingByDefault
            && !Self.hasPersistedConsentChoice(instanceName: instance.name)
        let session = Session(awaitingDefaultOptOut: consentPending)
        self.instance = instance
        self.superProperties = options.superProperties.flatMap { $0.isEmpty ? nil : $0 }
        self.session = session
        self.defaultOptOut =
            consentPending
            ? Self.awaitDefaultOptOut(of: UncheckedInstance(instance), session: session)
            : nil
    }

    // MARK: - AnalyticsService

    /// Forwards an event to `MixpanelInstance.track(event:properties:)`. Empty
    /// `event.properties` are passed as `nil`.
    public func track(_ event: AnalyticsEvent) async {
        instance.track(event: event.name, properties: Self.nonEmptyProperties(event.properties))
    }

    /// Sets the active Mixpanel distinct ID and updates the user's profile:
    /// `properties` are set via `instance.people.set`, except those that
    /// translate to null (`.null`, NaN, infinity), which are unset.
    ///
    /// A key left out of a later call is not sent, so its saved value stays.
    /// To delete a saved property, pass it as `.null`; for example,
    /// `["plan": .null]` unsets `plan`. Each value is sent whole and replaces
    /// the saved one. A null nested inside an array or dictionary is dropped
    /// before sending, so it deletes nothing by itself, but the rest of that
    /// value replaces the saved value: identifying with
    /// `["prefs": .dict(["theme": .null])]` sends `prefs` as `{}`.
    ///
    /// Every `$set` also carries the SDK's automatic people properties (for
    /// example `$ios_device_model` and `$swift_lib_version`), except any listed
    /// in `excludeProperties`. A call whose properties are empty or all null
    /// sends no `$set`.
    ///
    /// Blank or whitespace-only `userID`s are dropped entirely: the SDK
    /// rejects blank distinct IDs, and forwarding the people update anyway
    /// would attribute it to the previous identity. Calls made while opted out
    /// are dropped too.
    public func identify(userID: String, properties: [String: AnalyticsValue]) async {
        guard let userID = Self.normalizedID(userID) else { return }
        await defaultOptOut?.value
        guard !instance.hasOptedOutTracking() else { return }
        // Mixpanel >= 6.8.0 stamps `$distinct_id` on queued People updates when
        // they are enqueued on its serial tracking queue, so changing users no
        // longer requires flushing ahead of `identify`.
        await withCheckedContinuation { continuation in
            instance.identify(distinctId: userID) { continuation.resume() }
        }
        let set = properties.toMixpanelProperties()
        if !set.isEmpty {
            instance.people.set(properties: set)
        }
        let unset = properties.keys.filter { set[$0] == nil }
        if !unset.isEmpty {
            instance.people.unset(properties: unset.sorted())
        }
    }

    /// Records `newID` as an alias of `previousID` via
    /// `MixpanelInstance.createAlias(_:distinctId:usePeople:andIdentify:)`.
    ///
    /// When `previousID` is `nil` or whitespace-only, the device's anonymous
    /// distinct ID — the one its anonymous events were sent under — is used.
    /// The alias never changes who is identified locally — identity is
    /// ``identify(userID:properties:)``'s job — so the common "identify, then
    /// alias" sign-in sequence keeps attributing events to the user. Blank or
    /// whitespace-only `newID`s are dropped, mirroring the SDK's blank-alias
    /// rejection, and calls made while opted out are ignored. The SDK sends its
    /// queue after every alias, and this waits for that.
    ///
    /// > Important: Projects on Mixpanel's Simplified ID Merge ignore aliases
    /// > entirely; `identify` alone links the anonymous and known IDs there.
    /// > Only dispatch `.alias` for projects on Original ID Merge.
    public func alias(newID: String, previousID: String?) async {
        guard let newID = Self.normalizedID(newID) else { return }
        await defaultOptOut?.value
        guard !instance.hasOptedOutTracking() else { return }
        let source = Self.normalizedID(previousID) ?? anonymousDistinctID()
        // The SDK flushes after every alias; waiting for that flush keeps it
        // from overlapping the next one, which would send rows twice.
        await withCheckedContinuation { continuation in
            instance.createAlias(newID, distinctId: source, andIdentify: false) {
                continuation.resume()
            }
        }
    }

    /// Clears the local identity, super properties, and timed events via
    /// `MixpanelInstance.reset(completion:)`, and returns once that is done.
    /// Init-time super properties are then re-applied.
    ///
    /// Everything still queued is sent first, and this waits for it. Any
    /// records the network then fails to take are kept queued unless the user
    /// opts out.
    ///
    /// The SDK's `reset()` also erases the persisted consent choice, which
    /// would put the user back on the default from the next launch. The
    /// adapter writes the choice back: a user who opted in stays opted in,
    /// one who opted out stays opted out, and one who never chose is left
    /// on the default. No `$opt_in` event is sent.
    ///
    /// While opted out this is a no-op; opting out has already cleared the
    /// SDK's identity and queue. If consent changes through this service while
    /// the queue is being sent, the latest choice is the one kept.
    public func reset() async {
        await Task {
            await defaultOptOut?.value
            guard !instance.hasOptedOutTracking() else { return }
            // The full flush must finish first: the SDK's `reset()` starts a
            // partial flush of its own, which would overlap or send records twice.
            await flush()
            let hadConsentChoice = hasConsentChoice()
            await resetSDK()
            // A consent change does not wait for the network, so an opt-out can
            // finish while the flush above is uploading; the SDK's `reset()`
            // keeps the in-memory flag, which this writes back.
            let optedOut = instance.hasOptedOutTracking()
            if hadConsentChoice || optedOut {
                persistConsentChoice()
            }
            guard !optedOut else { return }
            registerSuperProperties()
        }.value
    }

    /// Sends every queued event and People update via
    /// `MixpanelInstance.flush(performFullFlush:completion:)`, and returns once
    /// the SDK reports completion — not just the first 50-record batch the
    /// SDK's default flush sends.
    ///
    /// The SDK sends one request per 50 records, each bounded at 120 s, and
    /// stops a queue at the first failure — so a hung server can hold this
    /// for minutes; prefer the plugin's `flush(timeout:)` on shutdown paths. The
    /// completion is delivered on the main queue, so never block the main
    /// thread waiting for it.
    public func flush() async {
        await withCheckedContinuation { continuation in
            instance.flush(performFullFlush: true) { continuation.resume() }
        }
    }

    // MARK: - Consent

    /// Applies a consent change: `true` calls ``optOutTracking()``, `false`
    /// calls ``optInTracking(distinctID:properties:)``.
    ///
    /// Shaped for the `AnalyticsPlugin`'s `onConsentChange` hook, so the SDK's
    /// own switch follows the plugin's gate:
    ///
    /// ```swift
    /// AnalyticsPlugin(
    ///     state: \.analytics,
    ///     extractAction: { if case .analytics(let a) = $0 { a } else { nil } },
    ///     service: mixpanel,
    ///     onConsentChange: { await mixpanel.setOptedOut($0) }
    /// )
    /// ```
    public func setOptedOut(_ optedOut: Bool) async {
        if optedOut {
            await optOutTracking()
        } else {
            await optInTracking()
        }
    }

    /// Opts the user out of all tracking, and returns once the SDK has
    /// applied it: from then on `track`, `identify`, and `alias` are dropped
    /// until ``optInTracking(distinctID:properties:)``. Does nothing if the
    /// user is already opted out. The choice persists across launches.
    ///
    /// Queued events, People updates, and group updates are purged from
    /// Mixpanel's SQLite store, not sent, and the local identity is reset. This
    /// does not wait for the network.
    ///
    /// An upload already in progress is not cancelled. The SDK checks consent
    /// before each batch (up to 50 records), so only the batch already in
    /// flight still finishes uploading; all remaining queued batches and People
    /// updates are stopped and deleted.
    ///
    /// > Important: This does not delete the user's Mixpanel profile or data.
    /// > The SDK's own opt-out queues a profile deletion but never sends it —
    /// > the leftover request would later delete the *next* identified user's
    /// > profile instead — so the adapter discards it with the rest of the
    /// > queue. To erase a user's data, use Mixpanel's GDPR deletion API from
    /// > your server.
    public func optOutTracking() async {
        await Task {
            await defaultOptOut?.value
            guard !instance.hasOptedOutTracking() else { return }
            session.noteConsentChoice()
            instance.optOutTracking()
            // Once the flag is set, the SDK has queued its `$delete` and starts no
            // more uploads, so its `reset()` below cannot send a batch first. A
            // `flush` completion would not do as the wait: it also waits for any
            // upload already in flight.
            await poll(until: { instance.hasOptedOutTracking() }, "an opt-out")
            // `reset()` deletes the persisted opt-out, timed events, and
            // unidentified People rows; the second `optOutTracking()` writes the
            // persisted flag back, and `purgePersistedQueues` deletes all remaining
            // events, identified People rows (including `$delete`), and group rows
            // that Mixpanel >= 6.8.0's `reset()` keeps in SQLite.
            await withCheckedContinuation { continuation in
                instance.reset { continuation.resume() }
                instance.optOutTracking()
            }
            await awaitPersistedOptOut()
            Self.purgePersistedQueues(instanceName: instance.name)
            persistConsentChoice()
        }.value
    }

    /// Opts the user back into tracking and returns once the SDK has applied
    /// it, so an `identify` issued straight afterwards is honored.
    ///
    /// The SDK records a `$opt_in` event, carrying `properties` if any (they
    /// are event properties, not profile properties); if `distinctID` is
    /// non-blank the user is identified first. The SDK queues that event a
    /// moment after the opt-in takes effect, so a `flush()` issued straight
    /// away may leave it for the next one. Init-time super properties are
    /// re-applied. When the user is already opted in, no `$opt_in` event is
    /// sent and only the `distinctID` identify happens.
    ///
    /// Anything the SDK kept queued in SQLite while opted out is purged first;
    /// it could only be a stale profile deletion or unattributed leftovers.
    public func optInTracking(
        distinctID: String? = nil,
        properties: [String: AnalyticsValue]? = nil
    ) async {
        await Task {
            await defaultOptOut?.value
            let distinctID = Self.normalizedID(distinctID)
            guard instance.hasOptedOutTracking() else {
                if let distinctID {
                    await identify(userID: distinctID, properties: [:])
                }
                return
            }
            // Drop whatever the SDK kept while opted out. An opt-out made through
            // this adapter leaves nothing, but one the SDK made itself (a default
            // opt-out on an identified install, or a direct SDK call) leaves an
            // unattributed `$delete` or prior queued events that opt-in would
            // otherwise ship or apply to the next user.
            session.noteConsentChoice()
            await resetSDK()
            Self.purgePersistedQueues(instanceName: instance.name)
            instance.optInTracking(
                distinctId: distinctID,
                properties: Self.nonEmptyProperties(properties)
            )
            await poll(until: { !instance.hasOptedOutTracking() }, "an opt-in")
            registerSuperProperties()
        }.value
    }

    /// Whether the user is opted out of tracking. It answers at once, so it
    /// can seed the plugin's `AnalyticsState(isOptedOut:)` when the store is
    /// built.
    ///
    /// At launch it reports the stored choice if there is one, and otherwise
    /// the default. With `optOutTrackingByDefault` and no stored choice it is
    /// `true` as soon as the initializer returns, even though the SDK applies
    /// that default on its own queue a moment later.
    ///
    /// A change made through ``setOptedOut(_:)``, ``optOutTracking()``, or
    /// ``optInTracking(distinctID:properties:)`` shows here by the time that
    /// call returns, unless another change has landed after it. Read while
    /// a change is still in progress, it gives the old value or the new one.
    /// ``reset()`` does not change it.
    public var isOptedOut: Bool {
        session.isAwaitingDefaultOptOut || instance.hasOptedOutTracking()
    }

    // MARK: - Helpers

    private static let inertFallbackServerURL = "https://127.0.0.1:1"

    private static func normalizedID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
    }

    private static func validatedServerURL(_ serverURL: String?) -> String? {
        guard let serverURL else { return nil }
        guard isValidServerURL(serverURL) else {
            assertionFailure(
                "serverURL must be an absolute https URL without credentials such as https://api-eu.mixpanel.com"
            )
            logger.fault(
                "Rejected invalid Mixpanel serverURL; substituting offline loopback fallback"
            )
            return inertFallbackServerURL
        }
        return serverURL
    }

    static func isValidServerURL(_ serverURL: String) -> Bool {
        guard
            let components = URLComponents(string: serverURL),
            components.scheme?.lowercased() == "https",
            let host = components.host,
            !host.isEmpty,
            components.user == nil,
            components.password == nil
        else {
            return false
        }
        return true
    }

    private static func nonEmptyProperties(
        _ properties: [String: AnalyticsValue]?
    ) -> Properties? {
        guard let properties, !properties.isEmpty else { return nil }
        let converted = properties.toMixpanelProperties()
        return converted.isEmpty ? nil : converted
    }

    /// Resets the SDK's identity and clears unidentified People rows. While
    /// opted in, the SDK's `reset()` starts a flush before returning.
    private func resetSDK() async {
        await withCheckedContinuation { continuation in
            instance.reset { continuation.resume() }
        }
    }

    private func registerSuperProperties() {
        guard let superProperties else { return }
        instance.registerSuperProperties(superProperties)
    }

    /// Suspends until `condition` holds — used to wait for a consent change
    /// queued on the SDK.
    ///
    /// The SDK applies consent on its serial tracking queue but checks it on
    /// the caller's thread in `identify`, `flush`, and People calls, and
    /// offers no completion. The only calls that wait on that queue either
    /// have side effects or also wait for the network, so the adapter watches
    /// the result instead. It normally shows within a millisecond; the bound
    /// only stops a stalled queue from holding consent forever, and hitting
    /// it is logged as a fault.
    private func poll(until condition: () -> Bool, _ change: String) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        var interval = Duration.milliseconds(1)
        while !condition() {
            guard clock.now < deadline else {
                Self.logger.fault("Mixpanel did not apply \(change, privacy: .public) within 30 s")
                return
            }
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            interval = min(interval * 2, .milliseconds(50))
        }
    }

    /// Suspends until the SDK has persisted an opt-out queued just before —
    /// needed after a `reset()`, which deletes the stored flag.
    private func awaitPersistedOptOut() async {
        await poll(
            until: { Self.hasPersistedConsentChoice(instanceName: instance.name) },
            "a persisted opt-out"
        )
    }

    /// With `optOutTrackingByDefault` and no consent choice persisted yet,
    /// the SDK queues its opt-out during `Mixpanel.initialize`, and reads as
    /// opted in until the queue gets to it. When a choice is persisted there
    /// is nothing to wait for, so this is only built on a first launch.
    ///
    /// A `flush` issued now queues behind the opt-out (or, if it has already
    /// run, completes at once) and sends nothing: its network step checks the
    /// flag again and finds it set.
    private static func awaitDefaultOptOut(
        of instance: UncheckedInstance,
        session: Session
    ) -> Task<Void, Never> {
        Task {
            await withCheckedContinuation { continuation in
                instance.value.flush { continuation.resume() }
            }
            session.defaultOptOutApplied()
        }
    }

    /// The device's anonymous distinct ID, as its anonymous events carry it.
    ///
    /// Reads a consistent `(userId, deviceId)` snapshot under the SDK's lock.
    private func anonymousDistinctID() -> String {
        let identity = instance.identity
        guard identity.userId != nil, let anonymousID = identity.deviceId else {
            return instance.distinctId
        }
        // The SDK stores a fresh device ID bare but, for an identity carried
        // over from before `anonymousId` existed, the prefixed distinct ID.
        return anonymousID.hasPrefix(Self.devicePrefix) ? anonymousID : Self.devicePrefix + anonymousID
    }

    private static func sanitizedDatabaseToken(_ instanceName: String) -> String {
        String(instanceName.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func databaseURL(for instanceName: String) -> URL? {
        let sanitizedToken = sanitizedDatabaseToken(instanceName)
        guard !sanitizedToken.isEmpty else { return nil }
        #if os(iOS)
        let directory = FileManager.SearchPathDirectory.libraryDirectory
        #else
        let directory = FileManager.SearchPathDirectory.cachesDirectory
        #endif
        return FileManager.default
            .urls(for: directory, in: .userDomainMask)
            .last?
            .appendingPathComponent("\(sanitizedToken)_MPDB.sqlite")
    }

    /// Clears persisted event, people, and group rows in Mixpanel's SQLite store.
    ///
    /// Starting in `mixpanel-swift` 6.8.0, `MixpanelInstance.reset()` retains
    /// queued events and identified People/group rows across resets. Purging
    /// those tables here ensures opted-out queues cannot ship if the user later
    /// opts back in.
    private static func purgePersistedQueues(instanceName: String) {
        let sanitizedToken = sanitizedDatabaseToken(instanceName)
        guard !sanitizedToken.isEmpty, let dbURL = databaseURL(for: instanceName) else { return }
        let dbPath = dbURL.path
        guard FileManager.default.fileExists(atPath: dbPath) else { return }

        #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
        let openFlags =
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #else
        let openFlags = SQLITE_OPEN_READWRITE
        #endif

        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(dbPath, &database, openFlags, nil)
        guard openStatus == SQLITE_OK, let database else {
            if let database {
                sqlite3_close(database)
            }
            logger.fault("Could not open Mixpanel queue database for purge (status \(openStatus))")
            return
        }
        defer { sqlite3_close(database) }

        sqlite3_busy_timeout(database, 5_000)

        for table in ["events", "people", "groups"] {
            let sql = "DELETE FROM mixpanel_\(sanitizedToken)_\(table);"
            var statement: OpaquePointer?
            let prepareStatus = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
            guard prepareStatus == SQLITE_OK, let statement else {
                let errorCode = sqlite3_errcode(database)
                if prepareStatus == SQLITE_ERROR,
                    let message = sqlite3_errmsg(database),
                    String(cString: message).contains("no such table")
                {
                    continue
                }
                logger.fault(
                    "Failed preparing Mixpanel purge for \(table, privacy: .public) (status \(prepareStatus), err \(errorCode))"
                )
                continue
            }
            defer { sqlite3_finalize(statement) }
            let stepStatus = sqlite3_step(statement)
            if stepStatus != SQLITE_DONE {
                logger.fault(
                    "Failed purging Mixpanel \(table, privacy: .public) queue (status \(stepStatus))"
                )
            }
        }
    }

    private static let devicePrefix = "$device:"
    private static let logger = Logger(subsystem: "SwiduxMixpanelAnalytics", category: "consent")

    /// Whether the SDK has persisted an opt-in or opt-out for `instanceName`
    /// — its `UserDefaults` suite `Mixpanel`, key
    /// `mixpanel-<name>-OptOutStatus`. Capture tests pin this.
    static func hasPersistedConsentChoice(instanceName: String) -> Bool {
        consentDefaults?.object(forKey: consentKey(instanceName)) != nil
    }

    /// Whether the user has opted in or out. The SDK tracks this in an
    /// internal flag that is never cleared once set; this mirrors it.
    ///
    /// The persisted flag alone is not enough. A consent change deletes it
    /// with the SDK's `reset()` and writes it again a moment later, so a read
    /// in between would miss a choice that is being made.
    private func hasConsentChoice() -> Bool {
        if Self.hasPersistedConsentChoice(instanceName: instance.name) {
            session.noteConsentChoice()
        }
        return session.hasConsentChoice
    }

    private static var consentDefaults: UserDefaults? { UserDefaults(suiteName: "Mixpanel") }

    private static func consentKey(_ instanceName: String) -> String {
        "mixpanel-\(instanceName)-OptOutStatus"
    }

    /// Writes the SDK's in-memory consent to its persisted flag, as the SDK's
    /// own opt-in and opt-out do — needed after a `reset()`, which deletes
    /// the flag.
    ///
    /// It writes the key directly: re-applying the choice through the SDK
    /// would record another `$opt_in` and queue behind any consent change
    /// still pending. A change can still land while this writes: the
    /// SDK sets its in-memory flag and then persists it, so re-reading the
    /// flag afterwards either finds the value just written or a newer one,
    /// which is written in turn.
    private func persistConsentChoice() {
        var optedOut = instance.hasOptedOutTracking()
        while true {
            Self.consentDefaults?.set(optedOut, forKey: Self.consentKey(instance.name))
            let current = instance.hasOptedOutTracking()
            guard current != optedOut else { return }
            optedOut = current
        }
    }
}

extension MixpanelAnalyticsService {
    /// Adapter-side state shared by every copy of the service.
    final class Session: Sendable {
        private let consentChoice = Mutex(false)
        private let awaitingDefaultOptOut: Mutex<Bool>

        init(awaitingDefaultOptOut: Bool) {
            self.awaitingDefaultOptOut = Mutex(awaitingDefaultOptOut)
        }

        /// Records that the user has opted in or out; it is never cleared.
        func noteConsentChoice() {
            consentChoice.withLock { $0 = true }
        }

        var hasConsentChoice: Bool {
            consentChoice.withLock { $0 }
        }

        /// `true` from launch until the SDK has applied
        /// `optOutTrackingByDefault`; until then the SDK's own flag still
        /// reads as opted in.
        var isAwaitingDefaultOptOut: Bool {
            awaitingDefaultOptOut.withLock { $0 }
        }

        func defaultOptOutApplied() {
            awaitingDefaultOptOut.withLock { $0 = false }
        }
    }

    /// Carries the SDK instance into the `Task` created during `init`, before
    /// `self` exists to capture — the same guarantee the struct's own
    /// `@unchecked Sendable` rests on.
    private struct UncheckedInstance: @unchecked Sendable {
        let value: MixpanelInstance

        init(_ value: MixpanelInstance) {
            self.value = value
        }
    }
}
