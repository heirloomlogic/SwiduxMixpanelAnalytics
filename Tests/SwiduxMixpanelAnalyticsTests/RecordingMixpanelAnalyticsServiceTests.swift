//
//  RecordingMixpanelAnalyticsServiceTests.swift
//  SwiduxMixpanelAnalyticsTests
//

import SwiduxAnalytics
import SwiduxMixpanelAnalytics
import Testing

@Suite("RecordingMixpanelAnalyticsService")
struct RecordingMixpanelAnalyticsServiceTests {
    @Test func forwardsServiceCallsToTheRecorder() async {
        let service = RecordingMixpanelAnalyticsService()
        await service.identify(userID: "user-1", properties: ["tier": .string("pro")])
        await service.track(AnalyticsEvent("opened", ["count": .int(2)]))
        await service.alias(newID: "user-1", previousID: "anon")
        await service.reset()
        await service.flush()

        #expect(
            await service.recorder.calls == [
                .identify(userID: "user-1", properties: ["tier": .string("pro")]),
                .track(AnalyticsEvent("opened", ["count": .int(2)])),
                .alias(newID: "user-1", previousID: "anon"),
                .reset,
                .flush,
            ]
        )
    }

    @Test func consentChangesJoinTheOrderedLog() async {
        let service = RecordingMixpanelAnalyticsService()
        await service.track(AnalyticsEvent("before"))
        await service.optOutTracking()
        await service.reset()
        await service.optInTracking(
            distinctID: "user-1",
            properties: ["source": .string("settings")]
        )
        await service.flush()

        #expect(
            await service.recorder.calls == [
                .track(AnalyticsEvent("before")),
                .setOptedOut(true),
                .reset,
                .setOptedOut(false),
                .flush,
            ]
        )
        #expect(
            await service.optInCalls == [
                .init(distinctID: "user-1", properties: ["source": .string("settings")])
            ]
        )
    }

    @Test func optOutAndOptInTrackTheState() async {
        let service = RecordingMixpanelAnalyticsService()
        #expect(service.isOptedOut == false)

        await service.optOutTracking()
        #expect(service.isOptedOut)

        await service.optInTracking()
        #expect(service.isOptedOut == false)
    }

    @Test func setOptedOutRoutesToOptOutAndOptIn() async {
        let service = RecordingMixpanelAnalyticsService(optedOut: true)
        #expect(service.isOptedOut)

        await service.setOptedOut(false)
        #expect(await service.optInCalls == [.init()])
        #expect(service.isOptedOut == false)

        await service.setOptedOut(true)
        #expect(service.isOptedOut)
        #expect(await service.recorder.calls == [.setOptedOut(false), .setOptedOut(true)])
    }

    @Test func supportsInjectedRecorderAndClear() async {
        let sharedRecorder = RecordingAnalyticsService()
        let service = RecordingMixpanelAnalyticsService(optedOut: true, recorder: sharedRecorder)
        await service.track(AnalyticsEvent("first"))
        await service.optInTracking(distinctID: "user-1")

        #expect(await sharedRecorder.eventNames == ["first"])
        #expect(await service.optInCalls == [.init(distinctID: "user-1")])
        #expect(service.isOptedOut == false)

        await service.clear()
        #expect(await sharedRecorder.calls.isEmpty)
        #expect(await service.optInCalls.isEmpty)
        #expect(service.isOptedOut == false)
    }

    @Test func concurrentConsentAndTracksAgreeWithFinalOptOutState() async {
        let service = RecordingMixpanelAnalyticsService()
        await withTaskGroup(of: Void.self) { group in
            for iteration in 0..<25 {
                group.addTask {
                    await service.setOptedOut(iteration.isMultiple(of: 2))
                }
                group.addTask {
                    await service.track(AnalyticsEvent("tick-\(iteration)"))
                }
            }
            await group.waitForAll()
        }

        let calls = await service.recorder.calls
        let consentEntries = calls.compactMap { call -> Bool? in
            if case .setOptedOut(let optedOut) = call { return optedOut }
            return nil
        }
        #expect(consentEntries.count == 25)
        #expect(consentEntries.last == service.isOptedOut)
    }
}
