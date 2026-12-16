import Foundation
import StoreKit
import XCTest
@testable import PurchaseKit

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
@MainActor
final class UnifiedSignalAndStatusListenerTests: XCTestCase {
    private let catalog = PurchaseCatalog(
        subscriptionIDs: [
            .monthly: "com.test.unified.monthly",
            .yearly: "com.test.unified.yearly"
        ],
        lifetimeIDs: [
            .lifetime: "com.test.unified.lifetime"
        ]
    )

    private var createdSuites: [String] = []

    override func tearDown() async throws {
        for suite in createdSuites {
            UserDefaults().removePersistentDomain(forName: suite)
        }
        createdSuites.removeAll()
        try await super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "UnifiedSignals.defaults.\(UUID().uuidString)"
        createdSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeManager(
        service: StoreKitServiceProtocol? = nil,
        cache: PurchaseCacheProtocol? = nil,
        namespace: String = "UnifiedSignals.\(UUID().uuidString)"
    ) -> (StoreKitManager, PurchaseCacheProtocol) {
        let config = StoreKitConfiguration(namespace: namespace, storeKitInitDelay: 3600)
        let resolvedCache: PurchaseCacheProtocol = cache ?? PurchaseCache(userDefaults: makeDefaults(), config: config)
        let manager = StoreKitManager(
            catalog: catalog,
            config: config,
            purchaseCache: resolvedCache,
            sidecarUserDefaults: makeDefaults(),
            storeKitService: service ?? IdleStatusService()
        )
        return (manager, resolvedCache)
    }

    func testZeroPriceLifetimeIsNeverInferredFromCacheAndTracksVerifiedPriceOnly() async throws {
        let ns = "UnifiedSignals.cache.\(UUID().uuidString)"
        let config = StoreKitConfiguration(namespace: ns, storeKitInitDelay: 3600)
        let defaults = makeDefaults()
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLastValidPurchases(["com.test.unified.lifetime"])
        cache.setLifetimeEntitlement(true)
        cache.setLastValidationTime(Date())

        let (manager, _) = makeManager(cache: cache, namespace: ns)
        XCTAssertTrue(manager.canAccessProFeatures())
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty, "绝不能从离线缓存推断 0 元终身买断")
        XCTAssertFalse(manager.hasVerifiedCurrentEntitlements)
        XCTAssertFalse(manager.hasVerifiedRevocation)

        // 交付付费终身买断 -> 不计入 zeroPriceLifetimeProductIDs
        let paidLifetime = EntitlementTransaction(
            productID: "com.test.unified.lifetime",
            productType: .nonConsumable,
            id: 101,
            originalID: 101,
            purchaseDate: Date(),
            signedDate: Date(),
            price: Decimal(string: "6.99")
        )
        try await manager.deliverTransaction(.success(paidLifetime)) {}
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty)

        // 交付 0 元终身买断 -> 计入 zeroPriceLifetimeProductIDs
        let freeLifetime = EntitlementTransaction(
            productID: "com.test.unified.lifetime",
            productType: .nonConsumable,
            id: 102,
            originalID: 102,
            purchaseDate: Date().addingTimeInterval(1),
            signedDate: Date().addingTimeInterval(1),
            price: .zero
        )
        try await manager.deliverTransaction(.success(freeLifetime)) {}
        XCTAssertEqual(manager.zeroPriceLifetimeProductIDs, ["com.test.unified.lifetime"])

        // 交付 0 元订阅试用 -> 不计入 zeroPriceLifetimeProductIDs（非终身）
        let freeSub = EntitlementTransaction(
            productID: "com.test.unified.yearly",
            productType: .autoRenewable,
            id: 103,
            originalID: 103,
            purchaseDate: Date().addingTimeInterval(2),
            signedDate: Date().addingTimeInterval(2),
            expirationDate: Date().addingTimeInterval(3600),
            isTrial: true,
            price: .zero
        )
        try await manager.deliverTransaction(.success(freeSub)) {}
        XCTAssertEqual(manager.zeroPriceLifetimeProductIDs, ["com.test.unified.lifetime"])

