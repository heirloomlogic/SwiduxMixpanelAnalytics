//
//  AnalyticsValueMixpanelTests.swift
//  SwiduxMixpanelAnalyticsTests
//

import Foundation
import Mixpanel
import SwiduxAnalytics
import Testing

@testable import SwiduxMixpanelAnalytics

@Suite("AnalyticsValue → Mixpanel translation")
struct AnalyticsValueMixpanelTests {
    @Test func stringMapsToString() {
        let value = AnalyticsValue.string("hello").toMixpanelType()
        #expect((value as? String) == "hello")
    }

    @Test func intMapsToInt() {
        let value = AnalyticsValue.int(42).toMixpanelType()
        #expect((value as? Int) == 42)
    }

    @Test func doubleMapsToDouble() {
        let value = AnalyticsValue.double(3.14).toMixpanelType()
        #expect((value as? Double) == 3.14)
    }

    @Test func boolMapsToBool() {
        let value = AnalyticsValue.bool(true).toMixpanelType()
        #expect((value as? Bool) == true)
    }

    @Test func dateRoundTrips() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let value = AnalyticsValue.date(date).toMixpanelType()
        #expect((value as? Date) == date)
    }

    @Test func nullMapsToNSNull() {
        let value = AnalyticsValue.null.toMixpanelType()
        #expect(value is NSNull)
    }

    @Test func arrayPreservesElementTypes() {
        let value = AnalyticsValue.array([.string("a"), .int(1), .bool(true)]).toMixpanelType()
        let array = try? #require(value as? [any MixpanelType])
        #expect((array?[0] as? String) == "a")
        #expect((array?[1] as? Int) == 1)
        #expect((array?[2] as? Bool) == true)
    }

    @Test func dictPreservesKeysAndTypes() {
        let value = AnalyticsValue.dict([
            "name": .string("widget"),
            "count": .int(7),
        ]).toMixpanelType()
        let dict = try? #require(value as? [String: any MixpanelType])
        #expect((dict?["name"] as? String) == "widget")
        #expect((dict?["count"] as? Int) == 7)
    }

    @Test func nestedStructuresFlatten() {
        let nested: AnalyticsValue = .dict([
            "tags": .array([.string("a"), .string("b")]),
            "meta": .dict(["active": .bool(true)]),
        ])
        let result = nested.toMixpanelType() as? [String: any MixpanelType]
        let tags = result?["tags"] as? [any MixpanelType]
        #expect((tags?[0] as? String) == "a")
        let meta = result?["meta"] as? [String: any MixpanelType]
        #expect((meta?["active"] as? Bool) == true)
    }

    /// Mixpanel's own `assertPropertyTypes` traps `Swift.assert` on a
    /// non-finite `Double` in Debug builds, so NaN must never reach the SDK
    /// as a raw `Double`.
    @Test func nanDoubleMapsToNSNull() {
        let value = AnalyticsValue.double(.nan).toMixpanelType()
        #expect(value is NSNull)
    }

    @Test func positiveInfinityDoubleMapsToNSNull() {
        let value = AnalyticsValue.double(.infinity).toMixpanelType()
        #expect(value is NSNull)
    }

    @Test func negativeInfinityDoubleMapsToNSNull() {
        let value = AnalyticsValue.double(-.infinity).toMixpanelType()
        #expect(value is NSNull)
    }

    @Test func intAndDoubleAreNotConflated() {
        let intResult = AnalyticsValue.int(5).toMixpanelType()
        let doubleResult = AnalyticsValue.double(5).toMixpanelType()
        #expect(intResult is Int)
        #expect(doubleResult is Double)
    }

    /// The SDK sends `NSNull` as the string `"<null>"`, so null entries are
    /// omitted rather than translated.
    @Test func dictionaryExtensionOmitsNullEntries() {
        let input: [String: AnalyticsValue] = [
            "amount": .int(10),
            "label": .string("hi"),
            "missing": .null,
            "ratio": .double(.nan),
        ]
        let props = input.toMixpanelProperties()
        #expect(props.keys.sorted() == ["amount", "label"])
        #expect((props["amount"] as? Int) == 10)
        #expect((props["label"] as? String) == "hi")
    }

    /// The SDK asserts on non-finite doubles (crashing Debug builds), so they
    /// translate to null.
    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteDoubleMapsToNull(value: Double) {
        #expect(AnalyticsValue.double(value).toMixpanelType() is NSNull)
    }

    @Test func nestedCollectionsOmitNulls() {
        let value = AnalyticsValue.dict([
            "list": .array([.null, .int(1), .double(.infinity)]),
            "gone": .null,
        ]).toMixpanelType()
        let dict = value as? [String: any MixpanelType]
        #expect(dict?.keys.sorted() == ["list"])
        let list = dict?["list"] as? [any MixpanelType]
        #expect(list?.count == 1)
        #expect((list?.first as? Int) == 1)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteDatesMapToNullAndAreOmitted(interval: TimeInterval) {
        let badDate = Date(timeIntervalSinceReferenceDate: interval)
        #expect(AnalyticsValue.date(badDate).toMixpanelType() is NSNull)

        let props: [String: AnalyticsValue] = [
            "bad": .date(badDate),
            "good": .date(Date(timeIntervalSince1970: 1_700_000_000)),
            "past": .date(.distantPast),
            "future": .date(.distantFuture),
            "list": .array([.date(badDate), .int(2)]),
            "nested": .dict(["bad": .date(badDate), "ok": .bool(true)]),
        ]
        let converted = props.toMixpanelProperties()
        #expect(converted.keys.sorted() == ["future", "good", "list", "nested", "past"])
        let list = converted["list"] as? [any MixpanelType]
        #expect(list?.count == 1)
        #expect((list?.first as? Int) == 2)
        let nested = converted["nested"] as? [String: any MixpanelType]
        #expect(nested?.keys.sorted() == ["ok"])
    }

    @Test func emptyDictionaryRoundTrips() {
        let props: [String: AnalyticsValue] = [:]
        #expect(props.toMixpanelProperties().isEmpty)
    }

    @Test func arrayOfDictsPreservesStructure() {
        let value = AnalyticsValue.array([
            .dict(["id": .int(1), "name": .string("a")]),
            .dict(["id": .int(2), "name": .string("b")]),
        ]).toMixpanelType()
        let array = try? #require(value as? [any MixpanelType])
        let first = array?[0] as? [String: any MixpanelType]
        let second = array?[1] as? [String: any MixpanelType]
        #expect((first?["id"] as? Int) == 1)
        #expect((first?["name"] as? String) == "a")
        #expect((second?["id"] as? Int) == 2)
        #expect((second?["name"] as? String) == "b")
    }

    @Test func dictContainingArrayPreservesStructure() {
        let value = AnalyticsValue.dict([
            "scores": .array([.int(10), .int(20), .int(30)])
        ]).toMixpanelType()
        let dict = try? #require(value as? [String: any MixpanelType])
        let scores = dict?["scores"] as? [any MixpanelType]
        #expect((scores?[0] as? Int) == 10)
        #expect((scores?[1] as? Int) == 20)
        #expect((scores?[2] as? Int) == 30)
    }

    @Test func deeplyNestedStructurePreservesFidelity() {
        // dict → dict → array → dict → scalar (four levels of nesting).
        let value = AnalyticsValue.dict([
            "level1": .dict([
                "level2": .array([
                    .dict(["level3": .string("deep")])
                ])
            ])
        ]).toMixpanelType()
        let level1 = (value as? [String: any MixpanelType])?["level1"] as? [String: any MixpanelType]
        let level2 = level1?["level2"] as? [any MixpanelType]
        let level3 = level2?[0] as? [String: any MixpanelType]
        #expect((level3?["level3"] as? String) == "deep")
    }
}
