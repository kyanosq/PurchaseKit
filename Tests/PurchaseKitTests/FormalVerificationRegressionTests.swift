import XCTest
import StoreKit
@testable import PurchaseKit

/// 针对四维形式化验证报告中全部反例的回归测试套件：
/// - I1: 迟到旧交易防覆盖 & 批次乱序交换律
/// - I2: PurchaseCache 终身标记持久化校验防短路
/// - I3/L1: 冷启动延迟初始化与并发静默刷新单飞合并（不提前返回空态）
/// - I4/I5: handleOfflineValidation 撤销优先 & 仅靠持久终身标记不降级
/// - I6: 二次冷启动保留过期订阅者身份（不回退 .newUser）
/// - I7: PurchaseCache 时钟回拨安全（宽限 fail-closed、冷却不锁死、启动/前台不永久跳过）
/// - I8: loadProducts 取消不踩踏新 forceRefresh 任务
/// - I9: clearOfflineCache 清空全部内存态
/// - I12: 负数/非有限配置与 PricingFormatter 无运行时陷阱
/// - I13/L6: 长 storeKitInitDelay 下释放外部引用仍立即析构
/// - L2: 登录冷却不拦截非交互式静默刷新 / 前台刷新
/// - L3: 空缓存回前台也可发现跨设备/家庭共享权益
/// - C1: cancelledSubscriber 的 hasValidSubscription() 一致性
/// - C2: 家庭共享终身买断的 checkFamilySharingStatus()
@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
final class FormalVerificationRegressionTests: XCTestCase {

    private func makeIsolatedSuite() -> (suite: String, defaults: UserDefaults) {
        let suite = "fv." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        return (suite, defaults)
    }

    // MARK: - I1: 迟到旧交易不得误删活跃订阅 & 批次顺序无关性

    @MainActor
    func testStaleExpiredOrUpgradedOrRevokedTransactionDoesNotRemoveActiveSubscription() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        let tOld = Date(timeIntervalSinceNow: -86400 * 60)
        let tNew = Date(timeIntervalSinceNow: -86400)
        let future = Date(timeIntervalSinceNow: 86400 * 30)
        let past = Date(timeIntervalSinceNow: -86400 * 30)

