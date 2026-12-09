import XCTest

final class HTMLBodyPerformanceTests: XCTestCase {
    func testLoadKeyUsesStableContentIdentityAndRenderOptions() {
        let base = HTMLBodyLoadKey(
            contentID: "account:message:authored",
            allowRemoteImages: false,
            fontScale: 1)
        XCTAssertEqual(base, HTMLBodyLoadKey(
            contentID: "account:message:authored",
            allowRemoteImages: false,
            fontScale: 1))
        XCTAssertNotEqual(base, HTMLBodyLoadKey(
            contentID: "account:message:full",
            allowRemoteImages: false,
            fontScale: 1))
        XCTAssertNotEqual(base, HTMLBodyLoadKey(
            contentID: "account:message:authored",
            allowRemoteImages: true,
            fontScale: 1))
        XCTAssertNotEqual(base, HTMLBodyLoadKey(
            contentID: "account:message:authored",
            allowRemoteImages: false,
            fontScale: 1.2))
    }

    func testLargeBodyRequiresExplicitApproval() {
        let limit = HTMLBodyRenderPolicy.maximumAutomaticBytes
        XCTAssertFalse(HTMLBodyRenderPolicy.requiresExplicitLoad(
            byteCount: limit,
            userApproved: false))
        XCTAssertTrue(HTMLBodyRenderPolicy.requiresExplicitLoad(
            byteCount: limit + 1,
            userApproved: false))
        XCTAssertFalse(HTMLBodyRenderPolicy.requiresExplicitLoad(
            byteCount: limit + 1,
            userApproved: true))
        XCTAssertFalse(HTMLBodyRenderPolicy.quoteExpansionApprovesFullBody(
            byteCount: limit))
        XCTAssertTrue(HTMLBodyRenderPolicy.quoteExpansionApprovesFullBody(
            byteCount: limit + 1))
    }

    func testNavigationGateRejectsOldCallbackBeforeNewNavigationStarts() {
        let oldNavigation = NSObject()
        var gate = HTMLNavigationIdentityGate()
        gate.didStart(oldNavigation)
        XCTAssertTrue(gate.accepts(oldNavigation))

        gate.reset()
        XCTAssertFalse(gate.accepts(oldNavigation))
    }

    func testNavigationGateMatchesIdentityAndSupportsNilTokenFallback() {
        let expected = NSObject()
        let stale = NSObject()
        var gate = HTMLNavigationIdentityGate()

        gate.didStart(expected)
        XCTAssertTrue(gate.accepts(expected))
        XCTAssertFalse(gate.accepts(stale))
        XCTAssertFalse(gate.accepts(nil))

        gate.didStart(nil)
        XCTAssertTrue(gate.accepts(nil))
        XCTAssertTrue(gate.accepts(stale))
    }

    func testHeightTrackerPublishesChangesButNotDuplicateReports() {
        var tracker = HTMLHeightStability()

        XCTAssertEqual(
            tracker.observe(120),
            .init(shouldPublish: true, isStable: false, height: 120))
        XCTAssertEqual(
            tracker.observe(120.5),
            .init(shouldPublish: false, isStable: true, height: 120))
        XCTAssertEqual(
            tracker.observe(123),
            .init(shouldPublish: true, isStable: false, height: 123))
        XCTAssertEqual(
            tracker.observe(123),
            .init(shouldPublish: false, isStable: true, height: 123))
    }

    // Regression: an A↔B measure↔frame feedback loop (report → SwiftUI frame
    // resize → ResizeObserver → report) used to publish on every cycle forever
    // — one core pegged at ~97% until quit. The tracker must latch after a few
    // reversals and go quiet.
    func testHeightTrackerLatchesOscillation() {
        var tracker = HTMLHeightStability()

        XCTAssertTrue(tracker.observe(396).shouldPublish)
        XCTAssertTrue(tracker.observe(592).shouldPublish)
        XCTAssertTrue(tracker.observe(396).shouldPublish) // flip 1
        XCTAssertTrue(tracker.observe(592).shouldPublish) // flip 2
        let latch = tracker.observe(396)                  // flip 3 → freeze
        XCTAssertEqual(latch, .init(shouldPublish: true, isStable: true, height: 592))

        // Frozen: the oscillation keeps reporting but nothing publishes.
        for h in [CGFloat(592), 396, 592, 396] {
            let obs = tracker.observe(h)
            XCTAssertFalse(obs.shouldPublish)
            XCTAssertTrue(obs.isStable)
            XCTAssertEqual(obs.height, 592)
        }
    }

