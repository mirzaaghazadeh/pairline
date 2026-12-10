import RevenueCat
import UIKit
import XCTest
@testable import Pairline

/// Purchases through RevenueCat (D-111): what its customer info grants, how it merges with this iPhone's own
/// transactions, how its errors read, and `PurchaseManager`'s flows on top of any store. No network: the customer info
/// is RevenueCat's own JSON, decoded the way the SDK does.
@MainActor
final class RevenueCatStoreTests: XCTestCase {
    private static let requestDate = "2026-12-10T12:00:00Z"

    // MARK: - RevenueCat's customer info

    func testNothingBoughtGrantsNothing() throws {
        let snapshot = RevenueCatStore.snapshot(from: try Self.customerInfo())
        XCTAssertFalse(snapshot.fullAccess)
        XCTAssertFalse(snapshot.cloudMode)
        XCTAssertNil(snapshot.trialStart)
        XCTAssertEqual(snapshot.trustedDates, [try Self.date(Self.requestDate)],
                       "RevenueCat's server time bounds the trial clock even with nothing bought")
    }

    func testFullAccessEntitlement() throws {
        let info = try Self.customerInfo(entitlements: [RevenueCatStore.fullAccessEntitlement: PurchaseManager.fullID],
                                         purchases: [PurchaseManager.fullID: "2026-12-01T09:00:00Z"])
        let snapshot = RevenueCatStore.snapshot(from: info)
        XCTAssertTrue(snapshot.fullAccess)
        XCTAssertFalse(snapshot.cloudMode, "Full Access alone doesn't include Cloud mode (D-093)")
        XCTAssertTrue(snapshot.trustedDates.contains(try Self.date("2026-12-01T09:00:00Z")))
    }

    /// Full Access + Cloud mode is one product that RevenueCat attaches to both entitlements (D-093, D-098).
    func testBundleGrantsBothEntitlements() throws {
        let info = try Self.customerInfo(entitlements: [RevenueCatStore.fullAccessEntitlement: PurchaseManager.bundleID,
                                                        RevenueCatStore.cloudModeEntitlement: PurchaseManager.bundleID],
                                         purchases: [PurchaseManager.bundleID: "2026-12-02T09:00:00Z"])
        let snapshot = RevenueCatStore.snapshot(from: info)
        XCTAssertTrue(snapshot.fullAccess)
        XCTAssertTrue(snapshot.cloudMode)
    }

    /// The trial item is no entitlement: its purchase date starts the free week, and the app works out the end.
    func testTrialStartsAtTheTrialItemsPurchaseDate() throws {
        let info = try Self.customerInfo(purchases: [PurchaseManager.trialID: "2026-12-05T08:30:00Z"])
        let snapshot = RevenueCatStore.snapshot(from: info)
        XCTAssertFalse(snapshot.fullAccess)
        XCTAssertEqual(snapshot.trialStart, try Self.date("2026-12-05T08:30:00Z"))
    }

    // MARK: - Merging with this iPhone's transactions

    func testMergeGrantsWhatEitherSourceGrants() {
        let start1 = Date(timeIntervalSince1970: 1_000)
        let start2 = Date(timeIntervalSince1970: 2_000)
        let revenueCat = PurchaseSnapshot(fullAccess: true, cloudMode: false, trialStart: start2,
                                          trustedDates: [start2])
        let device = PurchaseSnapshot(fullAccess: false, cloudMode: true, trialStart: start1, trustedDates: [start1])
        let merged = revenueCat.merged(with: device)
        XCTAssertTrue(merged.fullAccess)
        XCTAssertTrue(merged.cloudMode)
        XCTAssertEqual(merged.trialStart, start1, "the earlier trial start wins: merging never lengthens the trial")
        XCTAssertEqual(Set(merged.trustedDates), [start1, start2])
        XCTAssertEqual(PurchaseSnapshot().merged(with: PurchaseSnapshot()), PurchaseSnapshot())
    }

    // MARK: - Errors

