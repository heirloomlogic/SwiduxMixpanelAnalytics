//
//  MixpanelCapturePipelineTests.swift
//  SwiduxMixpanelAnalyticsTests
//

import Foundation
import Mixpanel
import SwiduxAnalytics
import Synchronization
import Testing

@testable import SwiduxMixpanelAnalytics

/// End-to-end privacy verification for the Mixpanel adapter.
///
/// The sibling `MixpanelAnalyticsServiceTests` treats `excludeProperties`
/// filtering and opt-out as "unobservable" — but they *are* observable. The
/// Mixpanel SDK sends flushes through `URLSession.shared`, which honors
/// `URLProtocol.registerClass`, so an in-process `URLProtocol` can intercept
/// every outbound request and inspect the exact bytes on the wire without a
/// socket, a port, or any teardown.
///
/// Determinism levers (all mandatory, applied in ``makeService``):
/// - `token: UUID().uuidString` per test — the global recorder is shared, but
///   assertions filter captured requests by this test's token to isolate results.
/// - `instanceName: "capture-\(UUID())"` — the SDK persists per-instance event
///   queues on disk; a UUID name guarantees a fresh queue and identity each run
///   (the same trick `deviceIdProviderSeedsDistinctID` relies on).
/// - `serverURL: "https://127.0.0.1:1"` — loopback address with reserved port 1
///   avoids DNS queries (and `SCNetworkReachabilityCreateWithName` stalling
///   Mixpanel's tracking queue on headless iOS simulators), and if interception
///   ever silently broke, requests would fail immediately with `ECONNREFUSED`
///   rather than leak to Mixpanel. Positive-control assertions ensure
///   captured bytes really pass through the `URLProtocol`.
/// - `useGzipCompression: false` — the SDK only gzips `/track/` when this is
///   `true`, so captured bodies are directly JSON-decodable.
/// - `flushInterval: 3600` — nothing sends until an explicit `flush()`; the
///   stub responds synchronously, so no sleeps or polling are needed. The one
///   exception is a request held on purpose with `holdNextRequest(token:)`.
/// Serialize capture tests to limit concurrent requests through the shared URL session.
@Suite("MixpanelCapturePipeline", .serialized, .timeLimit(.minutes(1)))
struct MixpanelCapturePipelineTests {
    /// A single outbound request captured off the wire.
    struct CapturedRequest: Sendable {
        let path: String  // "/track/" or "/engage/"
        let body: Data  // plain JSON — the suite always disables gzip
    }

    /// In-process interceptor for Mixpanel's flush traffic. Registered exactly
    /// once (`registerOnce`) and records every request whose host and port
    /// match ``serverURL``.
    final class MixpanelCaptureURLProtocol: URLProtocol {
        static let host = "127.0.0.1"
        static let port = 1
        static let serverURL = "https://\(host):\(port)"
        private static let captured = Mutex<[CapturedRequest]>([])
        /// Set by ``holdNextRequest(token:)``: the token to wait for and the
        /// semaphore that releases the held request.
        private static let hold = Mutex<(token: Data, release: DispatchSemaphore)?>(nil)