    // An image can finish loading without producing a second resize event.
    func testHeightTrackerUnlatchesOnNewMeasurementOutsideOscillation() {
        var tracker = HTMLHeightStability()
        for h in [CGFloat(396), 592, 396, 592, 396] { _ = tracker.observe(h) }
        XCTAssertNotNil(tracker.latchedHeight)

        let released = tracker.observe(900)
        XCTAssertEqual(released,
                       .init(shouldPublish: true, isStable: false, height: 900))
        XCTAssertNil(tracker.latchedHeight)
    }

    func testHeightTrackerAcceptsSmallerSettledMemberWithinBridgeRepeatLimit() {
        var tracker = HTMLHeightStability()
        for h: CGFloat in [396, 592, 396, 592, 396] { _ = tracker.observe(h) }
        // The first 396 triggered the latch. JS permits just one duplicate.
        XCTAssertEqual(tracker.observe(396), .init(shouldPublish: true, isStable: false, height: 396))
        XCTAssertNil(tracker.latchedHeight)
    }

    func testDuplicateBridgeReportsCannotRestartOscillationIndefinitely() {
        var tracker = HTMLHeightStability()
        var published = 0
        for _ in 0..<50 {
            for h: CGFloat in [400, 400, 600, 600] where tracker.observe(h).shouldPublish {
                published += 1
            }
        }
        XCTAssertLessThan(published, 16)
        XCTAssertEqual(tracker.latchedHeight, 600)
        XCTAssertTrue(tracker.observe(900).shouldPublish)
    }

    func testHeightTrackerResetForNewDocument() {
        var tracker = HTMLHeightStability()
        _ = tracker.observe(400)
        _ = tracker.observe(400)
        tracker.reset()

        XCTAssertNil(tracker.lastHeight)
        XCTAssertEqual(tracker.stableSamples, 0)
        XCTAssertTrue(tracker.observe(400).shouldPublish)
    }

    func testLoadKeyPoolKeyIncludesContentRemoteAndScale() {
        let key = HTMLBodyLoadKey(
            contentID: "m1:full", allowRemoteImages: false, fontScale: 1.25)
        XCTAssertEqual(key.poolKey, "m1:full|r=0|f=1.250")
        XCTAssertNotEqual(
            key.poolKey,
            HTMLBodyLoadKey(
                contentID: "m1:full", allowRemoteImages: true, fontScale: 1.25)
                .poolKey)
    }

    func testHeightCacheEvictsLeastRecentlyUsed() {
        var cache = HTMLBodyHeightCache(capacity: 2)
        cache.store(100, width: 700, for: "a")
        cache.store(200, width: 700, for: "b")
        XCTAssertEqual(cache.height(for: "a", width: 700), 100) // a now most recent

        cache.store(300, width: 700, for: "c")

        XCTAssertNil(cache.height(for: "b", width: 700))
        XCTAssertEqual(cache.height(for: "a", width: 700), 100)
        XCTAssertEqual(cache.height(for: "c", width: 700), 300)
    }

    func testHeightCacheIgnoresNonPositive() {
        var cache = HTMLBodyHeightCache(capacity: 4)
        cache.store(0, width: 700, for: "a")
        cache.store(-10, width: 700, for: "b")
        cache.store(100, width: 0, for: "c")
        XCTAssertNil(cache.height(for: "a", width: 700))
        XCTAssertNil(cache.height(for: "b", width: 700))
        XCTAssertNil(cache.height(for: "c", width: 700))
    }

    func testHeightCacheRejectsMismatchedWidth() {
        var cache = HTMLBodyHeightCache(capacity: 4)
        cache.store(400, width: 700, for: "a")

        // Split resized: a differently-laid-out width must not reuse the height.
        XCTAssertNil(cache.height(for: "a", width: 500))
        // Sub-point rounding can reuse it.
        XCTAssertEqual(cache.height(for: "a", width: 700.5), 400)
        cache.store(650, width: 500, for: "a")
        XCTAssertEqual(cache.height(for: "a", width: 500), 650)
        XCTAssertEqual(cache.height(for: "a", width: 700), 400)
    }

