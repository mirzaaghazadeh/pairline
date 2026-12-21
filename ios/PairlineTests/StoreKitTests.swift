import StoreKit
import StoreKitTest
import XCTest
@testable import Pairline

/// Purchases against the local StoreKit configuration (Pairline.storekit), no Apple servers.
@MainActor
final class StoreKitTests: XCTestCase {
    private var session: SKTestSession!

    override func setUp() async throws {
        session = try SKTestSession(configurationFileNamed: "Pairline")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        // The test environment takes a moment to serve the configuration's products; on a cold simulator or a CI
        // runner that can be well over 4 s.
        for _ in 0..<75 {
            let products = try await Product.products(for: [PurchaseManager.trialID, PurchaseManager.fullID,
                                                            PurchaseManager.remoteID, PurchaseManager.bundleID])
            if products.count == 4 { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        // GitHub's macOS runners often never serve a local StoreKit test session (no StoreKit daemon session on a
        // headless runner). Skip there, with the reason in the log; on a developer Mac this still fails loudly.
        // ios.yml sets TEST_RUNNER_CI, which xcodebuild passes to the tests as CI.
        if ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("The StoreKit test session served no products on this CI runner; run StoreKitTests locally.")
        }
    }

    override func tearDown() async throws {
        if #available(iOS 17.0, *) { try? await session.setSimulatedError(nil, forAPI: .purchase) }
        session.clearTransactions()
    }

    func testProductsMatchD017() async throws {
        let products = try await Product.products(for: [PurchaseManager.trialID, PurchaseManager.fullID])
        let trial = products.first { $0.id == PurchaseManager.trialID }
        let full = products.first { $0.id == PurchaseManager.fullID }
        XCTAssertEqual(trial?.type, .nonConsumable)
        XCTAssertEqual(trial?.price, 0)
        XCTAssertEqual(full?.type, .nonConsumable)
        XCTAssertEqual(full?.price, Decimal(string: "9.99"))
        XCTAssertEqual(trial?.displayName, "7-day Trial")
    }

    /// The Cloud mode add-on and the first-purchase bundle (D-093, D-098): one-time non-consumables, both $19.99.
    func testCloudModeProductsMatchD093() async throws {
        let products = try await Product.products(for: [PurchaseManager.remoteID, PurchaseManager.bundleID])
        let remote = products.first { $0.id == PurchaseManager.remoteID }
        XCTAssertEqual(remote?.type, .nonConsumable)
        XCTAssertEqual(remote?.price, Decimal(string: "19.99"))
        XCTAssertEqual(remote?.displayName, "Cloud Mode")
        let bundle = products.first { $0.id == PurchaseManager.bundleID }
        XCTAssertEqual(bundle?.type, .nonConsumable)
        XCTAssertEqual(bundle?.price, Decimal(string: "19.99"))
        XCTAssertEqual(bundle?.displayName, "Full Access + Cloud Mode")
    }

    /// "Add Cloud mode" at the first purchase (D-093, D-098): offered before Full Access, priced from the store (33 %
    /// off the two apart), and buying it unlocks both; a fresh start (or Restore) reads both back; a refund takes both away.
    func testBundleUnlocksFullAccessAndCloudMode() async throws {
        let manager = PurchaseManager(timeStore: MemoryTimeStore())
        await manager.refresh()
        await manager.loadProducts()
        let offer = try XCTUnwrap(manager.bundleOffer)
        XCTAssertEqual(offer.savingPercent, 33)
        XCTAssertEqual(offer.bundlePrice, "$19.99")
        XCTAssertEqual(offer.separatePrice, "$29.98")
        XCTAssertEqual(offer.remotePrice, "$19.99")

        let bought = await manager.buyBundle()
        XCTAssertTrue(bought)
        XCTAssertEqual(manager.access, .purchased)
        XCTAssertEqual(manager.remoteAccess, .purchased)
        XCTAssertFalse(manager.remoteAccess.offersPurchase, "a bundle owner is never offered the add-on")
        XCTAssertNil(manager.bundleOffer, "the bundle is only for a first purchase")

        // A new start of the app (what Restore Purchases ends in, too) reads both entitlements from the bundle.
        let relaunched = PurchaseManager(timeStore: MemoryTimeStore())
        await relaunched.refresh()
        XCTAssertEqual(relaunched.access, .purchased)
        XCTAssertEqual(relaunched.remoteAccess, .purchased)

        let transaction = session.allTransactions().first { $0.productIdentifier == PurchaseManager.bundleID }
        XCTAssertNotNil(transaction)
        if let transaction {
            try session.refundTransaction(identifier: transaction.identifier)
        }
        for _ in 0..<20 where manager.access == .purchased {
            try await Task.sleep(nanoseconds: 200_000_000)
            await manager.refresh()
        }
        XCTAssertNotEqual(manager.access, .purchased)
        XCTAssertFalse(manager.remoteAccess.allowsRemote)
    }

    /// Remote mode is part of the trial; after Full Access it's an add-on, sold only then; a refund takes it away.
    func testRemoteModeThroughTrialFullAccessAndAddOn() async throws {
        var now = Date()
        let manager = PurchaseManager(timeStore: MemoryTimeStore(), clock: { now })
        await manager.refresh()
        XCTAssertEqual(manager.remoteAccess, .needsFullAccess)

        let started = await manager.startTrial()
        XCTAssertTrue(started)
        XCTAssertEqual(manager.remoteAccess, .trial)
        XCTAssertTrue(manager.remoteAccess.allowsRemote)
        XCTAssertFalse(manager.remoteAccess.offersPurchase)

        // The trial ends without a purchase: remote mode stops with everything else.
        now = now.addingTimeInterval(8 * 86400)
        manager.evaluate()
        XCTAssertEqual(manager.remoteAccess, .needsFullAccess)

        let boughtFull = await manager.buyFull()
        XCTAssertTrue(boughtFull)
        XCTAssertEqual(manager.remoteAccess, .needsAddOn)
        XCTAssertTrue(manager.remoteAccess.offersPurchase)

        let boughtRemote = await manager.buyRemote()
        XCTAssertTrue(boughtRemote)
        XCTAssertEqual(manager.remoteAccess, .purchased)
        XCTAssertEqual(manager.access, .purchased)

        let transaction = session.allTransactions().first { $0.productIdentifier == PurchaseManager.remoteID }
        XCTAssertNotNil(transaction)
        if let transaction {
            try session.refundTransaction(identifier: transaction.identifier)
        }
        for _ in 0..<20 where manager.remoteAccess == .purchased {
            try await Task.sleep(nanoseconds: 200_000_000)
            await manager.refresh()
        }
        XCTAssertEqual(manager.remoteAccess, .needsAddOn)
        XCTAssertEqual(manager.access, .purchased, "refunding the add-on leaves Full Access alone")
    }

    func testTrialThenExpiryThenPurchase() async throws {
        var now = Date()
        let manager = PurchaseManager(timeStore: MemoryTimeStore(), clock: { now })
        await manager.refresh()
        XCTAssertEqual(manager.access, .notStarted)

        let started = await manager.startTrial()
        XCTAssertTrue(started)
        guard case .trial(let end) = manager.access else { return XCTFail("expected trial, got \(manager.access)") }
        XCTAssertEqual(end.timeIntervalSince(now), TrialPolicy.duration, accuracy: 120)
        XCTAssertTrue(manager.access.allowsLink)

        // Eight days later the link features lock.
        now = now.addingTimeInterval(8 * 86400)
        manager.evaluate()
        guard case .expired = manager.access else { return XCTFail("expected expired, got \(manager.access)") }
        XCTAssertFalse(manager.access.allowsLink)

        // Turning the clock back doesn't help.
        now = now.addingTimeInterval(-3 * 86400)
        manager.evaluate()
        guard case .expired = manager.access else { return XCTFail("clock rollback reopened the trial") }

        let bought = await manager.buyFull()
        XCTAssertTrue(bought)
        XCTAssertEqual(manager.access, .purchased)
    }

    func testRefundedPurchaseLocksAgain() async throws {
        let manager = PurchaseManager(timeStore: MemoryTimeStore())
        let bought = await manager.buyFull()
        XCTAssertTrue(bought)
        XCTAssertEqual(manager.access, .purchased)
        let transaction = session.allTransactions().first { $0.productIdentifier == PurchaseManager.fullID }
        XCTAssertNotNil(transaction)
        if let transaction {
            try session.refundTransaction(identifier: transaction.identifier)
        }
        for _ in 0..<20 where manager.access == .purchased {
            try await Task.sleep(nanoseconds: 200_000_000)
            await manager.refresh()
        }
        XCTAssertNotEqual(manager.access, .purchased)
    }

    /// Apple completed the purchase but StoreKit failed on the iPhone right after (D-113, a TestFlight tester's
    /// systemError): the app reads the Apple Account's purchases again and unlocks without Restore Purchases.
    func testPurchaseThatWentThroughDespiteAnErrorUnlocks() async throws {
        guard #available(iOS 17.0, *) else { throw XCTSkip("Simulated StoreKit errors need iOS 17") }
        let manager = PurchaseManager(timeStore: MemoryTimeStore())
        await manager.refresh()
        XCTAssertEqual(manager.access, .notStarted)
        // The trial lands in the Apple Account, and the app's own purchase call fails.
        _ = try await session.buyProduct(identifier: PurchaseManager.trialID)
        try await session.setSimulatedError(.generic(.unknown), forAPI: .purchase)

        let started = await manager.startTrial()
        XCTAssertTrue(started)
        XCTAssertTrue(manager.access.isTrial, "expected trial, got \(manager.access)")
        XCTAssertNil(manager.message)
    }

    /// A purchase that failed and didn't go through still says why, with StoreKit's code.
    func testFailedPurchaseSaysWhy() async throws {
        guard #available(iOS 17.0, *) else { throw XCTSkip("Simulated StoreKit errors need iOS 17") }
        let manager = PurchaseManager(timeStore: MemoryTimeStore())
        try await session.setSimulatedError(.generic(.unknown), forAPI: .purchase)

        let bought = await manager.buyFull()
        XCTAssertFalse(bought)
        XCTAssertNotEqual(manager.access, .purchased)
        // The test session delivers a simulated error as StoreKit's systemError with its own cause under it
        // ("StoreKit.StoreKitError 1 ← ASDErrorDomain 537"), the shape the tester's iPhone gave (D-113).
        let message = manager.message ?? "no message"
        XCTAssertTrue(message.contains("(StoreKit.StoreKitError "), message)
        XCTAssertTrue(message.contains(" ← "), "the cause under StoreKit's error is named: \(message)")
    }
}
