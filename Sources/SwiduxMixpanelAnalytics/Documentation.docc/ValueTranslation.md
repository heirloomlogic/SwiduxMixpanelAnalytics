# Value Translation

How `AnalyticsValue` cases map onto Mixpanel's `MixpanelType` and `Properties`.

## Overview

`SwiduxAnalytics.AnalyticsValue` is a closed enum so service adapters can translate deterministically into native SDK types without runtime `Any` surprises. This page documents the mapping `MixpanelAnalyticsService` uses.

Mixpanel's `MixpanelType` accepts `String`, `Int`, `UInt`, `Double`, `Float`, `Bool`, `Date`, `URL`, `NSNull`, `[any MixpanelType]`, and `[String: any MixpanelType]`.

## Mapping table

| `AnalyticsValue` case | Mixpanel value |
|---|---|
| `.string(s)` | `s` (as `String`) |
| `.int(n)` | `n` (as `Int`) |
| `.double(d)` | `d` (as `Double`); omitted if NaN or infinite |
| `.bool(b)` | `b` (as `Bool`) |
| `.date(d)` | `d` (as `Date`); omitted if non-finite |
| `.array(values)` | `[any MixpanelType]` (each element recursively mapped; nulls omitted) |
| `.dict(entries)` | `[String: any MixpanelType]` (each value recursively mapped; nulls omitted) |
| `.null` | omitted |

## Behavior notes

- **`Int` vs `Double` are preserved.** `AnalyticsValue.int(5)` becomes `Int`; `.double(5)` becomes `Double`. Mixpanel's UI may render them similarly, but the wire types differ.
- **Nulls are omitted.** The Mixpanel SDK cannot send a JSON `null`: it re-serializes queued data when flushing and turns every `NSNull` into the string `"<null>"`. So `.null` values — at the top level, in arrays, and in dictionaries — are left out rather than arriving as that string. On a user profile, `identify` *unsets* a top-level property whose value is null; that is how a saved property is deleted. A property left out of `identify` is not sent, so its saved value stays. A dropped nested null is not an unset: the array or dictionary is sent without it as the property's new value. See <doc:HowToImplementService>.
- **Non-finite doubles and dates count as null.** NaN and ±infinity make the SDK assert (a crash in Debug builds), serialize as `"nan"` / `"inf"`, or fail JSON encoding at flush time, so they are omitted like `.null`.
- **Empty event properties** (no keys, or containing only nulls) are forwarded as `nil` rather than an empty dictionary, mirroring Mixpanel's `track(event:properties:)` convention.
- **Nested structures** flatten correctly: `.dict(["items": .array([.int(1), .int(2)])])` translates to `[String: any MixpanelType]` with primitive elements intact.

## See Also

- <doc:ServiceReference>
- <doc:HowToImplementService>
