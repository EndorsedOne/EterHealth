#!/bin/sh
# Exercise the actual Watch-only parser without creating an iOS test double.
set -eu
cd "$(dirname "$0")/.."
{
    sed -n '1,/^struct WatchWorkoutSummary/p' 'EterHealthWatch Watch App/WatchWorkoutManager.swift' |
        sed '/^import /{ /Foundation/!d; }; /^struct WatchWorkoutSummary/d'
    printf '%s\n' '
let current = Date(timeIntervalSince1970: 2000)
assert(!WatchTwinPayload(["summaryUpdatedAt": NSNumber(value: 1000.0)]).canReplaceSummary(updatedAt: current))
private let fresh = WatchTwinPayload(["summaryUpdatedAt": NSNumber(value: 3000.0)])
assert(fresh.updatedAt == Date(timeIntervalSince1970: 3000))
assert(fresh.canReplaceSummary(updatedAt: current))
assert(fresh.canReplaceSummary(updatedAt: nil))
assert(!WatchTwinPayload([:]).canReplaceSummary(updatedAt: current))
assert(!WatchTwinPayload(["summaryUpdatedAt": Double.nan]).canReplaceSummary(updatedAt: current))
private let rest = WatchActivePayload(["workoutContextID": "context-A", "restEndsAt": NSNumber(value: 3000.0)])
assert(rest.restEndsAt == Date(timeIntervalSince1970: 3000))
assert(rest.isDuplicate(of: "context-A"))
assert(!rest.isDuplicate(of: "context-B"))
assert(!rest.isDuplicate(of: nil)) // A newly started session must reapply context.
assert(!WatchActivePayload([:]).isDuplicate(of: nil)) // Legacy payloads still apply.
print("Watch summary regression checks passed")'
} | swift -
