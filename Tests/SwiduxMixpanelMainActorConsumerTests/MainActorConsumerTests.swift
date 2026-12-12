//
//  MainActorConsumerTests.swift
//  SwiduxMixpanelMainActorConsumerTests
//

import Swidux
import SwiduxAnalytics
import SwiduxMixpanelAnalytics
import SwiftUI
import Testing

@Swidux
nonisolated struct ConsumerState: Equatable, Sendable {
    var count: Int = 0
    var userID: String? = nil
    var isPro: Bool = false
    @Slice var analytics: AnalyticsState = .init()
}

nonisolated enum ConsumerAction: Sendable, Equatable {
    case increment
    case signIn(String, isPro: Bool)
    case signOut
    case analytics(AnalyticsAction)
}

private func reduceConsumer(
    state: inout ConsumerState,
    action: ConsumerAction
) -> Effect<ConsumerAction>? {
    switch action {
    case .increment:
        state.count += 1
    case .signIn(let userID, let isPro):
        state.userID = userID
        state.isPro = isPro
    case .signOut:
        state.userID = nil
        state.isPro = false
    case .analytics:
        break
    }
    return nil
}

private struct ConsumerHomeView: View {
    let store: Store<ConsumerState, ConsumerAction>

    var body: some View {
        Text("Count: \(store.count)")
            .trackScreen("Home", store: store, action: ConsumerAction.analytics)
    }
}

@Suite("MainActor default isolation consumer ergonomics")
struct MainActorConsumerTests {
    @Test("Store, AnalyticsPlugin, mapper, identity, consent, and trackScreen work under @MainActor default isolation")
    func storePluginsMapperIdentityAndViewsWork() async {
        let service = RecordingMixpanelAnalyticsService(optedOut: true)
        let mapper = AnalyticsMapper<ConsumerState, ConsumerAction>.onTransition {
            oldState, newState, action in
            guard case .increment = action, oldState.count == 0, newState.count == 1 else {
                return []
            }
            return [AnalyticsEvent("first_increment", ["count": .int(newState.count)])]
        }
        let identity = AnalyticsIdentity<ConsumerState>(
            userID: \.userID,
            userProperties: { state in
                ["tier": .string(state.isPro ? "pro" : "free")]
            }
        )
        let analytics = AnalyticsPlugin<ConsumerState, ConsumerAction>(
            state: \.analytics,
            extractAction: { if case .analytics(let a) = $0 { a } else { nil } },
            service: service,
            mapper: mapper,
            identity: identity,
            onConsentChange: { await service.setOptedOut($0) }
        )

        let store = Store(
            initialState: ConsumerState(analytics: AnalyticsState(isOptedOut: service.isOptedOut)),
            reducer: reduceConsumer,
            plugins: [analytics]
        )
        defer { store.cancelEffects() }

        #expect(store.analytics.isOptedOut)
        _ = ConsumerHomeView(store: store).body

        store.send(.analytics(.setOptedOut(false)))
        store.send(.signIn("user-1", isPro: true))
        store.send(.increment)
        store.send(.signOut)
        await store.flush()

        store.send(.analytics(.setOptedOut(true)))
        await store.flush()

        #expect(store.analytics.isOptedOut)
        #expect(service.isOptedOut)
        #expect(await service.optInCalls == [.init()])
        #expect(
            await service.recorder.calls == [
                .setOptedOut(false),
                .identify(userID: "user-1", properties: ["tier": .string("pro")]),
                .track(AnalyticsEvent("first_increment", ["count": .int(1)])),
                .reset,
                .flush,
                .setOptedOut(true),
                .reset,
                .flush,
            ]
        )
    }

    @Test("TestStore supports AnalyticsPlugin and RecordingAnalyticsService under @MainActor default isolation")
    func testStoreSupportsAnalyticsUnderMainActorDefault() async throws {
        let recorder = RecordingAnalyticsService()
        let mapper = AnalyticsMapper<ConsumerState, ConsumerAction>.onTransition {
            oldState, newState, action in
            guard case .increment = action, oldState.count == 0, newState.count == 1 else {
                return []
            }
            return [AnalyticsEvent("first_increment", ["count": .int(newState.count)])]
        }
        let analytics = AnalyticsPlugin<ConsumerState, ConsumerAction>(
            state: \.analytics,
            extractAction: { if case .analytics(let a) = $0 { a } else { nil } },
            service: recorder,
            mapper: mapper,
            onConsentChange: { await recorder.setOptedOut($0) }
        )
        let testStore = TestStore(
            initialState: ConsumerState(),
            reducer: reduceConsumer,
            plugins: [analytics]
        )

        try testStore.send(.increment) {
            $0.count = 1
        }
        try testStore.send(
            .analytics(.screenView("Settings", properties: ["tab": .string("privacy")]))
        ) {
            $0.analytics = AnalyticsState(currentScreen: "Settings")
        }
        await testStore.flush()

        try testStore.send(.analytics(.setOptedOut(true))) {
            $0.analytics = AnalyticsState(isOptedOut: true, currentScreen: "Settings")
        }
        try await testStore.finish()
        await testStore.flush()

        #expect(
            await recorder.calls == [
                .track(AnalyticsEvent("first_increment", ["count": .int(1)])),
                .track(
                    AnalyticsEvent(
                        "screen_view",
                        ["tab": .string("privacy"), "screen_name": .string("Settings")]
                    )
                ),
                .flush,
                .setOptedOut(true),
                .reset,
                .flush,
            ]
        )
    }
}