        /// Idempotent registration — reading this static once from `makeService`
        /// installs the protocol a single time for the whole test process.
        static let registerOnce: Void = {
            URLProtocol.registerClass(MixpanelCaptureURLProtocol.self)
        }()

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == host && request.url?.port == port
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            // A `URLProtocol` sees the body only as `httpBodyStream`; by the
            // time a request reaches here `httpBody` is already nil.
            let body = Self.drain(request.httpBodyStream)
            Self.captured.withLock {
                $0.append(CapturedRequest(path: request.url?.path ?? "", body: body))
            }
            let release = Self.hold.withLock { hold -> DispatchSemaphore? in
                guard let pending = hold, body.range(of: pending.token) != nil else { return nil }
                hold = nil
                return pending.release
            }
            // Blocks this loader thread, and with it the SDK's network queue,
            // which waits for each response before sending the next batch.
            _ = release?.wait(timeout: .now() + 10)
            // `canInit` already matched on the request's host, so both unwraps
            // below are structurally unreachable. Fail the request rather than
            // force-unwrap: a broken assumption then surfaces as a failed
            // assertion instead of a crashed test process.
            guard let url = request.url,
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/plain"]
                )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // The SDK's flush parser reads the body as an integer status and
            // treats "1" as accepted. We must always respond, or the SDK waits
            // out its internal ~120 s per-request bound before `flush()` returns.
            client?.urlProtocol(self, didLoad: Data("1".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        /// Reads an `InputStream` to end. `URLSession` hands the request body to
        /// a `URLProtocol` as a stream, never as `httpBody`.
        private static func drain(_ stream: InputStream?) -> Data {
            guard let stream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            let size = 4096
            var buffer = [UInt8](repeating: 0, count: size)
            while true {
                let read = stream.read(&buffer, maxLength: size)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }

        /// Holds the next request whose body contains `token` unanswered until
        /// the returned semaphore is signalled (or 10 s pass), so a test can act
        /// while an upload is in flight.
        static func holdNextRequest(token: String) -> DispatchSemaphore {
            let release = DispatchSemaphore(value: 0)
            hold.withLock { $0 = (Data(token.utf8), release) }
            return release
        }

        /// Number of captured requests, on any path, whose body contains `token`.
        static func requestCount(token: String) -> Int {
            let needle = Data(token.utf8)
            return captured.withLock { $0.filter { $0.body.range(of: needle) != nil }.count }
        }

        /// All top-level JSON objects captured on `/track/` requests belonging
        /// to `token` — Mixpanel batches events as a plain JSON array per POST
        /// when gzip is off. Each event's `token` lives under its `properties`.
        static func trackEvents(token: String) -> [[String: Any]] {
            objects(onPath: "/track/").filter { event in
                let properties = event["properties"] as? [String: Any]
                return properties?["token"] as? String == token
            }
        }

        /// All `/engage/` (People) payloads whose `$token` matches `token`.
        static func engagePayloads(token: String) -> [[String: Any]] {
            objects(onPath: "/engage/").filter { $0["$token"] as? String == token }
        }

        /// Decodes every captured request on `path` into its top-level JSON
        /// objects. Bodies are JSON arrays of objects; anything else is skipped.
        ///
        /// `path` is passed as the SDK's `FlushType` raw value (e.g. `/track/`),
        /// but `URL.path` normalizes away the trailing slash, so both sides are
        /// compared with trailing slashes trimmed.
        private static func objects(onPath path: String) -> [[String: Any]] {
            func normalized(_ value: String) -> String {
                value.hasSuffix("/") ? String(value.dropLast()) : value
            }
            let target = normalized(path)
            return captured.withLock { $0 }
                .filter { normalized($0.path) == target }
                .flatMap { request -> [[String: Any]] in
                    guard
                        let json = try? JSONSerialization.jsonObject(with: request.body),
                        let array = json as? [[String: Any]]
                    else { return [] }
                    return array
                }
        }
    }

    /// Builds a capture-wired service. Reading `registerOnce` installs the
    /// interceptor before the SDK is constructed; every determinism lever from
    /// the suite doc comment is applied here.
    private static func makeService(
        token: String,
        instanceName: String = "capture-\(UUID().uuidString)",
        excludeProperties: Set<String> = [],
        optOutTrackingByDefault: Bool = false,
        deviceIdProvider: (@Sendable () -> String?)? = nil,
        superProperties: [String: AnalyticsValue]? = nil
    ) -> MixpanelAnalyticsService {
        _ = MixpanelCaptureURLProtocol.registerOnce
        return MixpanelAnalyticsService(
            token: token,
            trackAutomaticEvents: false,
            flushInterval: 3600,
            instanceName: instanceName,
            optOutTrackingByDefault: optOutTrackingByDefault,
            deviceIdProvider: deviceIdProvider,
            superProperties: superProperties,
            serverURL: MixpanelCaptureURLProtocol.serverURL,
            useGzipCompression: false,
            excludeProperties: excludeProperties
        )
    }

    /// Properties of every captured `/track/` event named `name`.
    private static func properties(ofEvent name: String, token: String) -> [[String: Any]] {
        MixpanelCaptureURLProtocol.trackEvents(token: token)
            .filter { $0["event"] as? String == name }
            .compactMap { $0["properties"] as? [String: Any] }
    }

    /// Names of every captured `/track/` event, in capture order.
    private static func eventNames(token: String) -> [String] {
        MixpanelCaptureURLProtocol.trackEvents(token: token).compactMap { $0["event"] as? String }
    }

    /// Excluded keys must never appear in `/track/` bodies. The surviving
    /// `amount` property doubles as a smoke test that capture and decoding work
    /// — if interception were broken this presence check would fail.
    @Test func excludedPropertiesNeverReachTheWire() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(
            token: token,
            excludeProperties: ["email", "full_name"]
        )
        await service.track(
            AnalyticsEvent(
                "purchase",
                [
                    "email": .string("a@b.c"),
                    "full_name": .string("Ada Lovelace"),
                    "amount": .int(9),
                ]
            ))
        await service.flush()

        let purchases = MixpanelCaptureURLProtocol.trackEvents(token: token)
            .filter { $0["event"] as? String == "purchase" }
        let event = try #require(purchases.first)
        #expect(purchases.count == 1)
        let properties = try #require(event["properties"] as? [String: Any])
        #expect(properties["amount"] != nil)
        #expect(properties["email"] == nil)
        #expect(properties["full_name"] == nil)
    }

    /// Excluded keys must also be stripped from People `$set` updates that ride
    /// out on `/engage/`, including the properties the SDK adds itself.
    @Test func excludedPropertiesStrippedFromPeopleSet() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token, excludeProperties: ["email", "$ios_device_model"])
        await service.identify(
            userID: "u-\(UUID().uuidString)",
            properties: [
                "email": .string("a@b.c"),
                "tier": .string("pro"),
            ])
        await service.flush()