    func testNetworkErrorsReadAsStoreUnavailable() {
        for code in [ErrorCode.networkError, .offlineConnectionError, .productNotAvailableForPurchaseError] {
            let error = NSError(domain: ErrorCode.errorDomain, code: code.rawValue)
            XCTAssertEqual(RevenueCatStore.translate(error) as? PurchaseStoreError, .unavailable, "\(code)")
        }
        let other = NSError(domain: ErrorCode.errorDomain, code: ErrorCode.storeProblemError.rawValue)
        XCTAssertNil(RevenueCatStore.translate(other) as? PurchaseStoreError, "other errors keep their code")
        XCTAssertEqual(RevenueCatStore.code(of: NSError(domain: ErrorCode.errorDomain,
                                                        code: ErrorCode.purchaseCancelledError.rawValue)),
                       .purchaseCancelledError)
        XCTAssertNil(RevenueCatStore.code(of: NSError(domain: NSURLErrorDomain, code: -1009)))
    }

    // MARK: - PurchaseManager on any store

    func testPurchaseAppliesTheStoresAnswer() async {
        let store = FakeStore()
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore())
        await manager.refresh()
        XCTAssertEqual(manager.access, .notStarted)

        store.outcome = .purchased(PurchaseSnapshot(fullAccess: true, cloudMode: true))
        let bought = await manager.buyBundle()
        XCTAssertTrue(bought)
        XCTAssertEqual(store.bought, [PurchaseManager.bundleID])
        XCTAssertEqual(manager.access, .purchased)
        XCTAssertEqual(manager.remoteAccess, .purchased)
        XCTAssertNil(manager.message)
    }

    func testCloudModeWithoutFullAccessNeedsFullAccess() async {
        let store = FakeStore()
        store.current = PurchaseSnapshot(fullAccess: false, cloudMode: true)
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore())
        await manager.refresh()
        XCTAssertEqual(manager.remoteAccess, .needsFullAccess, "the add-on works only with Full Access (D-093)")
    }

    func testTrialFromTheStoreRunsSevenDays() async {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeStore()
        store.current = PurchaseSnapshot(trialStart: now)
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore(), clock: { now })
        await manager.refresh()
        guard case .trial(let end) = manager.access else { return XCTFail("expected trial, got \(manager.access)") }
        XCTAssertEqual(end, now.addingTimeInterval(TrialPolicy.duration))
        XCTAssertEqual(manager.remoteAccess, .trial)

        now = now.addingTimeInterval(8 * 86400)
        manager.evaluate()
        guard case .expired = manager.access else { return XCTFail("expected expired, got \(manager.access)") }
    }

    /// RevenueCat's server time keeps the trial clock from going back with the device clock.
    func testStoreTimeBoundsTheTrialClock() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeStore()
        store.current = PurchaseSnapshot(trialStart: start, trustedDates: [start.addingTimeInterval(8 * 86400)])
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore(), clock: { start })
        await manager.refresh()
        guard case .expired = manager.access else { return XCTFail("the device clock reopened the trial") }
    }

    func testPendingCancelledUnavailableAndUnverifiedPurchases() async {
        let store = FakeStore()
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore())
        await manager.refresh()

        store.outcome = .pending
        var bought = await manager.buyFull()
        XCTAssertFalse(bought)
        XCTAssertEqual(manager.message, String(localized: "Your purchase is waiting for approval."))

        manager.message = nil
        store.outcome = .cancelled
        bought = await manager.buyFull()
        XCTAssertFalse(bought)
        XCTAssertNil(manager.message, "cancelling says nothing")

        store.error = PurchaseStoreError.unavailable
        bought = await manager.startTrial()
        XCTAssertFalse(bought)
        XCTAssertEqual(manager.message,
                       String(localized: "The App Store isn't available right now. Check your connection and try again."))

        store.error = PurchaseStoreError.unverified
        bought = await manager.buyRemote()
        XCTAssertFalse(bought)
        XCTAssertEqual(manager.message, String(localized: "The purchase couldn't be verified."))
        XCTAssertEqual(manager.access, .notStarted)
        XCTAssertFalse(manager.busy)
    }

    func testRestoreSaysWhetherAPurchaseWasFound() async {
        let store = FakeStore()
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore())
        await manager.restore()
        XCTAssertEqual(manager.message, String(localized: "No purchase was found for this Apple Account."))

        store.current = PurchaseSnapshot(fullAccess: true)
        await manager.restore()
        XCTAssertEqual(manager.access, .purchased)
        XCTAssertEqual(manager.message, String(localized: "Your purchase was restored."))
    }

    /// Prices come from the store's storefront; the bundle's saving is worked out from them (D-093, D-098).
    func testBundleOfferFromStorePrices() async {
        let store = FakeStore()
        let usd = Decimal.FormatStyle.Currency(code: "USD", locale: Locale(identifier: "en_US"))
        store.served = [
            PurchaseManager.fullID: StorePrice(id: PurchaseManager.fullID, displayPrice: "$9.99", price: 9.99,
                                               format: usd),
            PurchaseManager.remoteID: StorePrice(id: PurchaseManager.remoteID, displayPrice: "$19.99", price: 19.99,
                                                 format: usd),
            PurchaseManager.bundleID: StorePrice(id: PurchaseManager.bundleID, displayPrice: "$19.99", price: 19.99,
                                                 format: usd),
        ]
        let manager = PurchaseManager(store: store, timeStore: MemoryTimeStore())
        await manager.refresh()
        XCTAssertNil(manager.bundleOffer, "no offer before the prices load")
        await manager.loadProducts()
        let offer = try? XCTUnwrap(manager.bundleOffer)
        XCTAssertEqual(offer?.bundlePrice, "$19.99")
        XCTAssertEqual(offer?.separatePrice, "$29.98")
        XCTAssertEqual(offer?.savingPercent, 33)
        XCTAssertEqual(manager.priceText, "$9.99")
        XCTAssertEqual(manager.remotePriceText, "$19.99")
    }

    // MARK: - Helpers

    private static func date(_ iso: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: iso))
    }

    /// A customer as RevenueCat's API returns it: [entitlements] maps an entitlement to the lifetime product that
    /// unlocks it; [purchases] maps a one-time product to its purchase date.
    private static func customerInfo(entitlements: [String: String] = [:],
                                     purchases: [String: String] = [:]) throws -> CustomerInfo {
        var nonSubscriptions: [String: Any] = [:]
        for (product, date) in purchases {
            nonSubscriptions[product] = [[
                "id": "rc-\(product)",
                "store_transaction_id": "2000000\(abs(product.hashValue) % 1_000_000)",
                "purchase_date": date,
                "original_purchase_date": date,
                "is_sandbox": false,
                "store": "app_store",
            ] as [String: Any]]
        }
        var entitlementInfos: [String: Any] = [:]
        for (entitlement, product) in entitlements {
            entitlementInfos[entitlement] = [
                "product_identifier": product,
                "purchase_date": purchases[product] ?? "2026-12-01T00:00:00Z",
                "expires_date": NSNull(),
            ] as [String: Any]
        }
        let json: [String: Any] = [
            "request_date": requestDate,
            "request_date_ms": 1_796_472_000_000,
            "subscriber": [
                "first_seen": "2026-12-01T00:00:00Z",
                "original_app_user_id": "$RCAnonymousID:00000000000000000000000000000000",
                "original_application_version": "1.0",
                "non_subscriptions": nonSubscriptions,
                "other_purchases": [:] as [String: Any],
                "subscriptions": [:] as [String: Any],
                "entitlements": entitlementInfos,
            ] as [String: Any],
        ]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CustomerInfo.self, from: try JSONSerialization.data(withJSONObject: json))
    }
}

/// A store that answers what the test sets.
@MainActor
private final class FakeStore: PurchaseStore {
    var onChange: (@MainActor () -> Void)?
    var current = PurchaseSnapshot()
    var served: [String: StorePrice] = [:]
    var outcome: PurchaseOutcome = .cancelled
    var error: Error?
    private(set) var bought: [String] = []

    func start() {}
    func snapshot() async -> PurchaseSnapshot { current }
    func prices(for ids: [String]) async -> [String: StorePrice] { served.filter { ids.contains($0.key) } }

    func purchase(_ id: String, in scene: UIScene?) async throws -> PurchaseOutcome {
        if let error { throw error }
        bought.append(id)
        if case .purchased(let snapshot) = outcome { current = snapshot }
        return outcome
    }

    func restore() async throws -> PurchaseSnapshot {
        if let error { throw error }
        return current
    }
}