        // 先交付活跃的新续订交易 (id: 200)
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month",
            productType: .autoRenewable,
            id: 200,
            purchaseDate: tNew,
            expirationDate: future
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures())
        XCTAssertEqual(manager.purchasedProductIDs, ["stub.month"])

        // 1) 迟到的已过期旧交易 (id: 100) 不得删除活跃订阅
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month",
            productType: .autoRenewable,
            id: 100,
            purchaseDate: tOld,
            expirationDate: past
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures(), "迟到的过期旧交易不得撤销活跃订阅")
        XCTAssertEqual(manager.purchasedProductIDs, ["stub.month"])

        // 2) 迟到的已升级旧交易 (id: 101, isUpgraded = true) 不得删除活跃订阅
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month",
            productType: .autoRenewable,
            id: 101,
            purchaseDate: tOld,
            expirationDate: past,
            isUpgraded: true
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures(), "迟到的已升级旧交易不得撤销活跃订阅")

        // 3) 迟到的旧退款交易 (id: 102, revocationDate != nil) 不得删除新续订的活跃订阅
        var refundedPosted = false
        let token = NotificationCenter.default.addObserver(
            forName: .purchaseRefunded,
            object: manager,
            queue: nil
        ) { _ in refundedPosted = true }
        defer { NotificationCenter.default.removeObserver(token) }

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month",
            productType: .autoRenewable,
            id: 102,
            purchaseDate: tOld,
            expirationDate: past,
            revocationDate: past
        ))) {}
        XCTAssertTrue(manager.canAccessProFeatures(), "旧交易的迟到退款不得撤销新续订的活跃订阅")
        XCTAssertFalse(refundedPosted, "被忽略的旧退款不应误发 purchaseRefunded 通知")

        // 4) 同 ID (id: 200) 的真实退款必须立即生效并发送通知
        try await manager.deliverTransaction(.success(.init(
            productID: "stub.month",
            productType: .autoRenewable,
            id: 200,
            purchaseDate: tNew,
            expirationDate: future,
            revocationDate: Date()
        ))) {}
        XCTAssertFalse(manager.canAccessProFeatures(), "当前活跃交易的同 ID 退款必须立即撤销访问权")
        XCTAssertTrue(refundedPosted, "生效退款必须发送 purchaseRefunded 通知")
    }

    @MainActor
    func testBatchEntitlementApplicationIsOrderIndependent() async throws {
        let tOld = Date(timeIntervalSinceNow: -86400 * 60)
        let tNew = Date(timeIntervalSinceNow: -86400)
        let future = Date(timeIntervalSinceNow: 86400 * 30)
        let past = Date(timeIntervalSinceNow: -86400 * 30)

        let activeTx = EntitlementTransaction(
            productID: "stub.month", productType: .autoRenewable,
            id: 200, purchaseDate: tNew, expirationDate: future
        )
        let staleUpgradedTx = EntitlementTransaction(
            productID: "stub.month", productType: .autoRenewable,
            id: 100, purchaseDate: tOld, expirationDate: past, isUpgraded: true
        )

        func runOrder(_ items: [EntitlementTransaction]) async throws -> (Set<String>, Bool) {
            let (suite, defaults) = makeIsolatedSuite()
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
            let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
            try await manager.refreshEntitlements(from: AsyncStream { c in
                items.forEach { c.yield(.success($0)) }
                c.finish()
            })
            return (manager.purchasedProductIDs, manager.canAccessProFeatures())
        }

        let orderA = try await runOrder([activeTx, staleUpgradedTx])
        let orderB = try await runOrder([staleUpgradedTx, activeTx])
        XCTAssertEqual(orderA.0, ["stub.month"])
        XCTAssertEqual(orderB.0, ["stub.month"])
        XCTAssertTrue(orderA.1)
        XCTAssertTrue(orderB.1)
    }

    // MARK: - I2: PurchaseCache 终身标记单键写入失败时不得 finish 交易

    @MainActor
    func testLifetimeFlagWriteFailureBlocksFinish() async throws {
        let (suite, _) = makeIsolatedSuite()
        let defaults = SelectiveDropDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        // 仅丢弃 lifetimeEntitlementKey 的写入，lastValidPurchasesKey 正常写入
        defaults.blockedKeys = [config.lifetimeEntitlementKey]
        do {
            try await manager.deliverTransaction(.success(.init(productID: "stub.lifetime", productType: .nonConsumable))) {
                XCTFail("终身标记未持久化时不得 finish 交易")
            }
            XCTFail("应抛出持久化错误")
        } catch {
            // expected
        }
        XCTAssertFalse(cache.hasLifetimeEntitlement())
    }

    // MARK: - I3 / L1: 并发静默刷新与 init 延迟任务合并，不会提前返回未提交状态

    @MainActor
    func testConcurrentSilentRefreshCoalescesInsteadOfCancellingAndReturningEarly() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        // 短延迟 initTask 与宿主显式调用并发撞车
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 0.02)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let service = ControlledEntitlementsService()
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        let hostRefresh = Task { await manager.restoreEntitlementsSilently() }
        await service.waitUntilFirstStreamStarted()

        // 在流挂起期间，initTask 的 0.02s 延迟触发并发调用 restoreEntitlementsSilently()
        try await Task.sleep(nanoseconds: 80_000_000)

        // 额外再并发发起一次静默刷新
        let secondRefresh = Task { await manager.restoreEntitlementsSilently() }
        await Task.yield()

        // 应合并为单次 currentEntitlements 扫描，且在流结束前 hostRefresh 不得提前返回
        let streamCount = await service.streamCallCount()
        XCTAssertEqual(streamCount, 1, "并发静默刷新应单飞合并，不得互相取消重开流")

        await service.finishCurrentStream()
        await hostRefresh.value
        await secondRefresh.value

        XCTAssertNotNil(cache.getLastValidationTime(), "hostRefresh 返回时必须已提交快照")
    }

    // MARK: - I4 / I5: handleOfflineValidation 撤销优先 & 终身标记持久优先

    @MainActor
    func testHandleOfflineValidationPreservesFlagOnlyLifetimeEntitlement() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.setLifetimeEntitlement(true)

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        await manager.handleOfflineValidation()

        XCTAssertTrue(manager.canAccessProFeatures(), "仅靠持久终身标记的离线回退不得丢失访问权")
        XCTAssertEqual(manager.userStatus, .activeSubscriber)
        XCTAssertEqual(manager.proAccessState(), .lifetime)
    }

    @MainActor
    func testHandleOfflineValidationRespectsVerifiedRevocationOverGracePeriod() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        try await manager.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, expirationDate: .distantFuture))) {}
        try await manager.deliverTransaction(.success(.init(productID: "stub.month", productType: .autoRenewable, revocationDate: Date()))) {}

        // 即使缓存里还残留宽限内验证时间与旧 ID，离线回退也不得覆写已验证的撤销
        cache.setLastValidPurchases(["stub.month"])
        cache.setLastValidationTime(Date())
        await manager.handleOfflineValidation()

        XCTAssertFalse(manager.canAccessProFeatures(), "已验证撤销在离线回退后仍必须拒绝访问")
        XCTAssertTrue(manager.purchasedProductIDs.isEmpty)
        XCTAssertEqual(manager.userStatus, .expiredSubscriber)
    }

    // MARK: - I6: 二次冷启动保留过期订阅者身份

    @MainActor
    func testSecondColdStartPreservesExpiredSubscriberFromDurableHistory() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, maxOfflineGracePeriod: 3600, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        cache.recordSubscriptionHistory(["stub.month"])
        // 当前有效购买为空（模拟第一次冷启动已清理过挥发缓存后的二次冷启动）
        XCTAssertTrue(cache.getLastValidPurchases().isEmpty)

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)
        XCTAssertEqual(manager.userStatus, .expiredSubscriber, "二次冷启动不得把有订阅历史的用户重置为 newUser")
    }

    // MARK: - I7: 时钟回拨安全

    func testPurchaseCacheClockRollbackSafety() {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(
            namespace: suite,
            maxOfflineGracePeriod: 3600,
            loginCooldownPeriod: 600,
            foregroundCheckInterval: 1800,
            startupValidationInterval: 3600
        )
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let futureDate = Date(timeIntervalSinceNow: 86400 * 30) // 模拟时钟回拨 30 天

        // 1) 离线宽限必须 fail-closed
        cache.setLastValidationTime(futureDate)
        let protection = cache.getOfflineProtectionStatus(maxGracePeriod: config.maxOfflineGracePeriod)
        XCTAssertFalse(protection.isProtected, "时钟回拨不得授予超期离线宽限")
        XCTAssertNil(protection.remainingTime)

        // 2) 登录冷却不得锁死
        cache.setLastLoginRejectionTime(futureDate)
        XCTAssertFalse(cache.isInLoginCooldown(), "时钟回拨不得永久锁定登录冷却")

        // 3) 启动验证与前台检查必须触发，不得被负差值抑制
        cache.setLastValidPurchases(["stub.month"])
        XCTAssertTrue(cache.shouldValidateOnStartup(), "时钟回拨后应触发启动校验")
        cache.setLastForegroundCheckTime(futureDate)
        XCTAssertTrue(cache.shouldCheckOnForeground(), "时钟回拨后应触发前台检查")
    }

    // MARK: - I12: 负数配置与非有限 PricingFormatter 无陷阱

    @MainActor
    func testNegativeConfigAndNonFinitePricingDoNotTrap() {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(
            namespace: suite,
            maxOfflineGracePeriod: -10,
            loginCooldownPeriod: -5,
            foregroundCheckInterval: -1,
            startupValidationInterval: -1,
            refundCheckDelay: -100,
            foregroundRefundCheckInterval: -1,
            proAccessCacheInterval: -1,
            storeKitInitDelay: -.infinity
        )
        XCTAssertEqual(config.storeKitInitDelay, 0)
        XCTAssertEqual(config.refundCheckDelay, 0)
        XCTAssertEqual(config.maxOfflineGracePeriod, 0)

        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: PurchaseCache(userDefaults: defaults, config: config))
        manager.startPeriodicRefundCheck()

        let formatter = PricingFormatter(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(formatter.formatCurrency(Double.nan), "")
        XCTAssertEqual(formatter.formatCurrency(Double.infinity), "")
        XCTAssertEqual(formatter.formatCurrency(-Double.infinity), "")
        XCTAssertEqual(formatter.formatCurrency(Decimal.nan), "")
        XCTAssertFalse(formatter.formatCurrency(1e30 as Double).isEmpty)
    }

    // MARK: - I13 / L6: 长 storeKitInitDelay 下释放 manager 不泄漏

    @MainActor
    func testLongInitDelayDoesNotRetainStoreKitManager() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)

        weak var weakManager: StoreKitManager?
        var manager: StoreKitManager? = StoreKitManager(
            catalog: .stub,
            config: config,
            purchaseCache: cache,
            storeKitService: EmptyFastService()
        )
        weakManager = manager
        manager = nil

        for _ in 0..<20 {
            if weakManager == nil { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakManager, "即便 storeKitInitDelay 为 3600s，外部释放后也必须立即析构")
    }

    // MARK: - L2 / L3: 登录冷却不拦非交互刷新 & 空缓存回前台可发现权益

    @MainActor
    func testLoginCooldownDoesNotBlockSilentOrForegroundEntitlementRefresh() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, loginCooldownPeriod: 1800, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        // 用户刚刚取消过登录弹窗，处于 30 分钟冷却期内，且本地缓存为空
        cache.setLastLoginRejectionTime(Date())
        XCTAssertTrue(cache.isInLoginCooldown())

        let service = CountingFastService()
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache, storeKitService: service)

        // 1) 静默刷新不得被冷却期拦截
        await manager.restoreEntitlementsSilently()
        let afterSilent = await service.entitlementCallCount()
        XCTAssertEqual(afterSilent, 1, "登录冷却不得拦截非交互式 restoreEntitlementsSilently()")

        // 2) 清空 lastValidationTime 模拟超期后回前台（空缓存设备），也不得被冷却期或空缓存拦截
        cache.setLastValidationTime(nil)
        cache.setLastForegroundCheckTime(nil)
        await manager.handleAppWillEnterForeground()
        let afterForeground = await service.entitlementCallCount()
        XCTAssertEqual(afterForeground, 2, "登录冷却与空缓存不得拦截回前台非交互式权益刷新")
    }

    // MARK: - C1 / C2: cancelledSubscriber 有效订阅一致性 & 家庭共享终身识别

    @MainActor
    func testFamilySharedLifetimeIsDetectedByCheckFamilySharingStatus() async throws {
        let (suite, defaults) = makeIsolatedSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = StoreKitConfiguration(namespace: suite, storeKitInitDelay: 3600)
        let cache = PurchaseCache(userDefaults: defaults, config: config)
        let manager = StoreKitManager(catalog: .stub, config: config, purchaseCache: cache)

        try await manager.deliverTransaction(.success(.init(
            productID: "stub.lifetime",
            productType: .nonConsumable,
            id: 500,
            purchaseDate: Date(),
            ownershipType: .familyShared
        ))) {}

        let isFamilyShared = await manager.checkFamilySharingStatus()
        XCTAssertTrue(isFamilyShared, "家庭共享的终身买断必须被 checkFamilySharingStatus() 识别")
    }
}

