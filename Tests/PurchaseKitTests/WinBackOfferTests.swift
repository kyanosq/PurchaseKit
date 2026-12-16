import XCTest
import StoreKit
@testable import PurchaseKit

/// App Store Win-Back 优惠（无需签名）的购买必须 fail closed：资格不在、商品上找不到优惠，
/// 都抛 `.offerNotAvailable`，绝不以原价发起购买。
@available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, *)
final class WinBackOfferTests: XCTestCase {

    @MainActor
    func testIneligibleWinBackOfferFailsClosedWithoutTouchingStoreKit() async throws {
        let suite = "winback." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let service = PurchaseCountingStoreKitService()
        let manager = StoreKitManager(catalog: .stub, config: config,
                                      purchaseCache: PurchaseCache(userDefaults: defaults, config: config),
                                      storeKitService: service)
        XCTAssertEqual(manager.eligibleWinBackOfferIDs, [])
        XCTAssertEqual(manager.eligibleWinBackOffers, [])

        let offer = AppStoreWinBackOffer(
            id: "winback.monthly", subscriptionType: .monthly, displayPrice: "$0.99",
            price: Decimal(string: "0.99")!, period: OfferPeriod(value: 1, unit: .month), periodCount: 3
        )
        do {
            try await manager.purchaseWinBack(offer)
            XCTFail("资格不在时不得发起购买")
        } catch StoreError.offerNotAvailable {
        } catch {
            XCTFail("应抛 .offerNotAvailable，实际 \(error)")
        }
        XCTAssertEqual(service.purchaseCallCount, 0)
        XCTAssertEqual(service.fetchCallCount, 0)
    }

    /// 源码契约：Win-Back 购买只带 `.winBackOffer` 选项，商品上找不到优惠时抛错，不出现空选项的退路。
    func testWinBackPurchaseSourceNeverFallsBackToFullPrice() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/PurchaseKit/StoreKitManager.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "public func purchaseWinBack("))
        let end = try XCTUnwrap(source.range(of: "public func purchaseLifetime(", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(body.contains("guard eligibleWinBackOfferIDs.contains(offer.id) else { throw StoreError.offerNotAvailable }"))
        XCTAssertTrue(body.contains("winBackOffers.first(where: { $0.id == offer.id }) else {\n            throw StoreError.offerNotAvailable"))
        XCTAssertTrue(body.contains("options: [.winBackOffer(storeOffer)]"))
        XCTAssertFalse(body.contains("options: []"))
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class PurchaseCountingStoreKitService: StoreKitServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var purchases = 0
    private var fetches = 0
    var purchaseCallCount: Int { lock.withLock { purchases } }
    var fetchCallCount: Int { lock.withLock { fetches } }

    func fetchProducts(for _: Set<String>) async throws -> [Product] {
        lock.withLock { fetches += 1 }
        return []
    }

    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        lock.withLock { purchases += 1 }
        throw StoreError.unknown
    }

    func currentEntitlements() -> CurrentEntitlementsStream { AsyncStream { $0.finish() } }
    func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
    func sync() async throws {}

    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value): return value
        case .unverified: throw StoreError.failedVerification
        }
    }
}
