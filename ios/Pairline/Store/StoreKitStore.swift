import Foundation
import StoreKit
import UIKit

/// Purchases through StoreKit 2 alone, verified on the device from Apple-signed transactions (D-017, D-036, D-093).
/// Since D-111 the app buys through RevenueCat; this store reads this iPhone's own transactions when RevenueCat can't
/// be reached (`RevenueCatStore` keeps one with `finishesTransactions: false`, so it never takes a transaction away
/// from RevenueCat), and it's the whole store in the unit tests, against Pairline.storekit with no servers.
@MainActor
final class StoreKitStore: PurchaseStore {
    var onChange: (@MainActor () -> Void)?

    private let finishesTransactions: Bool
    private var products: [String: Product] = [:]
    private var updatesTask: Task<Void, Never>?

    init(finishesTransactions: Bool = true) {
        self.finishesTransactions = finishesTransactions
    }

    func start() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                if self.finishesTransactions, case .verified(let transaction) = result {
                    await transaction.finish()
                }
                self.onChange?()
            }
        }
    }

    func snapshot() async -> PurchaseSnapshot {
        var snapshot = PurchaseSnapshot()
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.revocationDate == nil else { continue }
            snapshot.trustedDates.append(transaction.signedDate)
            switch transaction.productID {
            case PurchaseManager.fullID:
                snapshot.fullAccess = true
            case PurchaseManager.trialID:
                snapshot.trialStart = min(snapshot.trialStart ?? transaction.originalPurchaseDate,
                                          transaction.originalPurchaseDate)
            case PurchaseManager.remoteID:
                snapshot.cloudMode = true
            case PurchaseManager.bundleID:
                // Full Access and Cloud mode in one purchase (D-093).
                snapshot.fullAccess = true
                snapshot.cloudMode = true
            default:
                break
            }
        }
        return snapshot
    }

    func prices(for ids: [String]) async -> [String: StorePrice] {
        do {
            for product in try await Product.products(for: ids) {
                products[product.id] = product
            }
        } catch {
            log.warning("store", "Couldn't load products: \(error.localizedDescription)")
        }
        var prices: [String: StorePrice] = [:]
        for id in ids {
            guard let product = products[id] else { continue }
            prices[id] = StorePrice(id: id, displayPrice: product.displayPrice, price: product.price,
                                    format: product.priceFormatStyle)
        }
        return prices
    }

    func purchase(_ id: String, in scene: UIScene?) async throws -> PurchaseOutcome {
        if products[id] == nil { _ = await prices(for: [id]) }
        guard let product = products[id] else { throw PurchaseStoreError.unavailable }
        let result: Product.PurchaseResult
        if #available(iOS 17.0, *), let scene {
            result = try await product.purchase(confirmIn: scene)
        } else {
            result = try await product.purchase()
        }
        switch result {
        case .success(let verification):
            guard case .verified(let transaction) = verification else { throw PurchaseStoreError.unverified }
            if finishesTransactions { await transaction.finish() }
            return .purchased(await snapshot())
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .cancelled
        }
    }

    func restore() async throws -> PurchaseSnapshot {
        try await AppStore.sync()
        return await snapshot()
    }
}
