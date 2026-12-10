import Foundation
import RevenueCat
import UIKit

/// Purchases through RevenueCat (D-111). The products, prices and the trial item are the same App Store in-app
/// purchases as before (D-017, D-036, D-093); RevenueCat makes the purchase with StoreKit 2 and keeps the record.
///
/// Access is RevenueCat's two entitlements, `full_access` (Full Access, or Full Access + Cloud mode) and `cloud_mode`
/// (the add-on, or the bundle), together with this iPhone's own Apple-signed transactions, so a purchase still counts
/// when RevenueCat can't be reached or hasn't heard of it yet. The trial starts at the "7-day Trial" item's purchase
/// date, which isn't an entitlement: its end is worked out here (`TrialPolicy`).
///
/// The SDK is set up to send as little as it can: no device identifier (`.manualOnly`, and the app never asks for
/// one), no ad events, no diagnostics, an anonymous RevenueCat user id. docs/PRIVACY.md lists what it sends.
@MainActor
final class RevenueCatStore: PurchaseStore {
    /// The app's public SDK key: RevenueCat's key for apps to carry, not a secret. It only works for the bundle id
    /// app.pairline.ios, so a fork's own builds (another bundle id) can't use it to buy.
    static let apiKey = "appl_YSbAeMsoNpKNdzhMqjgMkUipQbw"
    static let fullAccessEntitlement = "full_access"
    static let cloudModeEntitlement = "cloud_mode"

    var onChange: (@MainActor () -> Void)?

    /// This iPhone's Apple-signed transactions, read alongside RevenueCat; never finishes a transaction.
    private let device = StoreKitStore(finishesTransactions: false)
    private var products: [String: StoreProduct] = [:]
    private var streamTask: Task<Void, Never>?

    static var configuration: Configuration {
        Configuration.Builder(withAPIKey: apiKey)
            .with(storeKitVersion: .storeKit2)
            .with(deviceIdentifierCollectionMode: .manualOnly)
            .with(adTrackingEnabled: false)
            .with(diagnosticsEnabled: false)
            .build()
    }

    func start() {
        if !Purchases.isConfigured {
            Purchases.logLevel = .warn
            Purchases.configure(with: Self.configuration)
        }
        guard streamTask == nil else { return }
        streamTask = Task { [weak self] in
            for await _ in Purchases.shared.customerInfoStream {
                self?.onChange?()
            }
        }
    }

    func snapshot() async -> PurchaseSnapshot {
        let onDevice = await device.snapshot()
        // Not configured: `start()` hasn't run (debug builds skip it for store screenshots).
        guard Purchases.isConfigured else { return onDevice }
        do {
            return Self.snapshot(from: try await Purchases.shared.customerInfo()).merged(with: onDevice)
        } catch {
            log.warning("store", "RevenueCat unavailable, using this iPhone's own transactions: \(Self.describe(error))")
            return onDevice
        }
    }

    func prices(for ids: [String]) async -> [String: StorePrice] {
        guard Purchases.isConfigured else { return [:] }
        for product in await Purchases.shared.products(ids) {
            products[product.productIdentifier] = product
        }
        var prices: [String: StorePrice] = [:]
        for id in ids {
            guard let product = products[id] else { continue }
            prices[id] = StorePrice(id: id, displayPrice: product.localizedPriceString, price: product.price,
                                    format: product.sk2Product?.priceFormatStyle
                                        ?? .currency(code: product.currencyCode ?? "USD"))
        }
        if prices.count < ids.count {
            log.warning("store", "Couldn't load products: \(ids.count - prices.count) of \(ids.count) missing")
        }
        return prices
    }

    func purchase(_ id: String, in scene: UIScene?) async throws -> PurchaseOutcome {
        if products[id] == nil { _ = await prices(for: [id]) }
        guard let product = products[id] else { throw PurchaseStoreError.unavailable }
        var params = PurchaseParams.Builder(product: product)
        // Apple's purchase sheet attaches to the scene on screen (D-079).
        if #available(iOS 17.0, *), let scene {
            params = params.with(confirmInScene: scene)
        }
        do {
            let result = try await Purchases.shared.purchase(params.build())
            if result.userCancelled { return .cancelled }
            return .purchased(Self.snapshot(from: result.customerInfo).merged(with: await device.snapshot()))
        } catch {
            switch Self.code(of: error) {
            case .purchaseCancelledError: return .cancelled
            case .paymentPendingError: return .pending
            default: throw Self.translate(error)
            }
        }
    }

    func restore() async throws -> PurchaseSnapshot {
        guard Purchases.isConfigured else { throw PurchaseStoreError.unavailable }
        do {
            let info = try await Purchases.shared.restorePurchases()
            return Self.snapshot(from: info).merged(with: await device.snapshot())
        } catch {
            throw Self.translate(error)
        }
    }

    // MARK: - Reading RevenueCat's answer

    /// What RevenueCat's customer info grants. A pure function of [info], so the unit tests check it on real
    /// `CustomerInfo` values decoded from RevenueCat's JSON.
    nonisolated static func snapshot(from info: CustomerInfo) -> PurchaseSnapshot {
        let trial = info.nonSubscriptions.filter { $0.productIdentifier == PurchaseManager.trialID }
        return PurchaseSnapshot(
            fullAccess: info.entitlements.active[fullAccessEntitlement] != nil,
            cloudMode: info.entitlements.active[cloudModeEntitlement] != nil,
            trialStart: trial.map { $0.originalPurchaseDate ?? $0.purchaseDate }.min(),
            // RevenueCat's server time when it answered: the trial clock can't be behind it.
            trustedDates: [info.requestDate] + info.nonSubscriptions.map(\.purchaseDate))
    }

    nonisolated static func code(of error: Error) -> ErrorCode? {
        let ns = error as NSError
        guard ns.domain == ErrorCode.errorDomain else { return nil }
        return ErrorCode(rawValue: ns.code)
    }

    /// No connection, or the store couldn't serve the product: the app's own "App Store isn't available" message.
    /// Anything else keeps RevenueCat's error, which `PurchaseManager.describe` shows with its code.
    nonisolated static func translate(_ error: Error) -> Error {
        switch code(of: error) {
        case .networkError, .offlineConnectionError, .productNotAvailableForPurchaseError:
            return PurchaseStoreError.unavailable
        default:
            return error
        }
    }

    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}
