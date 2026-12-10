import Foundation
import UIKit

/// What the app knows about the user's purchases at one moment (D-111): from RevenueCat together with the Apple-signed
/// transactions on this iPhone, or from those transactions alone when RevenueCat can't be reached.
struct PurchaseSnapshot: Equatable {
    /// Pairline Full Access, bought alone or with Cloud mode.
    var fullAccess = false
    /// The Cloud mode add-on, bought alone or with Full Access (D-093).
    var cloudMode = false
    /// When the free "7-day Trial" item was first bought, if it was.
    var trialStart: Date?
    /// Dates from outside this iPhone's clock (RevenueCat's server time, Apple-signed transaction dates) that the trial
    /// clock may not run behind (`TrialPolicy.trustedNow`).
    var trustedDates: [Date] = []

    /// Both sources together: whatever either one grants, the earliest trial start, and every trusted date. Apple's
    /// own transactions never grant more than the user owns, and both drop a refunded purchase, so neither source can
    /// unlock what wasn't bought; together, a purchase RevenueCat hasn't heard of yet still counts on this iPhone.
    func merged(with other: PurchaseSnapshot) -> PurchaseSnapshot {
        PurchaseSnapshot(fullAccess: fullAccess || other.fullAccess,
                         cloudMode: cloudMode || other.cloudMode,
                         trialStart: [trialStart, other.trialStart].compactMap { $0 }.min(),
                         trustedDates: trustedDates + other.trustedDates)
    }
}

/// A product's price in the user's own storefront.
struct StorePrice: Equatable {
    let id: String
    /// e.g. "$9.99".
    let displayPrice: String
    let price: Decimal
    /// Formats sums of this storefront's prices the same way (the bundle's "$29.98 apart").
    let format: Decimal.FormatStyle.Currency
}

enum PurchaseOutcome: Equatable {
    /// Bought: the purchases as they are now.
    case purchased(PurchaseSnapshot)
    /// Waiting for approval (Ask to Buy, a payment check).
    case pending
    case cancelled
}

enum PurchaseStoreError: Error, Equatable {
    /// The store can't be reached or the product didn't load: the "App Store isn't available" message.
    case unavailable
    /// Apple's signature on the transaction didn't verify.
    case unverified
}

/// Where purchases are made and read (D-111): `RevenueCatStore` in the app, `StoreKitStore` (StoreKit 2 alone) in the
/// unit tests and as RevenueCat's offline fallback. `PurchaseManager` turns what a store says into access.
@MainActor
protocol PurchaseStore: AnyObject {
    /// Called whenever the purchases may have changed outside a purchase made here: a refund, an approved Ask to Buy,
    /// a purchase on another device.
    var onChange: (@MainActor () -> Void)? { get set }
    /// Starts listening for those changes. Called once, at launch.
    func start()
    /// The purchases as they are now.
    func snapshot() async -> PurchaseSnapshot
    /// The prices of [ids] that the store serves; missing ones are left out.
    func prices(for ids: [String]) async -> [String: StorePrice]
    /// Buys [id], with Apple's purchase sheet attached to [scene] when there is one (D-079).
    func purchase(_ id: String, in scene: UIScene?) async throws -> PurchaseOutcome
    /// Restore Purchases: asks the store for everything this Apple Account bought (may ask the user to sign in).
    func restore() async throws -> PurchaseSnapshot
}