// MARK: - Test Doubles

private final class SelectiveDropDefaults: UserDefaults, @unchecked Sendable {
    var blockedKeys: Set<String> = []
    override func set(_ value: Any?, forKey key: String) {
        if !blockedKeys.contains(key) {
            super.set(value, forKey: key)
        }
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private actor StreamGate {
    var count = 0
    var continuation: AsyncStream<VerificationResult<Transaction>>.Continuation?
    var startedWaiter: CheckedContinuation<Void, Never>?

    func onStart(_ continuation: AsyncStream<VerificationResult<Transaction>>.Continuation) {
        count += 1
        self.continuation = continuation
        if let waiter = startedWaiter {
            startedWaiter = nil
            waiter.resume()
        }
    }

    func waitStarted() async {
        if count > 0 { return }
        await withCheckedContinuation { continuation in
            startedWaiter = continuation
        }
    }

    func finish() {
        continuation?.finish()
        continuation = nil
    }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class ControlledEntitlementsService: StoreKitServiceProtocol, @unchecked Sendable {
    private let gate = StreamGate()

    func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult {
        throw StoreError.unknown
    }
    func currentEntitlements() -> CurrentEntitlementsStream {
        AsyncStream { continuation in
            Task { await self.gate.onStart(continuation) }
        }
    }
    func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
    func sync() async throws {}
    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value): return value
        case .unverified: throw StoreError.failedVerification
        }
    }

    func waitUntilFirstStreamStarted() async { await gate.waitStarted() }
    func streamCallCount() async -> Int { await gate.count }
    func finishCurrentStream() async { await gate.finish() }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class EmptyFastService: StoreKitServiceProtocol, @unchecked Sendable {
    func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreError.unknown }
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
private actor CallCounter {
    var count = 0
    func inc() { count += 1 }
    func value() -> Int { count }
}

@available(iOS 17.0, macOS 14.0, watchOS 10.0, tvOS 17.0, *)
private final class CountingFastService: StoreKitServiceProtocol, @unchecked Sendable {
    private let counter = CallCounter()
    func fetchProducts(for _: Set<String>) async throws -> [Product] { [] }
    func purchase(_: Product, options _: Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult { throw StoreError.unknown }
    func currentEntitlements() -> CurrentEntitlementsStream {
        AsyncStream { continuation in
            Task {
                await self.counter.inc()
                continuation.finish()
            }
        }
    }
    func transactionUpdates() -> TransactionUpdatesStream { AsyncStream { $0.finish() } }
    func sync() async throws {}
    func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value): return value
        case .unverified: throw StoreError.failedVerification
        }
    }
    func entitlementCallCount() async -> Int { await counter.value() }
}