    func testPoolLedgerPrefersFreeThenStealsOldestPrerender() {
        var ledger = HTMLWebViewPoolLedger(capacity: 3)
        ledger.parkFree()
        _ = ledger.parkPrerender(key: "prev")
        _ = ledger.parkPrerender(key: "next")
        XCTAssertEqual(ledger.parkedCount, 3)

        XCTAssertEqual(ledger.acquireForDequeue(), .free)
        XCTAssertEqual(ledger.acquireForDequeue(), .stolenPrerender("prev"))
        XCTAssertEqual(ledger.acquireForDequeue(), .stolenPrerender("next"))
        XCTAssertEqual(ledger.acquireForDequeue(), .createNew)
    }

    func testPoolLedgerParkPrerenderEvictsOldestWhenFull() {
        var ledger = HTMLWebViewPoolLedger(capacity: 2)
        _ = ledger.parkPrerender(key: "a")
        _ = ledger.parkPrerender(key: "b")
        let dropped = ledger.parkPrerender(key: "c")
        XCTAssertEqual(dropped, "a")
        XCTAssertEqual(ledger.prerenderOrder, ["b", "c"])
        XCTAssertTrue(ledger.claimPrerender(key: "c"))
        XCTAssertFalse(ledger.claimPrerender(key: "a"))
    }

    func testPoolLedgerParkPrerenderDropsFreeBeforePainted() {
        var ledger = HTMLWebViewPoolLedger(capacity: 2)
        ledger.parkFree()
        ledger.parkFree()
        XCTAssertEqual(ledger.freeCount, 2)
        let dropped = ledger.parkPrerender(key: "ready")
        XCTAssertNil(dropped)
        XCTAssertEqual(ledger.freeCount, 1)
        XCTAssertEqual(ledger.prerenderOrder, ["ready"])
    }

    func testNeighborPrerenderPolicyNeverAllowsRemoteImages() {
        // Pre-render must not fire tracking pixels for unopened neighbors,
        // even under Always / VIP policy. Pool keys encode allowRemoteImages
        // so a blocked pre-render cannot satisfy an allowed open.
        XCTAssertFalse(HTMLBodyPrerenderPolicy.allowRemoteImages)
        let blocked = HTMLBodyLoadKey(
            contentID: "m1:full",
            allowRemoteImages: HTMLBodyPrerenderPolicy.allowRemoteImages,
            fontScale: 1.0)
        let allowed = HTMLBodyLoadKey(
            contentID: "m1:full",
            allowRemoteImages: true,
            fontScale: 1.0)
        XCTAssertNotEqual(blocked.poolKey, allowed.poolKey)
        XCTAssertTrue(blocked.poolKey.contains("|r=0|"))
        XCTAssertTrue(allowed.poolKey.contains("|r=1|"))
    }

    func testPrerenderSelectionPrefersAuthoredHead() {
        let html = """
        <div>New reply body</div>
        <div class="gmail_quote">On Mon, someone wrote:<br>history</div>
        """
        let candidate = HTMLBodyPrerenderSelection.candidate(
            messageId: "m1", bodyHTML: html)
        XCTAssertEqual(candidate?.contentID, "m1:authored")
        XCTAssertEqual(candidate?.html.contains("New reply body"), true)
        XCTAssertEqual(candidate?.html.contains("gmail_quote"), false)
    }

    func testPrerenderSelectionSkipsOversizedBodies() {
        let huge = String(repeating: "x", count: HTMLBodyRenderPolicy.maximumAutomaticBytes + 1)
        let wrapped = "<div>\(huge)</div>"
        XCTAssertNil(HTMLBodyPrerenderSelection.candidate(
            messageId: "m1", bodyHTML: wrapped))
    }

    func testPrerenderSelectionUsesFullWhenNoQuote() {
        let html = "<p>Hello only</p>"
        let candidate = HTMLBodyPrerenderSelection.candidate(
            messageId: "m2", bodyHTML: html)
        XCTAssertEqual(candidate?.contentID, "m2:full")
        XCTAssertEqual(candidate?.html, html)
    }
}