        // 不完整扫描（缺少该终身商品的本次价格证据）必须清空 zeroPriceLifetimeProductIDs，同时保留已验证访问
        let partialStream = AsyncStream<Result<EntitlementTransaction, Error>> { cont in
            cont.yield(.failure(StoreError.failedVerification))
            cont.finish()
        }
        do {
            try await manager.refreshEntitlements(from: partialStream)
            XCTFail("不完整扫描应抛出 failedVerification")
        } catch StoreError.failedVerification {}
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty)
        XCTAssertFalse(manager.hasVerifiedCurrentEntitlements)

        // 完整扫描带回 0 元终身 -> 恢复标记且置位 hasVerifiedCurrentEntitlements
        let completeStream = AsyncStream<Result<EntitlementTransaction, Error>> { cont in
            cont.yield(.success(freeLifetime))
            cont.finish()
        }
        try await manager.refreshEntitlements(from: completeStream)
        XCTAssertEqual(manager.zeroPriceLifetimeProductIDs, ["com.test.unified.lifetime"])
        XCTAssertTrue(manager.hasVerifiedCurrentEntitlements)

        // 退回离线校验 -> 清空内存价格证据
        await manager.handleOfflineValidation()
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty)
    }

    func testVerifiedRevocationAndCompleteScanFlagsAndReset() async throws {
        let (manager, _) = makeManager()
        XCTAssertFalse(manager.hasVerifiedCurrentEntitlements)
        XCTAssertFalse(manager.hasVerifiedRevocation)

        let lifetime = EntitlementTransaction(
            productID: "com.test.unified.lifetime",
            productType: .nonConsumable,
            id: 201,
            originalID: 201,
            purchaseDate: Date(),
            signedDate: Date(),
            price: .zero
        )
        try await manager.deliverTransaction(.success(lifetime)) {}
        XCTAssertEqual(manager.zeroPriceLifetimeProductIDs, ["com.test.unified.lifetime"])

        let revoked = EntitlementTransaction(
            productID: "com.test.unified.lifetime",
            productType: .nonConsumable,
            id: 201,
            originalID: 201,
            purchaseDate: Date(),
            signedDate: Date().addingTimeInterval(5),
            revocationDate: Date().addingTimeInterval(5),
            price: .zero
        )
        try await manager.deliverTransaction(.success(revoked)) {}
        XCTAssertTrue(manager.hasVerifiedRevocation)
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty)
        XCTAssertFalse(manager.canAccessProFeatures())

        // 完整空快照提交后：hasVerifiedCurrentEntitlements = true，hasVerifiedRevocation 复位为 false
        let emptyComplete = AsyncStream<Result<EntitlementTransaction, Error>> { $0.finish() }
        try await manager.refreshEntitlements(from: emptyComplete)
        XCTAssertTrue(manager.hasVerifiedCurrentEntitlements)
        XCTAssertFalse(manager.hasVerifiedRevocation)

        // clearOfflineCache 重置两个标志
        manager.clearOfflineCache()
        XCTAssertFalse(manager.hasVerifiedCurrentEntitlements)
        XCTAssertFalse(manager.hasVerifiedRevocation)
        XCTAssertTrue(manager.zeroPriceLifetimeProductIDs.isEmpty)
    }

    func testSubscriptionStatusChangeTriggersSilentRefreshWithoutSyncAndDoesNotRetainManager() async throws {
        let service = StatusSignalService()
        let statusNS = "UnifiedSignals.status.\(UUID().uuidString)"
        let statusConfig = StoreKitConfiguration(namespace: statusNS, storeKitInitDelay: 3600)
        var manager: StoreKitManager? = StoreKitManager(
            catalog: catalog,
            config: statusConfig,
            purchaseCache: PurchaseCache(userDefaults: makeDefaults(), config: statusConfig),
            sidecarUserDefaults: makeDefaults(),
            storeKitService: service
        )
        weak let weakManager = manager

        // 先交付一个有效订阅
        let activeSub = EntitlementTransaction(
            productID: "com.test.unified.yearly",
            productType: .autoRenewable,
            id: 301,
            originalID: 301,
            purchaseDate: Date(),
            signedDate: Date(),
            expirationDate: Date().addingTimeInterval(3600)
        )
        try await manager?.deliverTransaction(.success(activeSub)) {}
        XCTAssertTrue(manager?.canAccessProFeatures() == true)

        // 发送订阅状态变化信号（模拟订阅到期后 currentEntitlements 为空）
        service.emitStatusChange()

        let deadline = Date().addingTimeInterval(3)
        while manager?.canAccessProFeatures() == true, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(manager?.canAccessProFeatures(), false, "收到订阅状态变化信号后应自动静默刷新并撤销过期权益")
        XCTAssertEqual(manager?.hasVerifiedCurrentEntitlements, true)
        XCTAssertEqual(service.syncCount, 0, "状态监听触发刷新绝不得调用 AppStore.sync()")
        XCTAssertGreaterThanOrEqual(service.entitlementScanCount, 1)

        // 释放 manager，确认状态监听不造成强引用循环，且关闭流终止回调
        manager = nil
        let deinitDeadline = Date().addingTimeInterval(3)
        while (weakManager != nil || !service.statusStreamTerminated), Date() < deinitDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(weakManager, "StoreKitManager 析构不应被 subscriptionStatusTask 强持有阻塞")
        XCTAssertTrue(service.statusStreamTerminated, "StoreKitManager 析构应取消订阅状态流")
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class IdleStatusService: StoreKitServiceProtocol, @unchecked Sendable {
    func fetchProducts(for identifiers: Set<String>) async throws -> [Product] { [] }
    func purchase(_ product: Product, options: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        throw StoreError.productNotFound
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

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class StatusSignalService: StoreKitServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var statusContinuation: AsyncStream<Void>.Continuation?
    private var _syncCount = 0
    private var _entitlementScanCount = 0
    private var _statusStreamTerminated = false

    var syncCount: Int { lock.withLock { _syncCount } }
    var entitlementScanCount: Int { lock.withLock { _entitlementScanCount } }
    var statusStreamTerminated: Bool { lock.withLock { _statusStreamTerminated } }

    func emitStatusChange() {
        let cont = lock.withLock { statusContinuation }
        cont?.yield(())
    }

    func fetchProducts(for identifiers: Set<String>) async throws -> [Product] { [] }
    func purchase(_ product: Product, options: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        throw StoreError.productNotFound
    }
    func currentEntitlements() -> CurrentEntitlementsStream {
        lock.withLock { _entitlementScanCount += 1 }
        return AsyncStream { $0.finish() }
    }
    func transactionUpdates() -> TransactionUpdatesStream {
        AsyncStream { _ in }
    }
    func subscriptionStatusChanges() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            self.lock.withLock { self.statusContinuation = continuation }
            continuation.onTermination = { @Sendable _ in
                self.lock.withLock {
                    self._statusStreamTerminated = true
                    self.statusContinuation = nil
                }
            }
        }
    }
    func sync() async throws {
        lock.withLock { _syncCount += 1 }
    }
    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value): return value
        case .unverified: throw StoreError.failedVerification
        }
    }
}