        let payloads = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        let setPayload = try #require(
            payloads.first { $0["$set"] != nil }
        )
        let set = try #require(setPayload["$set"] as? [String: Any])
        #expect(set["tier"] != nil)
        #expect(set["email"] == nil)
        #expect(set["$ios_device_model"] == nil)
        #expect(set["$swift_lib_version"] != nil)
    }

    /// Opt-out drops events before they reach the wire; the subsequent opt-in
    /// phase is the positive control proving phase one was real filtering, not
    /// broken capture.
    @Test func optOutDropsEventsEndToEnd() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token, optOutTrackingByDefault: true)

        await service.track(AnalyticsEvent("dropped"))
        await service.flush()
        #expect(MixpanelCaptureURLProtocol.trackEvents(token: token).isEmpty)

        // No wait here: `optInTracking()` returns only once the SDK's flag has
        // actually flipped, so the `flush()` below is not silently skipped.
        await service.optInTracking()
        await service.track(AnalyticsEvent("delivered"))
        await service.flush()

        let names = MixpanelCaptureURLProtocol.trackEvents(token: token)
            .compactMap { $0["event"] as? String }
        // Not `count == 1`: opt-in itself emits an `$opt_in` event.
        #expect(names.contains("delivered"))
        #expect(!names.contains("dropped"))
    }

    // MARK: - Queue draining

    /// `flush()` is the plugin's shutdown drain, so it must send the whole
    /// queue — not one 50-record batch (the SDK's default partial flush).
    @Test func flushDrainsTheWholeQueue() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        for index in 0..<120 {
            await service.track(AnalyticsEvent("bulk", ["index": .int(index)]))
        }
        await service.flush()

        #expect(Self.properties(ofEvent: "bulk", token: token).count == 120)
    }

    /// The SDK's `reset()` flushes one partial batch and then deletes every
    /// queued row. Events recorded before a logout must still be delivered.
    @Test func resetDoesNotDiscardQueuedEvents() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        for index in 0..<120 {
            await service.track(AnalyticsEvent("before-logout", ["index": .int(index)]))
        }
        await service.reset()
        await service.flush()

        #expect(Self.properties(ofEvent: "before-logout", token: token).count == 120)
    }

    // MARK: - Consent

    /// The SDK applies opt-in on its own queue while `identify` checks the
    /// flag on the caller's thread, so an identify issued straight after an
    /// opt-in used to be dropped silently.
    @Test func identifyStraightAfterOptInIsHonored() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token, optOutTrackingByDefault: true)
        let userID = "u-\(UUID().uuidString)"

        await service.optInTracking()
        await service.identify(userID: userID, properties: [:])
        await service.track(AnalyticsEvent("after-consent"))
        await service.flush()

        let event = try #require(Self.properties(ofEvent: "after-consent", token: token).first)
        #expect(event["distinct_id"] as? String == userID)
    }

    /// The mirror image: an identify straight after an opt-out must not
    /// re-identify the device or queue a profile update that ships later.
    @Test func identifyStraightAfterOptOutIsDropped() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let userID = "carol-\(UUID().uuidString)"

        await service.optOutTracking()
        await service.identify(userID: userID, properties: ["email": .string("c@d.e")])
        await service.optInTracking()
        await service.track(AnalyticsEvent("after-consent"))
        await service.flush()

        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(!engage.contains { $0["$distinct_id"] as? String == userID })
        let events = Self.properties(ofEvent: "after-consent", token: token)
        #expect(!events.isEmpty)
        #expect(!events.contains { $0["distinct_id"] as? String == userID })
    }

    // MARK: - Consent query

    /// On a first launch with `optOutTrackingByDefault`, the SDK applies the
    /// opt-out on its queue after `init` returns and reads as opted in until
    /// then. `isOptedOut` must already say `true`. The test holds the SDK's
    /// opt-out partway, inside its call to `deviceIdProvider`, where it also
    /// holds the SDK's lock: a read of the SDK's flag would wait for the
    /// release and fail the check below.
    @Test func isOptedOutCoversTheDefaultStillQueued() async throws {
        let hold = QueuedOptOutHold()
        let service = hold.makeService()
        try await hold.waitUntilHeld()

        #expect(service.isOptedOut)
        #expect(hold.release(), "isOptedOut waited for the SDK")
        await service.flush()
        #expect(service.isOptedOut)
    }

    /// With no stored choice, a first launch reports the default.
    @Test(arguments: [false, true])
    func isOptedOutOnFirstLaunchIsTheDefault(optOutTrackingByDefault: Bool) async throws {
        let name = "capture-\(UUID().uuidString)"
        let service = Self.makeService(
            token: UUID().uuidString,
            instanceName: name,
            optOutTrackingByDefault: optOutTrackingByDefault
        )
        #expect(service.isOptedOut == optOutTrackingByDefault)

        await service.flush()
        #expect(service.isOptedOut == optOutTrackingByDefault)
        #expect(try #require(Mixpanel.getInstance(name: name)).hasOptedOutTracking() == optOutTrackingByDefault)
    }

    /// A stored choice wins over `optOutTrackingByDefault` at launch, either
    /// way round.
    @Test(arguments: [false, true], [false, true])
    func isOptedOutAtLaunchIsTheStoredChoice(optOutTrackingByDefault: Bool, optedOut: Bool) async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(
            token: token,
            instanceName: name,
            optOutTrackingByDefault: optOutTrackingByDefault
        )
        // Both calls, so the last one is a change and is stored.
        await firstLaunch.setOptedOut(!optedOut)
        await firstLaunch.setOptedOut(optedOut)
        #expect(MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name))

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(
            token: token,
            instanceName: name,
            optOutTrackingByDefault: optOutTrackingByDefault
        )
        #expect(secondLaunch.isOptedOut == optedOut)

        await secondLaunch.flush()
        #expect(secondLaunch.isOptedOut == optedOut)
        #expect(try #require(Mixpanel.getInstance(name: name)).hasOptedOutTracking() == optedOut)
    }

    /// A consent change shows by the time its call returns, and a sign-out
    /// leaves the value as it was.
    @Test func isOptedOutFollowsConsentChangesThroughReset() async {
        let service = Self.makeService(token: UUID().uuidString)
        #expect(!service.isOptedOut)
        await service.reset()
        #expect(!service.isOptedOut)

        await service.setOptedOut(true)
        #expect(service.isOptedOut)
        await service.reset()
        #expect(service.isOptedOut)

        await service.setOptedOut(false)
        #expect(!service.isOptedOut)
        await service.reset()
        #expect(!service.isOptedOut)
    }

    /// Builds a first-launch service with `optOutTrackingByDefault`, and stops
    /// the first `deviceIdProvider` call made after or off the building call
    /// — the SDK's queued opt-out — until ``release()``, or for 5 seconds.
    private final class QueuedOptOutHold: Sendable {
        private let state = Mutex(
            (builder: pthread_t?.none, building: false, held: false, timedOut: false)
        )
        private let gate = DispatchSemaphore(value: 0)
        private let id = UUID().uuidString

        /// Synchronous, so the synchronous initializer calls run while
        /// `building` is `true` on the recorded thread.
        func makeService() -> MixpanelAnalyticsService {
            state.withLock {
                $0.builder = pthread_self()
                $0.building = true
            }
            defer {
                state.withLock {
                    $0.building = false
                    $0.builder = nil
                }
            }
            return MixpanelCapturePipelineTests.makeService(
                token: UUID().uuidString,
                optOutTrackingByDefault: true,
                deviceIdProvider: { self.deviceID() }
            )
        }

        private func deviceID() -> String {
            let hold = state.withLock { state in
                let inBuilderInit =
                    state.building
                    && (state.builder.map { pthread_equal($0, pthread_self()) != 0 } ?? false)
                guard !inBuilderInit, !state.held else { return false }
                state.held = true
                return true
            }
            if hold, gate.wait(timeout: .now() + 5) == .timedOut {
                state.withLock { $0.timedOut = true }
            }
            return id
        }

        func waitUntilHeld() async throws {
            try await MixpanelCapturePipelineTests.waitUntil("the SDK never ran its default opt-out") {
                state.withLock { $0.held }
            }
        }

        /// Ends the hold; `false` if it had already timed out.
        func release() -> Bool {
            let stillHeld = state.withLock { !$0.timedOut }
            gate.signal()
            return stillHeld
        }
    }

    /// The SDK's opt-out queues a `$delete` for the current user, but stores it
    /// unattributed; the next identify adopted it and deleted *that* user's
    /// profile. No `$delete` may ever reach the wire for someone else.
    @Test func optOutNeverDeletesTheNextUsersProfile() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.identify(userID: "alice-\(UUID().uuidString)", properties: [:])
        await service.flush()

        await service.optOutTracking()
        await service.optInTracking(distinctID: "bob-\(UUID().uuidString)")
        await service.track(AnalyticsEvent("after-consent"))
        await service.flush()

        // Positive control: the flush really ran after opting back in.
        #expect(!Self.properties(ofEvent: "after-consent", token: token).isEmpty)
        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(!engage.contains { $0["$delete"] != nil })
    }

    /// An opt-out the SDK performed itself — `optOutTrackingByDefault` on an
    /// install that was already identified, or an app calling the SDK
    /// directly — still leaves an unattributed `$delete` in the queue. Opting
    /// back in must not let the next user adopt it.
    @Test func sdkLevelOptOutNeverDeletesTheNextUsersProfile() async {
        _ = MixpanelCaptureURLProtocol.registerOnce
        let token = UUID().uuidString
        let instance = Mixpanel.initialize(
            options: MixpanelOptions(
                token: token,
                flushInterval: 3600,
                instanceName: "capture-\(UUID().uuidString)",
                trackAutomaticEvents: false,
                serverURL: MixpanelCaptureURLProtocol.serverURL,
                useGzipCompression: false
            ))
        let service = MixpanelAnalyticsService(instance: instance)
        await service.identify(userID: "alice-\(UUID().uuidString)", properties: [:])
        await service.flush()
        instance.optOutTracking()
        while !instance.hasOptedOutTracking() {
            await Task.yield()
        }

        await service.optInTracking(distinctID: "bob-\(UUID().uuidString)")
        await service.track(AnalyticsEvent("after-consent"))
        await service.flush()

        #expect(!Self.properties(ofEvent: "after-consent", token: token).isEmpty)
        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(!engage.contains { $0["$delete"] != nil })
    }

    /// The launch barrier relies on the SDK's persisted opt-out key: present
    /// once a choice is made, absent before.
    @Test func consentChoiceDetectionTracksTheSDKsStorage() async {
        let name = "capture-\(UUID().uuidString)"
        #expect(!MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name))
        let service = Self.makeService(token: UUID().uuidString, instanceName: name)
        await service.optOutTracking()
        #expect(MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name))
    }

    /// Consent hooks fire on every `.setOptedOut` dispatch, so opting in a user
    /// who is already opted in must not emit another `$opt_in` event.
    @Test func optInIsIdempotent() async {
        let token = UUID().uuidString
        let optedIn = Self.makeService(token: token)
        await optedIn.optInTracking()
        await optedIn.optInTracking()
        await optedIn.track(AnalyticsEvent("marker"))
        await optedIn.flush()
        #expect(Self.eventNames(token: token) == ["marker"])

        let secondToken = UUID().uuidString
        let optedOut = Self.makeService(token: secondToken, optOutTrackingByDefault: true)
        await optedOut.optInTracking()
        await optedOut.optInTracking()
        // The SDK queues `$opt_in` just after flipping the flag the adapter
        // waits on; the first flush's completion proves it is queued.
        await optedOut.flush()
        await optedOut.flush()
        #expect(Self.eventNames(token: secondToken).filter { $0 == "$opt_in" }.count == 1)
    }

    /// The SDK's `reset()` erases the persisted opt-out flag, and the Swidux
    /// plugin calls `reset()` on every opt-out — so a withdrawn user was
    /// tracked again after the next cold launch.
    @Test func optOutSurvivesResetAndRelaunch() async {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name)
        await firstLaunch.optOutTracking()
        await firstLaunch.reset()
        await firstLaunch.flush()

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name)
        #expect(secondLaunch.isOptedOut)
    }

    /// The same erasure hit an opt-in: with `optOutTrackingByDefault`, a user
    /// who opted in and then signed out was opted out again on the next
    /// launch. Restoring it must not record a second `$opt_in`.
    @Test func optInSurvivesResetAndRelaunch() async {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        await firstLaunch.optInTracking()
        await firstLaunch.flush()
        await firstLaunch.reset()
        #expect(!firstLaunch.isOptedOut)

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        #expect(!secondLaunch.isOptedOut)
        await secondLaunch.track(AnalyticsEvent("after-relaunch"))
        await secondLaunch.flush()
        #expect(Self.eventNames(token: token).filter { $0 == "$opt_in" }.count == 1)
        #expect(Self.properties(ofEvent: "after-relaunch", token: token).count == 1)
    }

    /// A user who never chose stays that way through a reset, so an app that
    /// later turns on `optOutTrackingByDefault` still asks them.
    @Test func noConsentChoiceSurvivesResetAndRelaunch() async {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name)
        await firstLaunch.track(AnalyticsEvent("before-sign-out"))
        await firstLaunch.reset()
        #expect(!MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name))

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        #expect(secondLaunch.isOptedOut)
    }

    /// Two consent changes while a sign-out is uploading: the last one, an
    /// opt-in, is what persists.
    @Test func optInDuringSignOutUploadSurvivesRelaunch() async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        await firstLaunch.optInTracking()
        await firstLaunch.track(AnalyticsEvent("before-sign-out"))
        let release = MixpanelCaptureURLProtocol.holdNextRequest(token: token)
        let signingOut = Task { await firstLaunch.reset() }
        try await Self.waitForRequest(token: token)

        await firstLaunch.optOutTracking()
        await firstLaunch.optInTracking()
        release.signal()
        await signingOut.value
        #expect(!firstLaunch.isOptedOut)

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        #expect(!secondLaunch.isOptedOut)
    }

    /// An opt-in erases the persisted flag with its own SDK `reset()` and
    /// writes it again a moment later. A sign-out upload that finishes in
    /// between must still find that the user has made a choice. The test
    /// removes the flag itself to hold that moment open.
    @Test func optInWhosePersistedFlagIsPendingSurvivesSignOut() async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        await firstLaunch.optInTracking()
        await firstLaunch.track(AnalyticsEvent("before-sign-out"))
        let release = MixpanelCaptureURLProtocol.holdNextRequest(token: token)
        let signingOut = Task { await firstLaunch.reset() }
        try await Self.waitForRequest(token: token)

        await firstLaunch.optOutTracking()
        await firstLaunch.optInTracking()
        try await Self.waitUntil("the opt-in was never persisted") {
            MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name)
        }
        UserDefaults(suiteName: "Mixpanel")?.removeObject(forKey: "mixpanel-\(name)-OptOutStatus")
        release.signal()
        await signingOut.value

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name, optOutTrackingByDefault: true)
        #expect(!secondLaunch.isOptedOut)
    }

    // MARK: - Consent withdrawal

    private struct PluginState: Sendable, Equatable {
        var analytics = AnalyticsState()
    }

    private enum PluginAction: Sendable, Equatable {
        case analytics(AnalyticsAction)
    }

    /// The Swidux plugin wired to `service` the way the docs recommend.
    @MainActor
    private static func makePlugin(
        service: MixpanelAnalyticsService
    ) -> AnalyticsPlugin<PluginState, PluginAction> {
        AnalyticsPlugin(
            state: \.analytics,
            extractAction: { if case .analytics(let a) = $0 { a } else { nil } },
            service: service,
            onConsentChange: { await service.setOptedOut($0) }
        )
    }

    /// Waits until a request carrying `token` has been captured.
    private static func waitForRequest(token: String) async throws {
        try await waitUntil("no request arrived") { MixpanelCaptureURLProtocol.requestCount(token: token) > 0 }
    }

    /// Polls `condition` every millisecond, failing the test with `message`
    /// after 10 seconds.
    private static func waitUntil(_ message: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            try #require(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Withdrawing consent through the plugin's hook, followed by the reset
    /// the plugin issues, must send nothing that was queued: events, the
    /// profile update, and the SDK's own `$delete`. Repeating the opt-out
    /// changes nothing, and the next user who consents starts clean.
    @Test @MainActor func consentWithdrawalDiscardsTheQueue() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let plugin = Self.makePlugin(service: service)
        var state = PluginState()
        let alice = "alice-\(UUID().uuidString)"
        let bob = "bob-\(UUID().uuidString)"

        await service.identify(userID: alice, properties: ["plan": .string("pro")])
        for index in 0..<120 {
            await service.track(AnalyticsEvent("queued", ["index": .int(index)]))
        }
        _ = plugin.reduce(state: &state, action: .analytics(.setOptedOut(true)))
        _ = plugin.reduce(state: &state, action: .analytics(.setOptedOut(true)))
        await plugin.flush()

        #expect(service.isOptedOut)
        #expect(MixpanelCaptureURLProtocol.requestCount(token: token) == 0)

        _ = plugin.reduce(state: &state, action: .analytics(.setOptedOut(false)))
        _ = plugin.reduce(
            state: &state,
            action: .analytics(.identify(userID: bob, properties: ["plan": .string("free")]))
        )
        _ = plugin.reduce(state: &state, action: .analytics(.track(AnalyticsEvent("after-consent"))))
        await plugin.flush()

        let after = try #require(Self.properties(ofEvent: "after-consent", token: token).first)
        #expect(after["distinct_id"] as? String == bob)
        #expect(Self.properties(ofEvent: "queued", token: token).isEmpty)
        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(!engage.contains { $0["$delete"] != nil })
        #expect(!engage.contains { $0["$distinct_id"] as? String == alice })
        #expect(engage.contains { ($0["$set"] as? [String: Any])?["plan"] as? String == "free" })
    }

    /// The discarded queue is deleted, not held back: after a relaunch, an
    /// opt-in made through the SDK itself (which, unlike the adapter's, keeps
    /// whatever is still queued) finds nothing from before the withdrawal.
    @Test func withdrawnQueueIsGoneAfterRelaunch() async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name)
        await firstLaunch.identify(userID: "alice-\(UUID().uuidString)", properties: ["plan": .string("pro")])
        for index in 0..<60 {
            await firstLaunch.track(AnalyticsEvent("queued", ["index": .int(index)]))
        }
        await firstLaunch.optOutTracking()
        await firstLaunch.optOutTracking()
        await firstLaunch.reset()

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name)
        #expect(secondLaunch.isOptedOut)

        let instance = try #require(Mixpanel.getInstance(name: name))
        instance.optInTracking()
        while instance.hasOptedOutTracking() {
            await Task.yield()
        }
        instance.track(event: "after-relaunch")
        await withCheckedContinuation { continuation in
            instance.flush(performFullFlush: true) { continuation.resume() }
        }

        #expect(!Self.properties(ofEvent: "after-relaunch", token: token).isEmpty)
        #expect(Self.properties(ofEvent: "queued", token: token).isEmpty)
        #expect(MixpanelCaptureURLProtocol.engagePayloads(token: token).isEmpty)
    }

    /// Measures the in-flight boundary. Opting out returns while an upload is
    /// still waiting for the server. In `mixpanel-swift` 6.8.0+,
    /// `flushNextBatch` checks consent before reading each 50-record batch, so
    /// only the single batch already in flight finishes uploading (`50` total
    /// records: `1` `$identify` plus `49` `"bulk"` events), while remaining
    /// event batches and People updates are stopped and purged from SQLite.
    @Test func optOutDoesNotWaitForAnUploadInFlight() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.identify(userID: "alice-\(UUID().uuidString)", properties: ["plan": .string("pro")])
        for index in 0..<120 {
            await service.track(AnalyticsEvent("bulk", ["index": .int(index)]))
        }
        let release = MixpanelCaptureURLProtocol.holdNextRequest(token: token)
        let flushing = Task { await service.flush() }
        try await Self.waitForRequest(token: token)

        await service.optOutTracking()
        // The first batch is still unanswered, so nothing else has gone out.
        #expect(MixpanelCaptureURLProtocol.requestCount(token: token) == 1)

        release.signal()
        await flushing.value
        #expect(MixpanelCaptureURLProtocol.trackEvents(token: token).count == 50)
        #expect(Self.properties(ofEvent: "bulk", token: token).count == 49)
        #expect(MixpanelCaptureURLProtocol.engagePayloads(token: token).isEmpty)

        // Withdrawn queues were purged from SQLite and stay absent after re-opt-in.
        await service.optInTracking()
        await service.track(AnalyticsEvent("after-consent"))
        await service.flush()
        #expect(!Self.properties(ofEvent: "after-consent", token: token).isEmpty)
        #expect(Self.properties(ofEvent: "bulk", token: token).count == 49)
        #expect(MixpanelCaptureURLProtocol.engagePayloads(token: token).isEmpty)
    }

    /// Ordinary sign-out still sends what the user recorded before it.
    @Test func signOutStillSendsTheQueue() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.identify(userID: "alice-\(UUID().uuidString)", properties: ["plan": .string("pro")])
        await service.track(AnalyticsEvent("before-sign-out"))
        await service.reset()

        #expect(Self.properties(ofEvent: "before-sign-out", token: token).count == 1)
        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(engage.contains { ($0["$set"] as? [String: Any])?["plan"] as? String == "pro" })
    }

    /// The plugin runs consent changes apart from other service calls, so an
    /// opt-out can finish while a sign-out is still uploading. The sign-out's
    /// SDK `reset()` then runs after the opt-out and erases its persisted
    /// flag, and the user was tracked again from the next launch.
    @Test func optOutDuringSignOutUploadSurvivesRelaunch() async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let firstLaunch = Self.makeService(token: token, instanceName: name)
        await firstLaunch.track(AnalyticsEvent("before-sign-out"))
        let release = MixpanelCaptureURLProtocol.holdNextRequest(token: token)
        let signingOut = Task { await firstLaunch.reset() }
        try await Self.waitForRequest(token: token)

        await firstLaunch.optOutTracking()
        release.signal()
        await signingOut.value
        #expect(firstLaunch.isOptedOut)

        Mixpanel.removeInstance(name: name)
        let secondLaunch = Self.makeService(token: token, instanceName: name)
        #expect(secondLaunch.isOptedOut)
    }

    // MARK: - Identity

    /// Init-time super properties were dropped when the service started opted
    /// out, and wiped for the rest of the session by `reset()`.
    @Test func superPropertiesSurviveConsentAndReset() async {
        let token = UUID().uuidString
        let service = Self.makeService(
            token: token,
            optOutTrackingByDefault: true,
            superProperties: ["flavor": .string("pro")]
        )
        await service.optInTracking()
        await service.track(AnalyticsEvent("before-reset"))
        await service.reset()
        await service.track(AnalyticsEvent("after-reset"))
        await service.flush()

        for name in ["before-reset", "after-reset"] {
            let events = Self.properties(ofEvent: name, token: token)
            #expect(events.count == 1, "\(name)")
            #expect(events.first?["flavor"] as? String == "pro", "\(name)")
        }
    }

    /// The Swidux sign-in recipe identifies first and aliases second. With the
    /// SDK's `andIdentify: true` default that re-identified the device back to
    /// its anonymous ID, so every later event lost the user. The alias must
    /// point at the ID the anonymous events were actually sent under.
    @Test func aliasAfterIdentifyKeepsTheUser() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let userID = "u-\(UUID().uuidString)"

        await service.track(AnalyticsEvent("anonymous"))
        await service.identify(userID: userID, properties: [:])
        await service.alias(newID: userID, previousID: nil)
        await service.track(AnalyticsEvent("after-alias"))
        await service.flush()

        let anonymous = try #require(Self.properties(ofEvent: "anonymous", token: token).first)
        let anonymousID = try #require(anonymous["distinct_id"] as? String)
        let event = try #require(Self.properties(ofEvent: "after-alias", token: token).first)
        #expect(event["distinct_id"] as? String == userID)
        let alias = try #require(Self.properties(ofEvent: "$create_alias", token: token).first)
        #expect(alias["alias"] as? String == userID)
        #expect(alias["distinct_id"] as? String == anonymousID)
    }

    /// Aliasing before any identify links the anonymous device ID as sent.
    @Test func aliasBeforeIdentifyUsesTheAnonymousID() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let userID = "u-\(UUID().uuidString)"

        await service.track(AnalyticsEvent("anonymous"))
        await service.alias(newID: userID, previousID: nil)
        await service.flush()

        let anonymous = try #require(Self.properties(ofEvent: "anonymous", token: token).first)
        let alias = try #require(Self.properties(ofEvent: "$create_alias", token: token).first)
        #expect(alias["distinct_id"] as? String == anonymous["distinct_id"] as? String)
    }

    /// The SDK stamps queued People updates with whoever is identified at
    /// flush time, so switching users without a flush sent A's `$set` as B's.
    /// Nothing may be sent twice either: the SDK sets no `$insert_id`, so
    /// Mixpanel keeps duplicates.
    @Test func profileUpdatesStayWithTheirOwnUser() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let userA = "a-\(UUID().uuidString)"
        let userB = "b-\(UUID().uuidString)"

        await service.identify(userID: userA, properties: ["plan": .string("a")])
        await service.track(AnalyticsEvent("as-a"))
        await service.identify(userID: userB, properties: ["plan": .string("b")])
        await service.alias(newID: "alias-\(UUID().uuidString)", previousID: nil)
        await service.flush()

        let sets = MixpanelCaptureURLProtocol.engagePayloads(token: token)
            .compactMap { payload -> String? in
                guard let plan = (payload["$set"] as? [String: Any])?["plan"] as? String else { return nil }
                return "\(plan)->\(payload["$distinct_id"] as? String ?? "?")"
            }
        #expect(sets.sorted() == ["a->\(userA)", "b->\(userB)"])
        let asA = Self.properties(ofEvent: "as-a", token: token)
        #expect(asA.count == 1)
        #expect(asA.first?["distinct_id"] as? String == userA)
    }

    // MARK: - Values on the wire

    /// The SDK sends every `NSNull` as the string `"<null>"` and non-finite
    /// doubles as `"nan"` / `"inf"` (or crashes a Debug build), so none of
    /// them may reach it.
    @Test func nullAndNonFiniteValuesAreOmitted() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.track(
            AnalyticsEvent(
                "values",
                [
                    "top_null": .null,
                    "top_nan": .double(.nan),
                    "list": .array([.null, .double(.infinity), .int(1)]),
                    "object": .dict(["gone": .null, "nan": .double(-.infinity), "kept": .int(2)]),
                ]
            ))
        await service.flush()

        let event = try #require(Self.properties(ofEvent: "values", token: token).first)
        #expect(event["top_null"] == nil)
        #expect(event["top_nan"] == nil)
        let list = try #require(event["list"] as? [Any])
        #expect(list.count == 1)
        #expect(list.first as? Int == 1)
        let object = try #require(event["object"] as? [String: Any])
        #expect(object.keys.sorted() == ["kept"])
    }

    /// A profile property that translates to null is unset rather than set to
    /// the string `"<null>"`.
    @Test func nullProfilePropertiesAreUnset() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.identify(
            userID: "u-\(UUID().uuidString)",
            properties: ["plan": .string("pro"), "coupon": .null]
        )
        await service.flush()

        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        let set = try #require(engage.compactMap { $0["$set"] as? [String: Any] }.first)
        #expect(set["plan"] as? String == "pro")
        #expect(set["coupon"] == nil)
        let unset = try #require(engage.compactMap { $0["$unset"] as? [String] }.first)
        #expect(unset == ["coupon"])
    }

    /// A property left out of a later `identify` is not sent, so its saved
    /// value stays; only an explicit `.null` unsets it. A dictionary is sent
    /// whole, with its nested nulls dropped, and is not unset. The SDK adds
    /// its own properties to every `$set`, but not to an `$unset`.
    @Test func omittedProfilePropertiesAreKeptAndNullDeletes() async {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        let userID = "u-\(UUID().uuidString)"
        await service.identify(
            userID: userID,
            properties: [
                "a": .string("x"), "b": .string("y"),
                "prefs": .dict(["theme": .string("dark")]),
            ])
        await service.flush()
        await service.identify(
            userID: userID,
            properties: ["a": .string("z"), "prefs": .dict(["theme": .null])])
        await service.flush()

        let omitted = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        let sets = omitted.compactMap { $0["$set"] as? [String: Any] }
        #expect(sets.count == 2)
        #expect(sets.first?["a"] as? String == "x")
        #expect(sets.first?["b"] as? String == "y")
        #expect(sets.last?["a"] as? String == "z")
        #expect(sets.last?["b"] == nil)
        #expect((sets.last?["prefs"] as? [String: Any])?.isEmpty == true)
        #expect(sets.last?.keys.filter { !$0.hasPrefix("$") }.sorted() == ["a", "prefs"])
        #expect(sets.last?["$swift_lib_version"] != nil)
        #expect(omitted.allSatisfy { $0["$unset"] == nil })

        await service.identify(userID: userID, properties: ["b": .null])
        await service.flush()

        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(engage.compactMap { $0["$set"] }.count == 2)
        #expect(engage.compactMap { $0["$unset"] as? [String] } == [["b"]])
    }

    // MARK: - Regressions & edge cases

    /// Identifying a new user returns promptly even while an upload is held in
    /// flight: Mixpanel >= 6.8.0 stamps `$distinct_id` when People records are
    /// queued, so changing users no longer flushes ahead of `identify`.
    @Test func identifyDoesNotWaitForAnInFlightUpload() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.identify(userID: "user-1", properties: ["plan": .string("free")])
        await service.track(AnalyticsEvent("before-switch"))

        let release = MixpanelCaptureURLProtocol.holdNextRequest(token: token)
        let flushing = Task { await service.flush() }
        try await Self.waitForRequest(token: token)

        await service.identify(userID: "user-2", properties: ["plan": .string("pro")])
        #expect(MixpanelCaptureURLProtocol.requestCount(token: token) == 1)

        release.signal()
        await flushing.value
        await service.flush()

        let beforeSwitch = try #require(Self.properties(ofEvent: "before-switch", token: token).first)
        #expect(beforeSwitch["distinct_id"] as? String == "user-1")
        let engage = MixpanelCaptureURLProtocol.engagePayloads(token: token)
        #expect(
            engage.contains {
                $0["$distinct_id"] as? String == "user-2"
                    && ($0["$set"] as? [String: Any])?["plan"] as? String == "pro"
            }
        )
    }

    /// Whitespace-only `userID` and `newID` values are dropped, and a
    /// whitespace-only `previousID` falls back to the anonymous distinct ID.
    @Test func whitespaceOnlyIdentifiersAreDroppedOrNormalized() async throws {
        let token = UUID().uuidString
        let service = Self.makeService(token: token)
        await service.track(AnalyticsEvent("anon-before"))
        await service.identify(userID: "   \n ", properties: ["plan": .string("ignored")])
        await service.alias(newID: " \t ", previousID: nil)
        await service.alias(newID: "aliased-id", previousID: "   ")
        await service.flush()

        let anon = try #require(Self.properties(ofEvent: "anon-before", token: token).first)
        let anonDistinctID = try #require(anon["distinct_id"] as? String)
        #expect(anonDistinctID.hasPrefix("$device:"))
        #expect(MixpanelCaptureURLProtocol.engagePayloads(token: token).isEmpty)

        let aliases = Self.properties(ofEvent: "$create_alias", token: token)
        #expect(aliases.count == 1)
        let createAlias = try #require(aliases.first)
        #expect(createAlias["distinct_id"] as? String == anonDistinctID)
        #expect(createAlias["alias"] as? String == "aliased-id")
    }

    /// Cancelling a Task running `optOutTracking()` must still finish purging
    /// the persisted SQLite queue and persist the opt-out choice across relaunch.
    @Test func cancelledOptOutTaskStillPurgesQueueAndPersistsChoice() async throws {
        let token = UUID().uuidString
        let name = "capture-\(UUID().uuidString)"
        let service = Self.makeService(token: token, instanceName: name)
        await service.identify(userID: "alice-\(UUID().uuidString)", properties: ["plan": .string("pro")])
        await service.track(AnalyticsEvent("withdrawn-before-cancel"))

        let task = Task { await service.optOutTracking() }
        await Task.yield()
        task.cancel()
        await task.value

        #expect(service.isOptedOut)
        #expect(MixpanelAnalyticsService.hasPersistedConsentChoice(instanceName: name))

        Mixpanel.removeInstance(name: name)
        let relaunched = Self.makeService(token: token, instanceName: name)
        #expect(relaunched.isOptedOut)

        await relaunched.optInTracking()
        await relaunched.track(AnalyticsEvent("after-reopt"))
        await relaunched.flush()
        #expect(!Self.properties(ofEvent: "after-reopt", token: token).isEmpty)
        #expect(Self.properties(ofEvent: "withdrawn-before-cancel", token: token).isEmpty)
        #expect(MixpanelCaptureURLProtocol.engagePayloads(token: token).isEmpty)
    }

    /// The `init(instance:)` escape hatch honors `getOptions()` for
    /// `optOutTrackingByDefault` and `superProperties` across opt-in and
    /// `reset()`.
    @Test func escapeHatchInstanceHonorsDefaultOptOutAndSuperProperties() async throws {
        _ = MixpanelCaptureURLProtocol.registerOnce
        let token = UUID().uuidString
        let instance = Mixpanel.initialize(
            options: MixpanelOptions(
                token: token,
                flushInterval: 3600,
                instanceName: "capture-\(UUID().uuidString)",
                trackAutomaticEvents: false,
                optOutTrackingByDefault: true,
                superProperties: ["env": "prod"],
                serverURL: MixpanelCaptureURLProtocol.serverURL,
                useGzipCompression: false
            )
        )
        let service = MixpanelAnalyticsService(instance: instance)
        #expect(service.isOptedOut)

        await service.optInTracking()
        await service.track(AnalyticsEvent("first"))
        await service.reset()
        await service.track(AnalyticsEvent("after-reset"))
        await service.flush()

        let first = try #require(Self.properties(ofEvent: "first", token: token).first)
        let afterReset = try #require(Self.properties(ofEvent: "after-reset", token: token).first)
        #expect(first["env"] as? String == "prod")
        #expect(afterReset["env"] as? String == "prod")
    }
}
